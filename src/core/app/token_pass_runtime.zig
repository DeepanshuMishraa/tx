//! Runs the Token Pass check (`src/core/gateway/token_pass_check.zig`) for
//! the terminal app: it starts the check when a session starts, applies the
//! answer to the app's start model, and notes Token Pass in the transcript.

const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_memory = @import("../gateway/token_pass_memory.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const output_contracts = @import("../output/output_contracts.zig");
const provider_runtime = @import("provider_runtime.zig");
const session_commands = @import("../session/session_commands.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const Allocator = std.mem.Allocator;
const Readiness = token_pass_check.Readiness;
const first_prompt_wait_ms = token_pass_check.first_prompt_wait_ms;
const name = token_pass_check.name;
const answerOf = token_pass_check.answerOf;
const saveAnswer = token_pass_check.saveAnswer;
const answerLabel = token_pass_check.answerLabel;

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        /// Starts the check for the current credential, unless this run
        /// already asked about its team. Applies the saved answer at once.
        pub fn start(app: *App) void {
            if (comptime builtin.single_threaded or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            const credential = app.auth.queuedPromptCredential() orelse return;
            // A login due for renewal waits for it, as `/credits` does: its
            // renewal starts the warmup, and so the check, again.
            if (credentials.sourceRefreshable(credential.source) and app.auth.credentialNeedsRefresh()) {
                debug_trace.logf("token_pass", "check deferred reason=credential_refresh_required", .{});
                return;
            }
            const named = name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team) orelse return;
            const state = &app.token_pass_check;
            if (state.asked) |asked| if (std.mem.eql(u8, &asked, &named.asked)) {
                // A new sign-in to the same team resets the status; its
                // answer still holds.
                const has_pass = state.answer == .has_pass;
                if ((app.model_cache.tokenPassStatus() == .active) != has_pass) app.model_cache.adoptSavedTokenPass(state.answer);
                return;
            };

            // A check for an earlier credential answers for another team.
            if (state.lookup.task != null) debug_trace.logf("token_pass", "check dropped reason=credential_changed", .{});
            state.lookup.deinit();
            state.asked = named.asked;
            state.saved_as = named.saved_as;
            state.started_ms = null;
            // Nothing in this run has answered for the new team yet.
            state.heard = false;
            const saved: ?token_pass.Answer = if (io_mod.homeDir()) |home|
                if (named.saved_as) |id| token_pass_memory.load(app.alloc, home, &id) else null
            else
                null;
            state.had_saved = saved != null;
            state.answer = saved;
            app.model_cache.adoptSavedTokenPass(saved);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=saved err={s}", .{@errorName(err)});
            };

            const input: gateway_provider.CreditsLookupInput = .{
                .credential = credential.api_key,
                .credential_source = credential.source,
                .tenant = credential.gateway_team,
            };
            _ = state.lookup.start(gatewayCredits(app), input, null, 0) catch |err| {
                debug_trace.logf("token_pass", "check start failed err={s}", .{@errorName(err)});
                settleStart(app);
                return;
            };
            state.started_ms = io_mod.awakeMilliTimestamp();
            debug_trace.logf("token_pass", "check started saved={s}", .{answerLabel(saved)});
        }

        /// Takes the check's answer once it arrives. Returns true when the
        /// screen shows something new.
        pub fn collect(app: *App) !bool {
            if (comptime !@hasField(App, "token_pass_check")) return false;
            const state = &app.token_pass_check;
            var result = state.lookup.take() orelse return false;
            defer result.deinit();
            state.started_ms = null;
            const answer = answerOf(result.snapshot);
            if (answer) |fresh| record(app, fresh, "credits_check");
            debug_trace.logf("token_pass", "check answered answer={s}", .{answerLabel(answer)});
            try applyStartModel(app);
            // A saved answer the check confirms leaves the model as it was.
            try noteStartModel(app);
            // A check that failed leaves the start model open for another
            // answer, such as the catalog's, until the first prompt.
            if (answer != null) settleStart(app);
            return true;
        }

        /// Whether an instance that the Token Pass state serves runs on AI
        /// Gateway: the first instance, whose start model it decides, or the
        /// instance on show. The answer and the catalog marks belong to the
        /// whole process, so an AI Gateway instance needs them either way;
        /// `applyStartModel` moves only an AI Gateway first instance.
        fn gatewayInUse(app: *App) bool {
            const first_on_gateway = app_agents_runtime.Runtime(App).firstOpen(app) and
                provider_runtime.providerOf(app, &app.main_agent) == .gateway;
            return first_on_gateway or provider_runtime.provider(app) == .gateway;
        }

        /// AI Gateway's own credits lookup, whichever provider the first
        /// instance runs on: the check asks about the AI Gateway team.
        fn gatewayCredits(app: *App) gateway_provider.CreditsProvider {
            if (comptime @hasDecl(App, "providerCredits")) {
                return app.providerCredits(.gateway) orelse gateway_provider.unavailable_credits_provider;
            }
            return app.creditsProvider();
        }

        /// Settles the first instance's start model, which only an AI Gateway
        /// first instance has.
        fn settleStart(app: *App) void {
            if (provider_runtime.providerOf(app, &app.main_agent) == .gateway) app.token_pass_check.start_settled = true;
        }

        /// Adopts a Token Pass answer already fetched during team preparation,
        /// so team selection does not wait for or repeat the background check.
        pub fn adoptPrepared(
            app: *App,
            credits_answer: ?token_pass.Answer,
            catalog_has_marks: bool,
        ) !void {
            if (comptime !@hasField(App, "model_cache") or !@hasDecl(@FieldType(App, "model_cache"), "observeTokenPassAnswer")) return;
            if (!gatewayInUse(app)) return;

            if (credits_answer) |fresh| {
                if (comptime @hasField(App, "token_pass_check")) {
                    const state = &app.token_pass_check;
                    if (app.auth.queuedPromptCredential()) |credential| {
                        if (name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team)) |named| {
                            const same_team = if (state.asked) |asked| std.mem.eql(u8, &asked, &named.asked) else false;
                            state.lookup.deinit();
                            state.asked = named.asked;
                            state.saved_as = named.saved_as;
                            state.started_ms = null;
                            if (!same_team) {
                                state.had_saved = false;
                                state.answer = null;
                                state.heard = false;
                            }
                        }
                    }
                    record(app, fresh, "credits_check");
                    try applyStartModel(app);
                    try noteStartModel(app);
                    settleStart(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(fresh, "credits_check");
                return;
            }

            if (catalog_has_marks) {
                if (comptime @hasField(App, "token_pass_check")) {
                    start(app);
                    record(app, .has_pass, token_pass_team.catalog_source);
                    try applyStartModel(app);
                    try noteStartModel(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(.has_pass, token_pass_team.catalog_source);
                return;
            }

            if (comptime @hasField(App, "token_pass_check")) start(app);
        }

        /// Records what AI Gateway said about the team: the check's answer, a
        /// `/credits` reply, a response Token Pass served, or a Token Pass
        /// denial. fx saves each new answer for the team.
        pub fn record(app: *App, answer: token_pass.Answer, source: []const u8) void {
            app.model_cache.observeTokenPassAnswer(answer, source);
            if (comptime !@hasField(App, "token_pass_check")) return;
            const state = &app.token_pass_check;
            // Every source that records answers in this run; the saved answer
            // arrives through `start`.
            state.heard = true;
            if (state.answer == answer) return;
            state.answer = answer;
            if (state.saved_as) |id| if (io_mod.homeDir()) |home| saveAnswer(app.alloc, home, &id, answer);
        }

        /// A catalog that marks Token Pass models, which AI Gateway sends only
        /// to a team with an active pass: it answers for the team until AI
        /// Gateway answers in this run (`token_pass_team.catalogAnswers`).
        pub fn observeCatalog(app: *App) void {
            if (comptime !@hasField(App, "model_cache") or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            if (app.model_cache.tokenPassStatus() == .active or !token_pass_team.catalogAnswers()) return;
            record(app, .has_pass, token_pass_team.catalog_source);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=catalog err={s}", .{@errorName(err)});
            };
            noteStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model notice not written source=catalog err={s}", .{@errorName(err)});
            };
        }

        /// A response that names `token-pass` as the provider that served it.
        pub fn observeServedBy(app: *App, served_by: []const u8) void {
            if (token_pass.isTokenPassProvider(served_by)) record(app, .has_pass, "served_by");
        }

        /// An error the user sees: AI Gateway's denial for a team without an
        /// active Token Pass.
        pub fn observeErrorText(app: *App, text: []const u8) void {
            if (token_pass.deniedCause(text) == .no_active_pass) record(app, .no_pass, "denied");
        }

        /// For the first prompt of a session: waits while the check that
        /// decides its model runs, up to `first_prompt_wait_ms`.
        pub fn collectPendingPrompt(app: *App, agent: *AppAgent) Readiness {
            if (comptime !@hasField(App, "token_pass_check")) return .current;
            const state = &app.token_pass_check;
            if (state.start_settled) return .current;
            // Another instance's prompt never settles the first instance's start model.
            if (agent != &app.main_agent) return .current;
            // A first instance on another provider has no Token Pass start model to wait for.
            if (provider_runtime.providerOf(app, agent) != .gateway) return .current;
            if (agent.session.agent.history.items.len != 0 or state.start_model_source != .compiled_default) {
                state.start_settled = true;
                return .current;
            }
            if (state.holdsFirstPrompt(io_mod.awakeMilliTimestamp())) return .pending;
            // The wait ran out with nothing known of the team; an answer from
            // another source, such as the catalog, needs no wait.
            if (state.started_ms != null and state.answer == null) {
                debug_trace.logf("token_pass", "first prompt sent before the check answered wait_ms={d}", .{first_prompt_wait_ms});
            }
            state.start_settled = true;
            return .current;
        }

        /// Puts a new session that nothing chose a model for on the start
        /// model for its team: the Token Pass default with Token Pass, the
        /// built-in default otherwise. Saves nothing.
        fn applyStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (state.start_settled) return;
            if (state.start_model_source != .compiled_default) return;
            const agent = &app.main_agent;
            // Only an AI Gateway first instance has a Token Pass start model.
            if (provider_runtime.providerOf(app, agent) != .gateway) return;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                // The first instance closed before its start model was known.
                debug_trace.logf("token_pass", "start model dropped reason=first_instance_closed", .{});
                return;
            }
            const seed = &app.instances.seed;
            if (agent.session.agent.history.items.len != 0) return;
            const has_pass = app.model_cache.tokenPassStatus() == .active;
            const current = provider_runtime.modelOf(app, agent);
            const target = token_pass.startModelFor(current, seed.configured_model, has_pass) orelse return;
            if (std.mem.eql(u8, current, target)) return;
            debug_trace.logf("token_pass", "start model={s}", .{target});
            // Token Pass credit pays only for standard speed; the built-in
            // default goes back to the speed the profile chose.
            try session_commands.Commands(App).adoptStartModel(app, agent, target, if (has_pass) false else seed.fast_mode);
            state.fx_moved_to_default = has_pass;
            if (!has_pass and state.default_noted) {
                // The transcript said Token Pass is active; say what changed.
                const body = try app.alloc.print("Token Pass is not active, so fx uses {s}. Change it with /model.", .{target});
                defer app.alloc.free(body);
                try pushFirstInstanceNotice(app, body);
                state.default_noted = false;
            }
            try noteStartModel(app);
        }

        /// Queues a start-model notice on the first instance's own worker, so
        /// it shows in that instance's transcript and never on the screen of
        /// another instance. The queue holds it while the instance is hidden.
        fn pushFirstInstanceNotice(app: *App, body: []const u8) !void {
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, &app.main_agent, .{
                .topic = "",
                .tone = .neutral,
                .body = body,
            });
        }

        /// Says in the transcript that the session runs the Token Pass
        /// default because the team has Token Pass, once that is known to be
        /// true (`State.shouldNoteDefault`).
        fn noteStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                // A closed first instance has no transcript for the note. Its
                // model is still the one fx moved it to, since nothing can
                // change it any more.
                if (state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, true)) {
                    debug_trace.logf("token_pass", "start model note dropped reason=first_instance_closed", .{});
                }
                return;
            }
            const model_is_default = std.mem.eql(u8, provider_runtime.modelOf(app, &app.main_agent), token_pass.default_model);
            if (!state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, model_is_default)) return;
            try pushFirstInstanceNotice(app, token_pass.default_model_notice);
            // Marked only once written: a notice that failed is tried again,
            // and the "not active" line above never follows one the
            // transcript does not show.
            state.default_noted = true;
            debug_trace.logf("token_pass", "start model noted model={s}", .{token_pass.default_model});
        }
    };
}

/// Traces the token_pass scope into a temporary file while a test runs, and reads back what it wrote.
const TokenPassTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator) !TokenPassTrace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir_path);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "token_pass");
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TokenPassTrace, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

const FakeCredential = struct {
    source: credentials.Source,
    api_key: []const u8,
    account: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
};

const FakeAuth = struct {
    credential: ?FakeCredential = null,
    needs_refresh: bool = false,

    pub fn queuedPromptCredential(self: *const FakeAuth) ?FakeCredential {
        return self.credential;
    }

    pub fn credentialNeedsRefresh(self: *const FakeAuth) bool {
        return self.needs_refresh;
    }

    pub fn accountId(_: *const FakeAuth) ?[]const u8 {
        return null;
    }
};

/// AI Gateway's credits lookup in a test: it counts its calls and answers
/// that the team has Token Pass.
const GatewayCreditsFake = struct {
    calls: std.atomic.Value(u32) = .init(0),

    fn provider(self: *GatewayCreditsFake) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(context: ?*anyopaque, _: std.mem.Allocator, _: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        const self: *GatewayCreditsFake = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        return .{ .token_pass = .{} };
    }
};

/// A temporary HOME, so a check reads and saves its answer there.
const TempHome = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    map: std.process.Environ.Map,

    fn deinit(self: *TempHome, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};
