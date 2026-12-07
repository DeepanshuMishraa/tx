const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("credentials.zig");
const chatgpt_session = @import("chatgpt_session.zig");
const google_session = @import("google_session.zig");
const grok_session = @import("grok_session.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const host = @import("../hosts/host.zig");
const host_target = @import("../hosts/target.zig");
const io_mod = @import("../shared/io.zig");
const js_host_auth = @import("js_host_auth.zig");
const oauth = @import("oauth.zig");
const oauth_session = @import("oauth_session.zig");
const oauth_transport = @import("oauth_transport.zig");
const pending_revocation = @import("pending_revocation.zig");
const secret = @import("secret.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const terminal_env = @import("../shared/terminal_env.zig");
const terminal_hangup = @import("../shared/terminal_hangup.zig");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const sign_in_trace = @import("sign_in_trace.zig");

const Allocator = std.mem.Allocator;
const teams_endpoint = "https://api.vercel.com/v2/teams";
/// A team list page returns full team objects, so it can far exceed the
/// OAuth transport's default response limit.
const teams_response_max_bytes: usize = 4 * 1024 * 1024;
/// The cap of a page's first request. The transport reserves and zeroes the
/// whole cap for each request, and fx reads up to `max_team_pages` pages, so
/// a page asks for 1 MiB, about 52 KiB for each of its 20 teams, and asks
/// again with `teams_response_max_bytes` only when its reply is larger.
const teams_page_first_max_bytes: usize = 1024 * 1024;
/// Pages of `/v2/teams` fx reads, at the default 20 teams a page.
const max_team_pages: usize = 10;
const poll_wait_slice_ms: u64 = 100;
pub const poll_request_timeout_ms: i64 = 15_000;
const max_poll_interval_ms = std.math.maxInt(u64) / std.time.ns_per_ms;

pub const LoginError = error{
    ClientIdMissing,
    LoginTimedOut,
    NoSession,
    SessionChanged,
    NoRefreshToken,
    NoTeams,
    InvalidTeamSelection,
};

const LogoutError = error{SessionDeleteFailed};

pub const remote_revocation_warning = "Warning: signed out locally, but the remote session could not be revoked.";
/// `remote_revocation_warning`, when the session's tokens are kept and fx
/// revokes them later (`pending_revocation`).
pub const remote_revocation_retry_warning = remote_revocation_warning ++ " " ++ pending_revocation.retry_later ++ ".";

pub const LogoutResult = struct {
    session_deleted: bool = false,
    local_durability_failed: bool = false,
    remote_revocation_failed: bool = false,
    /// The unconfirmed revocation's tokens are kept, and fx revokes them later.
    retry_kept: bool = false,
};

pub const Team = struct {
    id: []u8,
    slug: []u8,
    name: []u8,
    /// What the team list says about the login's access to the team.
    listed: team_readiness.Listed = .{},
    /// What fx knows about the team; `checkTeams` fills it in.
    state: team_readiness.State = .unchecked,

    pub fn deinit(self: *Team, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.slug);
        alloc.free(self.name);
        self.* = undefined;
    }

    pub fn clone(self: Team, alloc: Allocator) Allocator.Error!Team {
        var copy = try dupeTeam(alloc, self.id, self.slug, self.name, self.listed);
        copy.state = self.state;
        return copy;
    }
};

pub const SelectedTeam = struct {
    id: []u8,
    slug: []u8,

    pub fn deinit(self: *SelectedTeam, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.slug);
        self.* = undefined;
    }
};

pub const TeamSelection = struct {
    session: ?oauth_session.Session = null,
    teams: std.ArrayList(Team) = .empty,

    pub fn deinit(self: *TeamSelection, alloc: Allocator) void {
        if (self.session) |*session| session.deinit(alloc);
        freeTeams(alloc, &self.teams);
        self.* = .{};
    }

    pub fn take(self: *TeamSelection) TeamSelection {
        const selection = self.*;
        self.* = .{};
        return selection;
    }

    pub fn currentTeam(self: *const TeamSelection) ?[]const u8 {
        const session = self.session orelse return null;
        return session.team_id orelse session.team_slug;
    }

    /// Returns an owned candidate for authenticated Gateway validation without
    /// changing the durable session. The caller must deinitialize the result.
    pub fn validationCredential(
        self: *const TeamSelection,
        alloc: Allocator,
        selected_index: usize,
    ) !credentials.Credential {
        const session = self.session orelse return LoginError.NoSession;
        if (selected_index >= self.teams.items.len) return LoginError.InvalidTeamSelection;
        const selected = self.teams.items[selected_index];

        const token = try alloc.dupe(u8, session.access_token);
        errdefer secret.zeroAndFree(alloc, token);
        const team_id = try alloc.dupe(u8, selected.id);
        errdefer alloc.free(team_id);
        const team_slug = try alloc.dupe(u8, selected.slug);
        errdefer alloc.free(team_slug);
        return .{
            .token = token,
            .source = .fx_login,
            .team_id = team_id,
            .team_slug = team_slug,
        };
    }

    pub fn select(self: *const TeamSelection, alloc: Allocator, selected_index: usize) !SelectedTeam {
        const session = self.session orelse return LoginError.NoSession;
        if (selected_index >= self.teams.items.len) return LoginError.InvalidTeamSelection;
        const selected = self.teams.items[selected_index];

        var mutation = (try oauth_session.beginExistingMutation()) orelse return LoginError.SessionChanged;
        defer mutation.deinit();
        var current = (try mutation.load(alloc)) orelse return LoginError.SessionChanged;
        defer current.deinit(alloc);
        if (!sameCredentialState(session, current)) return LoginError.SessionChanged;

        const selected_team_id = try alloc.dupe(u8, selected.id);
        const selected_team_slug = alloc.dupe(u8, selected.slug) catch |err| {
            alloc.free(selected_team_id);
            return err;
        };
        if (current.team_id) |value| alloc.free(value);
        if (current.team_slug) |value| alloc.free(value);
        current.team_id = selected_team_id;
        current.team_slug = selected_team_slug;

        try mutation.save(alloc, current);
        current.team_id = null;
        current.team_slug = null;
        return .{
            .id = selected_team_id,
            .slug = selected_team_slug,
        };
    }
};

/// Asks AI Gateway for one team's model list with `credential`, and says
/// what it answered. The context must outlive every `checkTeams` call.
pub const TeamChecker = struct {
    context: ?*anyopaque = null,
    check_fn: *const fn (
        ?*anyopaque,
        Allocator,
        credentials.Credential,
        *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer,

    pub fn check(
        self: TeamChecker,
        alloc: Allocator,
        credential: credentials.Credential,
        cancel_flag: *std.atomic.Value(bool),
    ) Allocator.Error!team_readiness.Answer {
        return self.check_fn(self.context, alloc, credential, cancel_flag);
    }
};

/// One team's check: its requests, retried as `team_readiness` says.
const TeamCheckJob = struct {
    alloc: Allocator,
    checker: TeamChecker,
    credential: credentials.Credential,
    cancel_flag: *std.atomic.Value(bool),
    tries: u8 = 0,
    state: team_readiness.State = .unchecked,
    failure: ?Allocator.Error = null,

    fn run(self: *TeamCheckJob) void {
        while (!self.cancel_flag.load(.acquire)) {
            const answer = self.checker.check(self.alloc, self.credential, self.cancel_flag) catch |err| {
                self.failure = err;
                return;
            };
            if (self.cancel_flag.load(.acquire)) return;
            const next = team_readiness.afterAnswer(self.tries, answer);
            self.tries += 1;
            switch (next) {
                .settled => |state| {
                    self.state = state;
                    return;
                },
                .retry_after_ms => |wait_ms| sleepUnlessCancelled(self.cancel_flag, wait_ms),
            }
        }
    }
};

/// Sleeps `wait_ms` in short steps, so a cancel ends the wait at once.
fn sleepUnlessCancelled(cancel_flag: *const std.atomic.Value(bool), wait_ms: u32) void {
    const step_ms: u32 = 50;
    var waited_ms: u32 = 0;
    while (waited_ms < wait_ms and !cancel_flag.load(.acquire)) : (waited_ms += step_ms) {
        io_mod.sleep(@as(u64, step_ms) * std.time.ns_per_ms);
    }
}

/// Checks each team of `selection` that the list does not mark limited, up
/// to `team_readiness.max_checked_teams`, with `max_checks_in_flight` at
/// once, and stores what fx learned in each team's `state`. A cancel, or
/// `team_readiness.max_check_wait_ms` without every answer, leaves the teams
/// not yet answered `unchecked`.
pub fn checkTeams(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    return checkTeamsWithin(alloc, selection, checker, cancel_flag, team_readiness.max_check_wait_ms);
}

/// Stops the checks when the caller cancels or `limit_ms` passes, through
/// the flag every check request watches.
const CheckDeadline = struct {
    outer: *const std.atomic.Value(bool),
    limit_ms: u32,
    stop: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    reached: bool = false,

    fn watch(self: *CheckDeadline) void {
        const step_ms: u32 = 25;
        var waited_ms: u32 = 0;
        while (!self.done.load(.acquire)) : (waited_ms += step_ms) {
            if (self.outer.load(.acquire)) break;
            if (waited_ms >= self.limit_ms) {
                self.reached = true;
                break;
            }
            io_mod.sleep(@as(u64, step_ms) * std.time.ns_per_ms);
        }
        self.stop.store(true, .release);
    }
};

fn checkTeamsWithin(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
    limit_ms: u32,
) Allocator.Error!void {
    var deadline: CheckDeadline = .{ .outer = cancel_flag, .limit_ms = limit_ms };
    // Without a thread to spare, only the caller's cancel stops the checks.
    var watcher = io_mod.getIo().concurrent(CheckDeadline.watch, .{&deadline}) catch null;
    const stop_flag = if (watcher != null) &deadline.stop else cancel_flag;
    defer if (watcher) |*future| {
        deadline.done.store(true, .release);
        future.await(io_mod.getIo());
    };
    try checkTeamsUntil(alloc, selection, checker, stop_flag);
    deadline.done.store(true, .release);
    if (watcher) |*future| {
        future.await(io_mod.getIo());
        watcher = null;
    }
    if (deadline.reached) {
        var unchecked: usize = 0;
        for (selection.teams.items) |team| {
            if (team.state == .unchecked) unchecked += 1;
        }
        debug_trace.logf("auth", "team checks stopped reason=time_limit limit_ms={d} unchecked={d}", .{ limit_ms, unchecked });
        sign_in_trace.record(.team_check, true, "outcome=time_limit limit_ms={d} unchecked={d}", .{ limit_ms, unchecked });
    }
}

fn checkTeamsUntil(
    alloc: Allocator,
    selection: *TeamSelection,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    const session = selection.session orelse return;
    var checkable: std.ArrayList(usize) = .empty;
    defer checkable.deinit(alloc);
    for (selection.teams.items, 0..) |team, index| {
        if (team.state != .unchecked) {
            // The list already says why a team needs a sign-in. A team that
            // `checkOneTeam` answered has its own record, with its tries.
            if (team.state == .needs_team_sign_in) traceTeamCheck(index, team, 0);
            continue;
        }
        if (checkable.items.len == team_readiness.max_checked_teams) continue;
        try checkable.append(alloc, index);
    }
    var start: usize = 0;
    while (start < checkable.items.len and !cancel_flag.load(.acquire)) {
        const batch = checkable.items[start..@min(start + team_readiness.max_checks_in_flight, checkable.items.len)];
        try checkTeamBatch(alloc, selection, session.access_token, batch, checker, cancel_flag);
        start += batch.len;
    }
}

/// Checks the team at `index` on this thread, unless the list already says
/// it needs a sign-in. A cancel leaves it `unchecked`.
fn checkOneTeam(
    alloc: Allocator,
    selection: *TeamSelection,
    index: usize,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    const session = selection.session orelse return;
    const team = &selection.teams.items[index];
    if (team.state != .unchecked) return;
    var job: TeamCheckJob = .{
        .alloc = alloc,
        .checker = checker,
        // Borrowed: the token and the team outlive the check.
        .credential = .{ .token = @constCast(session.access_token), .source = .fx_login, .team_id = team.id, .team_slug = team.slug },
        .cancel_flag = cancel_flag,
    };
    job.run();
    if (job.failure) |err| return err;
    team.state = job.state;
    traceTeamCheck(index, team.*, job.tries);
}

fn checkTeamBatch(
    alloc: Allocator,
    selection: *TeamSelection,
    access_token: []const u8,
    batch: []const usize,
    checker: TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) Allocator.Error!void {
    var jobs: [team_readiness.max_checks_in_flight]TeamCheckJob = undefined;
    var futures: [team_readiness.max_checks_in_flight]?std.Io.Future(void) = @splat(null);
    for (batch, 0..) |team_index, slot| {
        const team = selection.teams.items[team_index];
        jobs[slot] = .{
            .alloc = alloc,
            .checker = checker,
            // Borrowed: the token and the team outlive the batch.
            .credential = .{ .token = @constCast(access_token), .source = .fx_login, .team_id = team.id, .team_slug = team.slug },
            .cancel_flag = cancel_flag,
        };
        futures[slot] = io_mod.getIo().concurrent(TeamCheckJob.run, .{&jobs[slot]}) catch null;
        // Without a thread to spare, the check runs here.
        if (futures[slot] == null) jobs[slot].run();
    }
    // Every job of the batch lives in this frame, so all of them finish
    // before any failure returns (RULES.md R3.9).
    for (futures[0..batch.len]) |*slot_future| {
        if (slot_future.*) |*future| future.await(io_mod.getIo());
        slot_future.* = null;
    }
    for (jobs[0..batch.len]) |job| {
        if (job.failure) |err| return err;
    }
    for (batch, 0..) |team_index, slot| {
        const team = &selection.teams.items[team_index];
        team.state = jobs[slot].state;
        traceTeamCheck(team_index, team.*, jobs[slot].tries);
    }
}

/// The warning when fx switched to a team that AI Gateway did not answer
/// for. `http_status` 0 means fx could not reach AI Gateway. The team list
/// and `fx teams` share it. The team's name comes from Vercel, so it is
/// written terminal-safe. The caller owns the returned text.
pub fn teamUnansweredText(alloc: Allocator, team_label: []const u8, http_status: u16) Allocator.Error![]u8 {
    if (http_status == 0) {
        return alloc.print("fx could not reach AI Gateway to check {f}. fx switched to it; check your network connection if your next prompt fails.", .{text_utils.terminalSafe(team_label)});
    }
    return alloc.print("AI Gateway did not answer for {f} (HTTP {d}). fx switched to it and retries on your next prompt.", .{ text_utils.terminalSafe(team_label), http_status });
}

/// Why fx kept the team and the provider when a team pick must also switch
/// to AI Gateway and AI Gateway did not answer. `http_status` 0 means fx
/// could not reach AI Gateway. The team list and `fx teams` share it. The
/// caller owns the returned text.
pub fn teamUnansweredSwitchText(alloc: Allocator, team_label: []const u8, http_status: u16) Allocator.Error![]u8 {
    if (http_status == 0) {
        return alloc.print("fx could not reach AI Gateway to check {f}, so it did not switch to AI Gateway. Check your network connection or firewall. The current team and provider are unchanged.", .{text_utils.terminalSafe(team_label)});
    }
    return alloc.print("AI Gateway did not answer for {f} (HTTP {d}), so fx did not switch to AI Gateway. Try again in a moment. The current team and provider are unchanged.", .{ text_utils.terminalSafe(team_label), http_status });
}

/// Records each team fx cannot use as it is, with why, in the sign-in ring
/// for `/trace` (`tests/tla/team_readiness/TeamPick.tla` RefusalRecorded).
/// The record names the team by its row in the list, counted from 1, and
/// never by its id or name.
pub fn traceTeamCheck(index: usize, team: Team, tries: u8) void {
    const row = index + 1;
    switch (team.state) {
        .usable, .unchecked => {},
        .refused => |refused| recordTeamCheck("team={d} outcome=refused reason={t} http_status={d} tries={d}", .{ row, refused.reason, refused.http_status, tries }),
        .busy => |busy| recordTeamCheck("team={d} outcome=busy reason=passing http_status={d} tries={d}", .{ row, busy.http_status, tries }),
        .needs_team_sign_in => |needs| recordTeamCheck("team={d} outcome={s} reason={s} http_status=0 tries=0", .{
            row,
            if (needs.saml) "needs_sso" else "needs_sign_in",
            limitedReason(team.listed.limited_by),
        }),
    }
}

/// Writes one `traceTeamCheck` row to the sign-in ring and to the debug
/// trace, so `fx teams`, which has no `/trace`, keeps it in `FX_TRACE_LOG`.
fn recordTeamCheck(comptime fmt: []const u8, args: anytype) void {
    sign_in_trace.record(.team_check, true, fmt, args);
    debug_trace.logf("auth", "team check " ++ fmt, args);
}

fn limitedReason(limited_by: team_readiness.LimitedBy) []const u8 {
    if (limited_by.scope) return "limited_scope";
    if (limited_by.mfa) return "limited_mfa";
    if (limited_by.invalidated) return "limited_invalidated";
    return "limited";
}

pub const TeamValidationResult = enum {
    accepted,
    rejected,
    /// AI Gateway did not answer, and the caller cannot switch without its
    /// answer: nothing is saved.
    unanswered,
};

pub const TeamValidator = struct {
    context: ?*anyopaque = null,
    validate_fn: *const fn (
        ?*anyopaque,
        credentials.Credential,
    ) std.mem.Allocator.Error!TeamValidationResult,

    pub fn validate(
        self: TeamValidator,
        credential: credentials.Credential,
    ) std.mem.Allocator.Error!TeamValidationResult {
        return self.validate_fn(self.context, credential);
    }
};

/// Validates the proposed token/team authority before the existing selection
/// mutation acquires its lock and commits durable state.
pub fn validateAndSelectTeam(
    alloc: Allocator,
    selection: *const TeamSelection,
    selected_index: usize,
    validator: TeamValidator,
) !SelectedTeam {
    var candidate = try selection.validationCredential(alloc, selected_index);
    defer candidate.deinit(alloc);
    switch (try validator.validate(candidate)) {
        .accepted => {},
        .rejected => return error.TeamValidationFailed,
        .unanswered => return error.TeamUnanswered,
    }
    return selection.select(alloc, selected_index);
}

pub const SignInState = enum {
    idle,
    polling,
    succeeded,
    failed,
    cancelled,
};

pub const SignInSnapshot = struct {
    state: SignInState = .idle,
    /// The flow is polling but its device code is still being requested.
    preparing: bool = false,
    verification_uri: []const u8 = "",
    verification_uri_complete: ?[]const u8 = null,
    user_code: []const u8 = "",
    accepts_manual_code: bool = false,
};

pub const max_manual_code_bytes: usize = 4096;

pub const SignInCompletion = union(enum) {
    vercel: TeamSelection,
    chatgpt: chatgpt_session.Session,
    grok: grok_session.Session,
    google: google_session.Account,

    pub fn deinit(self: *SignInCompletion, alloc: Allocator) void {
        switch (self.*) {
            .vercel => |*selection| selection.deinit(alloc),
            .chatgpt => |*session| session.deinit(alloc),
            .grok => |*session| session.deinit(alloc),
            .google => |*account| account.deinit(alloc),
        }
        self.* = .{ .vercel = .{} };
    }

    pub fn take(self: *SignInCompletion) SignInCompletion {
        const completion = self.*;
        self.* = .{ .vercel = .{} };
        return completion;
    }
};

pub const SignInTransition = union(enum) {
    none,
    succeeded: SignInCompletion,
    failed: anyerror,
    cancelled,
};

pub const PreparedLogin = struct {
    metadata: oauth.Metadata,
    device: oauth.DeviceAuthorization,
    client_id: []u8,

    pub fn deinit(self: *PreparedLogin, alloc: Allocator) void {
        self.metadata.deinit(alloc);
        self.device.deinit(alloc);
        alloc.free(self.client_id);
        self.* = undefined;
    }
};

pub const BrowserPreparedOptions = struct {
    issuer: []const u8,
    authorization_endpoint_suffix: []const u8,
    /// Ownership transfers to the returned login on success.
    token_endpoint: []u8,
    /// Ownership transfers to the returned login on success.
    verification_uri: []u8,
    client_id: []const u8,
    expires_in: i64,
};

/// Builds the device-shaped storage used by browser OAuth flows. On failure,
/// caller-owned option fields remain owned by the caller.
pub fn prepareBrowserLogin(
    alloc: Allocator,
    options: BrowserPreparedOptions,
) !PreparedLogin {
    const issuer = try alloc.dupe(u8, options.issuer);
    errdefer alloc.free(issuer);
    const authorization_endpoint = try alloc.print(
        "{s}{s}",
        .{
            std.mem.trimEnd(u8, options.issuer, "/"),
            options.authorization_endpoint_suffix,
        },
    );
    errdefer alloc.free(authorization_endpoint);
    const device_code = try alloc.dupe(u8, "");
    errdefer secret.zeroAndFree(alloc, device_code);
    const user_code = try alloc.dupe(u8, "");
    errdefer alloc.free(user_code);
    const client_id = try alloc.dupe(u8, options.client_id);
    errdefer alloc.free(client_id);

    return .{
        .metadata = .{
            .issuer = issuer,
            .device_authorization_endpoint = authorization_endpoint,
            .token_endpoint = options.token_endpoint,
        },
        .device = .{
            .device_code = device_code,
            .user_code = user_code,
            .verification_uri = options.verification_uri,
            .expires_in = options.expires_in,
            .interval = 1,
        },
        .client_id = client_id,
    };
}

pub const CompleteSignInFn = *const fn (
    ?*anyopaque,
    Allocator,
    oauth_transport.Provider,
    []const u8,
    []const u8,
    *oauth.TokenSet,
) anyerror!SignInCompletion;
pub const SaveSignInFn = *const fn (?*anyopaque, Allocator, SignInCompletion) anyerror!void;
pub const FinishSignInFn = *const fn (?*anyopaque, Allocator, bool) void;
pub const DeinitSignInContextFn = *const fn (?*anyopaque, Allocator) void;
pub const SubmitManualCodeFn = *const fn (?*anyopaque, Allocator, []const u8) anyerror!void;

pub const SignInRuntimeDeps = struct {
    ctx: ?*anyopaque = null,
    deinit_ctx: ?DeinitSignInContextFn = null,
    oauth_transport: oauth_transport.Provider = oauth_transport.unavailable_provider,
    poll: LoginPollDeps = .{},
    complete: CompleteSignInFn = completeSignIn,
    save: SaveSignInFn = saveSignIn,
    finish: ?FinishSignInFn = null,
    submit_manual_code: ?SubmitManualCodeFn = null,
    /// A Vercel team id the sign-in page asks for, so the page requires
    /// that team's sign-in, such as its SAML single sign-on. Borrowed from
    /// `ctx`, which outlives the flow.
    device_team_id: ?[]const u8 = null,
};

/// What a team sign-in needs besides the sign-in itself.
pub const TeamSignInOptions = struct {
    team_id: []const u8,
    /// Checks the teams with the new login; null skips the checks.
    checker: ?TeamChecker = null,
    /// Frees `checker`'s context when the sign-in ends. Runs once, also
    /// when the sign-in does not start.
    checker_deinit: ?*const fn (?*anyopaque, Allocator) void = null,
};

/// The sign-in runtime's context during a team sign-in.
const TeamSignInContext = struct {
    team_id: []u8,
    checker: ?TeamChecker,
    checker_deinit: ?*const fn (?*anyopaque, Allocator) void,
    cancel_flag: *std.atomic.Value(bool),

    fn of(raw: ?*anyopaque) *TeamSignInContext {
        return @ptrCast(@alignCast(raw.?));
    }

    fn deinit(raw: ?*anyopaque, alloc: Allocator) void {
        const self = of(raw);
        releaseChecker(alloc, self.checker, self.checker_deinit);
        alloc.free(self.team_id);
        alloc.destroy(self);
    }
};

fn releaseChecker(alloc: Allocator, checker: ?TeamChecker, checker_deinit: ?*const fn (?*anyopaque, Allocator) void) void {
    const release = checker_deinit orelse return;
    release(if (checker) |value| value.context else null, alloc);
}

/// `url` with `team_id=<team_id>` added to its query, before any fragment.
/// Vercel's device page then requires that team's sign-in. A team id is
/// letters, digits, `_`, and `-`; any other byte is an error.
fn withTeamQuery(alloc: Allocator, url: []const u8, team_id: []const u8) ![]u8 {
    if (team_id.len == 0) return error.InvalidTeamId;
    for (team_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.InvalidTeamId;
    }
    const fragment_at = std.mem.findScalar(u8, url, '#') orelse url.len;
    const base = url[0..fragment_at];
    const separator: []const u8 = if (std.mem.findScalar(u8, base, '?') == null)
        "?"
    else if (std.mem.endsWith(u8, base, "?") or std.mem.endsWith(u8, base, "&"))
        ""
    else
        "&";
    return alloc.print("{s}{s}team_id={s}{s}", .{ base, separator, team_id, url[fragment_at..] });
}

/// Points the device page of `device` at `team_id`: the page the browser
/// opens, `verification_uri_complete`, and the page the sign-in screen links
/// to, `verification_uri`. A page opened by hand without the team would
/// sign in without the team's own sign-in, so both carry it, as the link
/// that Vercel's CLI opens does (`team_id` on the complete URL).
fn addTeamToDevice(alloc: Allocator, device: *oauth.DeviceAuthorization, team_id: []const u8) !void {
    const url = try withTeamQuery(alloc, device.verification_uri_complete orelse device.verification_uri, team_id);
    errdefer alloc.free(url);
    const shown = try alloc.dupe(u8, url);
    alloc.free(device.verification_uri);
    device.verification_uri = shown;
    if (device.verification_uri_complete) |old| alloc.free(old);
    device.verification_uri_complete = url;
}

/// The tokens of a sign-in that fx dropped after a cancel or a failed
/// completion. The provider granted them, so the caller revokes them. Every
/// field is owned.
pub const DiscardedSignIn = struct {
    access_token: []u8,
    refresh_token: ?[]u8,
    /// The fx login's issuer, or empty for a subscription.
    issuer: []u8,
    client_id: []u8,

    pub fn copy(alloc: Allocator, access_token: []const u8, refresh_token: ?[]const u8, issuer: []const u8, client_id: []const u8) Allocator.Error!DiscardedSignIn {
        const access = try alloc.dupe(u8, access_token);
        errdefer secret.zeroAndFree(alloc, access);
        const refresh = if (refresh_token) |value| try alloc.dupe(u8, value) else null;
        errdefer if (refresh) |value| secret.zeroAndFree(alloc, value);
        const owned_issuer = try alloc.dupe(u8, issuer);
        errdefer alloc.free(owned_issuer);
        return .{ .access_token = access, .refresh_token = refresh, .issuer = owned_issuer, .client_id = try alloc.dupe(u8, client_id) };
    }

    /// The tokens a completion holds, or null when it holds none, such as a
    /// team sign-in that already revoked its login.
    fn ofCompletion(alloc: Allocator, completion: *const SignInCompletion) Allocator.Error!?DiscardedSignIn {
        return switch (completion.*) {
            .vercel => |selection| if (selection.session) |session|
                try copy(alloc, session.access_token, session.refresh_token, session.issuer, session.client_id)
            else
                null,
            .chatgpt => |session| try copy(alloc, session.access_token, session.refresh_token, "", ""),
            .grok => |session| try copy(alloc, session.access_token, session.refresh_token, "", ""),
            .google => |account| try copy(alloc, account.access_token, account.refresh_token, "", account.client_id),
        };
    }

    /// What `pending_revocation` keeps to revoke these tokens for `source`,
    /// or null when they cannot be revoked: every source needs the refresh
    /// token. The result borrows from `self`.
    pub fn keptTokens(self: *const DiscardedSignIn, source: pending_revocation.Source) ?pending_revocation.Tokens {
        const refresh = self.refresh_token orelse return null;
        return switch (source) {
            .fx_login => .{ .refresh_token = refresh, .access_token = self.access_token, .issuer = self.issuer, .client_id = self.client_id },
            .codex, .grok, .google => .{ .refresh_token = refresh },
            .mcp => null,
        };
    }

    pub fn deinit(self: *DiscardedSignIn, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.access_token);
        if (self.refresh_token) |value| secret.zeroAndFree(alloc, value);
        alloc.free(self.issuer);
        alloc.free(self.client_id);
        self.* = undefined;
    }
};

pub const SignInRuntime = struct {
    const Self = @This();

    mutex: std.Io.Mutex = .init,
    state_changed: std.Io.Condition = .init,
    thread: ?std.Thread = null,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    state: SignInState = .idle,
    flow: ?PreparedLogin = null,
    completion: ?SignInCompletion = null,
    failure: ?anyerror = null,
    poll_state: ?LoginPollState = null,
    deps: SignInRuntimeDeps = .{},
    /// Set once when a device code requested on the worker becomes ready, so
    /// the input loop can open the browser for it.
    browser_pending: bool = false,
    /// The SHA-256 of the access token the newest sign-in saved, so a request
    /// that waits for this sign-in can tell the login it saved, before its
    /// team is chosen, from one another fx process saved. Guarded by `mutex`.
    saved_token_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// A token the poll got after a cancel (`LoginPollDeps.granted_after_cancel`).
    /// Only the worker writes it, until `cancel` joins the worker.
    granted_after_cancel: ?oauth.TokenSet = null,
    /// The tokens of the sign-in that a cancel or a failed completion
    /// dropped, until `takeDiscarded`. Only the worker writes it, until
    /// `cancel` or `pollTransition` joins the worker.
    discarded: ?DiscardedSignIn = null,

    /// Starts an fx login sign-in. On native hosts the issuer discovery and
    /// device-code request run on the sign-in worker, so the input loop never
    /// waits on them; `snapshot().preparing` holds until the code arrives.
    pub fn start(
        self: *Self,
        alloc: Allocator,
        transport: oauth_transport.Provider,
    ) !bool {
        if (comptime host_target.is_wasm) {
            const prepared = try prepareLogin(alloc, transport);
            return self.startPrepared(alloc, prepared, .{
                .oauth_transport = transport,
            });
        }
        return self.startPreparedWithMode(alloc, null, .{ .oauth_transport = transport }, false);
    }

    /// Starts a sign-in for one Vercel team that the current login is not
    /// signed in to, such as a team with SAML single sign-on: Vercel's
    /// step-up sign-in. When it succeeds, fx lists and checks the teams with
    /// the new login, and saves it only when `team_readiness.afterTeamSignIn`
    /// says so; else it revokes the new login and the old one stays. The
    /// completion always has the new login's teams, and has its session
    /// only when it was saved.
    pub fn startTeamSignIn(
        self: *Self,
        alloc: Allocator,
        transport: oauth_transport.Provider,
        options: TeamSignInOptions,
    ) !bool {
        if (comptime host_target.is_wasm) {
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return error.TeamSignInUnavailable;
        }
        const context = alloc.create(TeamSignInContext) catch |err| {
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return err;
        };
        const team_id = alloc.dupe(u8, options.team_id) catch |err| {
            alloc.destroy(context);
            releaseChecker(alloc, options.checker, options.checker_deinit);
            return err;
        };
        context.* = .{
            .team_id = team_id,
            .checker = options.checker,
            .checker_deinit = options.checker_deinit,
            .cancel_flag = &self.cancel_requested,
        };
        // From here the deps own the context: every path frees it.
        return self.startPreparedWithMode(alloc, null, .{
            .ctx = context,
            .deinit_ctx = TeamSignInContext.deinit,
            .oauth_transport = transport,
            .complete = completeTeamSignIn,
            .save = saveTeamSignIn,
            .device_team_id = context.team_id,
        }, false);
    }

    /// Whether `token` is the access token the newest sign-in saved.
    pub fn savedToken(self: *Self, token: []const u8) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const saved = self.saved_token_digest orelse return false;
        const digest = tokenDigest(token);
        return std.mem.eql(u8, &saved, &digest);
    }

    /// Returns true once after the worker publishes a device code.
    pub fn takeBrowserPending(self: *Self) bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const pending = self.browser_pending;
        self.browser_pending = false;
        return pending;
    }

    pub fn startPrepared(
        self: *Self,
        alloc: Allocator,
        prepared: PreparedLogin,
        deps: SignInRuntimeDeps,
    ) !bool {
        return self.startPreparedWithMode(alloc, prepared, deps, host_target.is_wasm);
    }

    /// Without `prepared`, the worker requests the device code before it
    /// polls; cooperative hosts have no worker and must pass one.
    fn startPreparedWithMode(
        self: *Self,
        alloc: Allocator,
        prepared: ?PreparedLogin,
        deps: SignInRuntimeDeps,
        comptime cooperative: bool,
    ) !bool {
        const poll_state = if (cooperative) poll: {
            const device = if (prepared) |value| value.device else return error.LoginFlowMissing;
            break :poll LoginPollState.init(deps.poll, device) catch |err| {
                releasePrepared(alloc, prepared);
                if (deps.deinit_ctx) |deinit_ctx| deinit_ctx(deps.ctx, alloc);
                return err;
            };
        } else null;
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.thread != null or self.state == .polling or self.completion != null) {
            self.mutex.unlock(io_mod.getIo());
            releasePrepared(alloc, prepared);
            if (deps.deinit_ctx) |deinit_ctx| deinit_ctx(deps.ctx, alloc);
            return false;
        }
        self.dropDiscarded(alloc);
        self.state = .polling;
        self.failure = null;
        self.flow = prepared;
        self.browser_pending = false;
        self.saved_token_digest = null;
        self.poll_state = poll_state;
        self.deps = deps;
        self.deps.poll.cancel_flag = &self.cancel_requested;
        self.deps.poll.granted_after_cancel = &self.granted_after_cancel;
        self.cancel_requested.store(false, .seq_cst);
        self.mutex.unlock(io_mod.getIo());

        if (cooperative) return true;
        self.thread = std.Thread.spawn(.{}, workerMain, .{ self, alloc }) catch |err| {
            self.mutex.lockUncancelable(io_mod.getIo());
            self.state = .idle;
            self.mutex.unlock(io_mod.getIo());
            self.clearFlow(alloc);
            return err;
        };
        return true;
    }

    pub fn cancel(self: *Self, alloc: Allocator) bool {
        self.cancel_requested.store(true, .seq_cst);
        self.mutex.lockUncancelable(io_mod.getIo());
        const cancelled = self.state == .polling;
        if (cancelled) {
            self.state = .cancelled;
            self.state_changed.broadcast(io_mod.getIo());
        }
        const thread = self.thread;
        self.thread = null;
        self.mutex.unlock(io_mod.getIo());

        if (comptime !host_target.is_wasm) {
            if (thread) |handle| handle.join();
        }
        self.clearFlow(alloc);
        return cancelled;
    }

    pub fn deinit(self: *Self, alloc: Allocator) void {
        _ = self.cancel(alloc);
        if (self.completion) |*selection| selection.deinit(alloc);
        self.completion = null;
        self.dropDiscarded(alloc);
        self.failure = null;
        self.state = .idle;
    }

    /// Hands over the tokens of the sign-in that a cancel or a failed
    /// completion dropped, for the caller to revoke. Call it after `cancel`,
    /// which ends the worker.
    pub fn takeDiscarded(self: *Self) ?DiscardedSignIn {
        const discarded = self.discarded;
        self.discarded = null;
        return discarded;
    }

    /// Keeps the tokens of the sign-in that a cancel or a failed completion
    /// dropped, without a lease, so the next `fx login`, `fx logout`, or TUI
    /// start revokes them. For a caller that exits next, such as a CLI
    /// sign-in. Call it after `cancel`.
    pub fn keepDiscarded(self: *Self, alloc: Allocator, source: pending_revocation.Source) void {
        var discarded = self.takeDiscarded() orelse return;
        defer discarded.deinit(alloc);
        if (comptime host_target.is_wasm) return;
        const tokens = discarded.keptTokens(source) orelse {
            debug_trace.logf("auth", "dropped sign-in tokens not kept source={t} reason=unrevocable", .{source});
            return;
        };
        const kept = pending_revocation.keepUnleased(alloc, source, tokens);
        debug_trace.logf("auth", "dropped sign-in tokens kept to revoke later source={t} kept={}", .{ source, kept });
    }

    fn dropDiscarded(self: *Self, alloc: Allocator) void {
        if (self.granted_after_cancel) |*token| token.deinit(alloc);
        self.granted_after_cancel = null;
        if (self.discarded) |*discarded| {
            debug_trace.logf("auth", "sign-in dropped granted tokens reason=not_taken", .{});
            discarded.deinit(alloc);
        }
        self.discarded = null;
    }

    /// Keeps a copy of a token set's secrets that a cancel or a failed
    /// completion dropped, for the caller to revoke. On the worker.
    fn keepDiscardedToken(self: *Self, alloc: Allocator, flow: *const PreparedLogin, token: *const oauth.TokenSet) void {
        if (self.discarded != null or token.access_token.len == 0) return;
        self.discarded = DiscardedSignIn.copy(alloc, token.access_token, token.refresh_token, flow.metadata.issuer, flow.client_id) catch {
            debug_trace.logf("auth", "sign-in dropped granted tokens it did not save reason=out_of_memory", .{});
            return;
        };
        debug_trace.logf("auth", "sign-in kept granted tokens it did not save to revoke them", .{});
    }

    /// `keepDiscardedToken` for a completion, which holds the tokens once
    /// the provider's completion took them out of the token set.
    fn keepDiscardedCompletion(self: *Self, alloc: Allocator, completion: *const SignInCompletion) void {
        if (self.discarded != null) return;
        self.discarded = DiscardedSignIn.ofCompletion(alloc, completion) catch {
            debug_trace.logf("auth", "sign-in dropped granted tokens after cancel reason=out_of_memory", .{});
            return;
        };
        if (self.discarded != null) debug_trace.logf("auth", "sign-in kept granted tokens after cancel to revoke them", .{});
    }

    /// Moves the token the poll got after a cancel into `discarded`.
    fn keepGrantedAfterCancel(self: *Self, alloc: Allocator, flow: *const PreparedLogin) void {
        var token = self.granted_after_cancel orelse return;
        self.granted_after_cancel = null;
        defer token.deinit(alloc);
        self.keepDiscardedToken(alloc, flow, &token);
    }

    pub fn snapshot(self: *const Self) SignInSnapshot {
        const mutable = @constCast(self);
        mutable.mutex.lockUncancelable(io_mod.getIo());
        defer mutable.mutex.unlock(io_mod.getIo());
        const flow = self.flow orelse return .{
            .state = self.state,
            .preparing = self.state == .polling,
        };
        return .{
            .state = self.state,
            .verification_uri = flow.device.verification_uri,
            .verification_uri_complete = flow.device.verification_uri_complete,
            .user_code = flow.device.user_code,
            .accepts_manual_code = self.deps.submit_manual_code != null,
        };
    }

    pub fn submitManualCode(self: *Self, alloc: Allocator, code: []const u8) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .polling) return false;
        const submit = self.deps.submit_manual_code orelse return false;
        try submit(self.deps.ctx, alloc, code);
        return true;
    }

    pub fn browserUrlAlloc(self: *Self, alloc: Allocator) !?[]u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const flow = self.flow orelse return null;
        const url = flow.device.verification_uri_complete orelse flow.device.verification_uri;
        return try alloc.dupe(u8, url);
    }

    pub fn pollTransition(self: *Self, alloc: Allocator) SignInTransition {
        self.mutex.lockUncancelable(io_mod.getIo());
        const terminal = switch (self.state) {
            .succeeded, .failed, .cancelled => true,
            .idle, .polling => false,
        };
        const thread = if (terminal) self.thread else null;
        if (terminal) self.thread = null;
        self.mutex.unlock(io_mod.getIo());
        if (!terminal) return .none;

        if (comptime !host_target.is_wasm) {
            if (thread) |handle| handle.join();
        }
        self.clearFlow(alloc);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const state = self.state;
        self.state = .idle;
        return switch (state) {
            .succeeded => blk: {
                const completion = self.completion orelse break :blk .{ .failed = error.LoginCompletionMissing };
                self.completion = null;
                break :blk .{ .succeeded = completion };
            },
            .failed => blk: {
                const failure = self.failure orelse error.OAuthRequestFailed;
                self.failure = null;
                break :blk .{ .failed = failure };
            },
            .cancelled => .cancelled,
            .idle, .polling => .none,
        };
    }

    /// Requests the device code for a flow started without one, through a
    /// transport `cancel` can stop. Returns whether the flow can poll.
    fn prepareFlow(self: *Self, alloc: Allocator) bool {
        var transport: oauth_transport.Cancellable = .{ .inner = self.deps.oauth_transport, .cancel_flag = &self.cancel_requested };
        var prepared = prepareLogin(alloc, transport.provider()) catch |err| {
            self.publishFailure(err);
            return false;
        };
        if (self.deps.device_team_id) |team_id| addTeamToDevice(alloc, &prepared.device, team_id) catch |err| {
            prepared.deinit(alloc);
            self.publishFailure(err);
            return false;
        };
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.state != .polling or self.cancel_requested.load(.seq_cst)) {
            self.mutex.unlock(io_mod.getIo());
            debug_trace.logf("auth", "sign-in dropped prepared device code reason=cancelled", .{});
            var discarded = prepared;
            discarded.deinit(alloc);
            return false;
        }
        self.flow = prepared;
        self.browser_pending = true;
        self.mutex.unlock(io_mod.getIo());
        return true;
    }

    fn workerMain(self: *Self, alloc: Allocator) void {
        defer self.finishAttempt(alloc);
        if (self.flow == null and !self.prepareFlow(alloc)) return;
        const flow = if (self.flow) |*prepared| prepared else return;
        var prompt = BrowserOpenPrompt{ .url = flow.device.verification_uri };
        var token = pollForTokenWithDeps(
            alloc,
            self.deps.oauth_transport,
            flow.metadata,
            flow.client_id,
            flow.device,
            &prompt,
            self.deps.poll,
        ) catch |err| {
            self.keepGrantedAfterCancel(alloc, flow);
            self.publishFailure(err);
            return;
        };
        defer token.deinit(alloc);

        self.completeToken(alloc, &token);
    }

    pub fn pulse(self: *Self, alloc: Allocator) void {
        if (comptime !host_target.is_wasm) return;
        self.pulseCooperative(alloc);
    }

    fn pulseCooperative(self: *Self, alloc: Allocator) void {
        if (self.state != .polling) return;
        defer self.finishAttempt(alloc);
        const flow = if (self.flow) |*prepared| prepared else return;
        const poll_state = if (self.poll_state) |*state| state else {
            self.publishFailure(error.LoginPollStateMissing);
            return;
        };
        const step = pollTokenStep(
            alloc,
            self.deps.oauth_transport,
            flow.metadata,
            flow.client_id,
            flow.device,
            self.deps.poll,
            poll_state,
        ) catch |err| {
            self.keepGrantedAfterCancel(alloc, flow);
            self.publishFailure(err);
            return;
        };
        switch (step) {
            .waiting => {},
            .succeeded => |token| {
                var owned = token;
                defer owned.deinit(alloc);
                self.completeToken(alloc, &owned);
            },
        }
    }

    fn completeToken(self: *Self, alloc: Allocator, token: *oauth.TokenSet) void {
        const flow = if (self.flow) |*prepared| prepared else {
            self.publishFailure(error.LoginFlowMissing);
            return;
        };
        if (self.cancel_requested.load(.seq_cst)) {
            debug_trace.logf("auth", "sign-in discarded token after cancel", .{});
            self.keepDiscardedToken(alloc, flow, token);
            return;
        }
        var transport: oauth_transport.Cancellable = .{ .inner = self.deps.oauth_transport, .cancel_flag = &self.cancel_requested };
        var completion = self.deps.complete(
            self.deps.ctx,
            alloc,
            transport.provider(),
            flow.metadata.issuer,
            flow.client_id,
            token,
        ) catch |err| {
            // A completion that fails before it takes the tokens, such as a
            // team list or an account lookup that fails or a cancel stops,
            // leaves the granted tokens in `token`: nothing saves them, so
            // they are kept for the caller to revoke.
            self.keepDiscardedToken(alloc, flow, token);
            self.publishFailure(err);
            return;
        };
        defer completion.deinit(alloc);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .polling or self.cancel_requested.load(.seq_cst)) {
            debug_trace.logf("auth", "sign-in discarded session after cancel state={t}", .{self.state});
            self.keepDiscardedCompletion(alloc, &completion);
            return;
        }
        self.deps.save(self.deps.ctx, alloc, completion) catch |err| {
            debug_trace.logf("auth", "sign-in session save failed err={s}", .{@errorName(err)});
            self.failure = signInPersistenceError(err);
            self.state = .failed;
            self.state_changed.broadcast(io_mod.getIo());
            return;
        };
        if (completionAccessToken(&completion)) |access_token| self.saved_token_digest = tokenDigest(access_token);
        self.completion = completion.take();
        self.state = .succeeded;
        self.state_changed.broadcast(io_mod.getIo());
    }

    fn publishFailure(self: *Self, err: anyerror) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.state != .polling or self.cancel_requested.load(.seq_cst)) {
            debug_trace.logf(
                "auth",
                "sign-in suppressed post-cancel failure err={s} state={t}",
                .{ @errorName(err), self.state },
            );
            return;
        }
        if (err == error.Cancelled) {
            self.state = .cancelled;
            self.state_changed.broadcast(io_mod.getIo());
            return;
        }
        self.failure = err;
        self.state = .failed;
        self.state_changed.broadcast(io_mod.getIo());
    }

    fn clearFlow(self: *Self, alloc: Allocator) void {
        self.finishAttempt(alloc);
        self.mutex.lockUncancelable(io_mod.getIo());
        var flow = self.flow;
        const deps = self.deps;
        self.flow = null;
        self.poll_state = null;
        self.deps = .{};
        self.browser_pending = false;
        self.mutex.unlock(io_mod.getIo());
        if (flow) |*prepared| prepared.deinit(alloc);
        if (deps.deinit_ctx) |deinit_ctx| deinit_ctx(deps.ctx, alloc);
    }

    // Notify once after persistence, outside the state lock. A disconnected
    // browser cannot turn a committed credential into a failed sign-in.
    fn finishAttempt(self: *Self, alloc: Allocator) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        if (self.state == .polling) {
            self.mutex.unlock(io_mod.getIo());
            return;
        }
        const finish = self.deps.finish;
        self.deps.finish = null;
        const ctx = self.deps.ctx;
        const saved = self.state == .succeeded;
        self.mutex.unlock(io_mod.getIo());
        if (finish) |notify| notify(ctx, alloc, saved);
    }
};

fn releasePrepared(alloc: Allocator, prepared: ?PreparedLogin) void {
    var owned = prepared orelse return;
    owned.deinit(alloc);
}

fn prepareLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !PreparedLogin {
    try credentials.requireSignInStorage(.fx_login);
    var client_id = oauth_session.configuredClientId() orelse return LoginError.ClientIdMissing;
    const issuer_url = try oauth_session.configuredIssuerUrl();

    var metadata = try oauth.discover(alloc, transport, issuer_url);
    errdefer metadata.deinit(alloc);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.device_authorization_endpoint);
    try oauth_session.validateE2EEndpoint(issuer_url, metadata.token_endpoint);

    var device = oauth.requestDeviceAuthorization(alloc, transport, metadata, client_id) catch |err| fallback: {
        if (err != oauth.OAuthError.InvalidClient or std.mem.eql(u8, client_id, oauth_session.default_client_id)) return err;
        client_id = oauth_session.default_client_id;
        break :fallback try oauth.requestDeviceAuthorization(alloc, transport, metadata, client_id);
    };
    errdefer device.deinit(alloc);
    const owned_client_id = try alloc.dupe(u8, client_id);
    return .{
        .metadata = metadata,
        .device = device,
        .client_id = owned_client_id,
    };
}

fn completeSignIn(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
) !SignInCompletion {
    var teams = try fetchTeamsForSignIn(alloc, transport, token.access_token, issuer_url);
    errdefer freeTeams(alloc, &teams);
    const now_ms = io_mod.milliTimestamp();
    // The new login starts on the person's team, so the team picker selects
    // it and closing the picker keeps it.
    const session = try take_login_session(alloc, issuer_url, client_id, token, savedLoginTeam(alloc, teams.items), now_ms);
    return .{ .vercel = .{
        .session = session,
        .teams = teams,
    } };
}

fn saveSignIn(_: ?*anyopaque, alloc: Allocator, completion: SignInCompletion) !void {
    const session = switch (completion) {
        .vercel => |selection| selection.session orelse return LoginError.NoSession,
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    };
    try oauth_session.saveNewSession(alloc, session);
}

/// Lists and checks the teams with a team sign-in's new login, on the
/// sign-in worker. A login that cannot use the team is revoked and left out
/// of the completion, so nothing saves it.
fn completeTeamSignIn(
    raw_context: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
) !SignInCompletion {
    const context = TeamSignInContext.of(raw_context);
    var selection: TeamSelection = .{ .teams = try fetchTeamsForSignIn(alloc, transport, token.access_token, issuer_url) };
    errdefer selection.deinit(alloc);
    const target_index = teamIndexById(selection.teams.items, context.team_id);
    const target: ?*const Team = if (target_index) |index| &selection.teams.items[index] else null;
    selection.session = try take_login_session(alloc, issuer_url, client_id, token, target, io_mod.milliTimestamp());
    if (context.checker) |checker| {
        // The save rests on the team itself, so fx asks about it first, by
        // itself, with every try and no list time limit: a team past the
        // list's checks is never saved unchecked.
        if (target_index) |index| try checkOneTeam(alloc, &selection, index, checker, context.cancel_flag);
        // A login that cannot use its own team is revoked, so its other
        // teams need no requests.
        const target_state: ?team_readiness.State = if (target_index) |index| selection.teams.items[index].state else null;
        if (team_readiness.savesNewLogin(team_readiness.afterTeamSignIn(target_state))) {
            try checkTeams(alloc, &selection, checker, context.cancel_flag);
        }
    }

    const plan = team_readiness.afterTeamSignIn(if (target_index) |index| selection.teams.items[index].state else null);
    sign_in_trace.record(.team_sso, !team_readiness.savesNewLogin(plan), "outcome=signed_in plan={t}", .{plan});
    if (team_readiness.savesNewLogin(plan)) return .{ .vercel = selection };

    revokeLoggedOutSession(alloc, transport, selection.session.?) catch |err| {
        if (err == error.OutOfMemory) return err;
        // A cancel stops the revocation too, so the session stays in the
        // completion, and the sign-in hands it to its caller to revoke.
        if (context.cancel_flag.load(.seq_cst)) return .{ .vercel = selection };
        // A revocation that could work later is kept for the next start.
        const kept = pending_revocation.retryable(err) and pending_revocation.keepUnleased(alloc, .fx_login, keptTokens(selection.session.?));
        debug_trace.logf("auth", "team sign-in login not revoked err={s} kept={}", .{ @errorName(err), kept });
        sign_in_trace.record(.team_sso, true, "outcome=revoke_failed", .{});
    };
    var session = selection.session.?;
    selection.session = null;
    session.deinit(alloc);
    return .{ .vercel = selection };
}

/// Saves a team sign-in's new login, when `completeTeamSignIn` kept it.
fn saveTeamSignIn(_: ?*anyopaque, alloc: Allocator, completion: SignInCompletion) !void {
    switch (completion) {
        .vercel => |selection| if (selection.session) |session| try oauth_session.saveNewSession(alloc, session),
        .chatgpt, .grok, .google => return error.InvalidSignInCompletion,
    }
}

fn teamIndexById(teams: []const Team, team_id: []const u8) ?usize {
    for (teams, 0..) |team, index| {
        if (std.mem.eql(u8, team.id, team_id)) return index;
    }
    return null;
}

fn tokenDigest(token: []const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(token, &digest, .{});
    return digest;
}

/// The access token `completion` saves, or null when it holds no session.
fn completionAccessToken(completion: *const SignInCompletion) ?[]const u8 {
    return switch (completion.*) {
        .vercel => |*selection| if (selection.session) |*session| session.access_token else null,
        .chatgpt => |*session| session.access_token,
        .grok => |*session| session.access_token,
        .google => |*account| account.access_token,
    };
}

fn signInPersistenceError(err: anyerror) (Allocator.Error || error{CredentialPersistenceFailed}) {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.CredentialPersistenceFailed;
}

pub fn runLogin(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    url_opener: host.UrlOpener,
) !void {
    // A hung-up terminal ends the sign-in before any request or address (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    try failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    var prepared = try prepareLogin(alloc, transport);
    defer prepared.deinit(alloc);

    const display_url = prepared.device.verification_uri_complete orelse prepared.device.verification_uri;
    try writeStdout("Open ");
    try writeStdout(display_url);
    try writeStdout("\nCode: ");
    try writeStdout(prepared.device.user_code);
    try writeStdout("\n\n");

    var browser_prompt = try BrowserOpenPrompt.init(display_url);
    try browser_prompt.writeWaitingMessage();

    var token = try pollForTokenWithPrompt(
        alloc,
        transport,
        prepared.metadata,
        prepared.client_id,
        prepared.device,
        &browser_prompt,
        url_opener,
    );
    defer token.deinit(alloc);

    // Until the session takes the tokens, a cancel, a hang-up, or a team list
    // that fails leaves a granted login that nothing saves: keep it for the
    // next fx login, fx logout, or start to revoke, as a stopped subscription
    // sign-in does.
    var teams = fetchTeamsForSignIn(alloc, transport, token.access_token, prepared.metadata.issuer) catch |err| {
        keepUnsavedLogin(alloc, &token, prepared.metadata.issuer, prepared.client_id, err);
        return err;
    };
    defer freeTeams(alloc, &teams);
    const saved_team = savedLoginTeam(alloc, teams.items);
    const selected_team_index = selectTeam(alloc, teams.items, if (saved_team) |team| team.id else null) catch |err| {
        keepUnsavedLogin(alloc, &token, prepared.metadata.issuer, prepared.client_id, err);
        return err;
    };
    const selected_team = if (selected_team_index) |index| &teams.items[index] else null;

    const now_ms = io_mod.milliTimestamp();
    // A grant that cannot become a session, such as one with an `expires_in`
    // of 0, fails here before the session takes the tokens.
    var session = take_login_session(
        alloc,
        prepared.metadata.issuer,
        prepared.client_id,
        &token,
        selected_team,
        now_ms,
    ) catch |err| {
        keepUnsavedLogin(alloc, &token, prepared.metadata.issuer, prepared.client_id, err);
        return err;
    };
    defer session.deinit(alloc);

    oauth_session.saveNewSession(alloc, session) catch |err| {
        debug_trace.logf("auth", "sign-in session save failed err={s}", .{@errorName(err)});
        return signInPersistenceError(err);
    };
}

/// Keeps a granted fx login that `runLogin` stops before it saves, unleased,
/// so the next fx login, fx logout, or TUI start revokes it at once
/// (`pending_revocation.keepUnleased`).
fn keepUnsavedLogin(alloc: Allocator, token: *const oauth.TokenSet, issuer: []const u8, client_id: []const u8, err: anyerror) void {
    const refresh = token.refresh_token orelse {
        debug_trace.logf("auth", "sign-in stopped before save err={s} kept=false reason=no_refresh_token", .{@errorName(err)});
        return;
    };
    const kept = pending_revocation.keepUnleased(alloc, .fx_login, .{
        .refresh_token = refresh,
        .access_token = token.access_token,
        .issuer = issuer,
        .client_id = client_id,
    });
    debug_trace.logf("auth", "sign-in stopped before save err={s} kept={}", .{ @errorName(err), kept });
}

/// The team a new fx login starts on, so signing in again keeps the person's
/// team instead of the first team of the list: the saved login's team, else
/// the team fx kept when it retired the last login (`oauth_session.loadKeptTeam`),
/// when the new account's list has it. Null means the first team; the trace
/// says why, without naming the team.
fn savedLoginTeam(alloc: Allocator, teams: []const Team) ?*const Team {
    if (teams.len == 0) return null;
    var saved = oauth_session.load(alloc) catch |err| blk: {
        debug_trace.logf("auth", "saved login not read for the team choice err={s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (saved) |*session| session.deinit(alloc);
    if (saved) |session| {
        if (session.team_id != null or session.team_slug != null) {
            return startingTeam(teams, session.team_id, session.team_slug, "saved_login");
        }
    }
    var kept = oauth_session.loadKeptTeam(alloc) orelse {
        debug_trace.logf("auth", "sign-in starts on the first team reason=no_known_team", .{});
        return null;
    };
    defer kept.deinit(alloc);
    return startingTeam(teams, kept.id, kept.slug, "kept_team");
}

fn startingTeam(teams: []const Team, id: ?[]const u8, slug: ?[]const u8, comptime source: []const u8) ?*const Team {
    const team = teamIn(teams, id, slug) orelse {
        debug_trace.logf("auth", "sign-in starts on the first team reason=" ++ source ++ "_not_in_list", .{});
        return null;
    };
    debug_trace.logf("auth", "sign-in starts on a known team source=" ++ source, .{});
    return team;
}

/// The team in `teams` with the id `id`, else with the slug `slug`.
fn teamIn(teams: []const Team, id: ?[]const u8, slug: ?[]const u8) ?*const Team {
    if (id) |value| for (teams) |*team| {
        if (std.mem.eql(u8, team.id, value)) return team;
    };
    if (slug) |value| for (teams) |*team| {
        if (std.mem.eql(u8, team.slug, value)) return team;
    };
    return null;
}

fn take_login_session(
    alloc: Allocator,
    issuer_url: []const u8,
    client_id: []const u8,
    token: *oauth.TokenSet,
    selected_team: ?*const Team,
    now_ms: i64,
) !oauth_session.Session {
    const refresh_token = token.refresh_token orelse return LoginError.NoRefreshToken;
    const expires_at_ms = try oauth.expiryTimestampMs(now_ms, token.expires_in);
    const owned_issuer = try alloc.dupe(u8, issuer_url);
    errdefer alloc.free(owned_issuer);
    const owned_client_id = try alloc.dupe(u8, client_id);
    errdefer alloc.free(owned_client_id);
    const team_slug = if (selected_team) |team| try alloc.dupe(u8, team.slug) else null;
    errdefer if (team_slug) |value| alloc.free(value);
    const team_id = if (selected_team) |team| try alloc.dupe(u8, team.id) else null;
    errdefer if (team_id) |value| alloc.free(value);

    const session = oauth_session.Session{
        .issuer = owned_issuer,
        .client_id = owned_client_id,
        .access_token = token.access_token,
        .refresh_token = refresh_token,
        .expires_at_ms = expires_at_ms,
        .scope = token.scope,
        .token_type = token.token_type,
        .team_slug = team_slug,
        .team_id = team_id,
    };
    token.access_token = &.{};
    token.refresh_token = null;
    token.scope = &.{};
    token.token_type = &.{};
    if (oauth.missingGrantedScope(oauth.default_scope, session.scope)) |missing| {
        debug_trace.logf(
            "auth",
            "issuer reduced the grant missing_scope={s} granted={s}",
            .{ missing, session.scope },
        );
    }
    return session;
}

/// `fx teams`. `checker` checks each team before the list shows, as the TUI
/// does; null skips the checks. The caller sets `cancel_flag` to stop the
/// team list and the checks, such as when the terminal hangs up; `runTeams`
/// then returns `error.Cancelled` before it sends another request. A refresh
/// of the login stops only until it starts to send
/// (`oauth_transport.Cancellable` `cancel_until_sent`).
pub fn runTeams(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    validator: TeamValidator,
    checker: ?TeamChecker,
    cancel_flag: *std.atomic.Value(bool),
) !void {
    var cancellable: oauth_transport.Cancellable = .{ .inner = transport, .cancel_flag = cancel_flag, .cancel_until_sent = true };
    var selection = try loadTeamSelection(alloc, cancellable.provider());
    defer selection.deinit(alloc);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    if (checker) |value| try checkTeams(alloc, &selection, value, cancel_flag);
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;

    const selected_index = (try selectTeam(alloc, selection.teams.items, selection.currentTeam())) orelse
        return LoginError.NoTeams;
    const selected = selection.teams.items[selected_index];
    switch (team_readiness.pickPlan(selected.state)) {
        // The CLI has no team sign-in; the TUI's /login does it.
        .sign_in_to_team => return error.TeamNeedsSignIn,
        // fx knows the answer, so it sends no request.
        .show_refusal => return error.TeamValidationFailed,
        .switch_now, .switch_with_warning, .check_first => {},
    }
    var changed_team = try validateAndSelectTeam(alloc, &selection, selected_index, validator);
    defer changed_team.deinit(alloc);
    const line = try selectedTeamText(alloc, selected);
    defer alloc.free(line);
    try writeStdout(line);
}

/// The line `fx teams` prints for the team it switched to. The name and
/// slug come from Vercel. The caller owns the returned text.
fn selectedTeamText(alloc: Allocator, team: Team) Allocator.Error![]u8 {
    return alloc.print("Selected Vercel team: {f} ({f}).\n", .{ text_utils.terminalSafe(team.name), text_utils.terminalSafe(team.slug) });
}

pub fn loadTeamSelection(
    alloc: Allocator,
    transport: oauth_transport.Provider,
) !TeamSelection {
    var session = blk: {
        var mutation = (try oauth_session.beginExistingMutation()) orelse return LoginError.NoSession;
        defer mutation.deinit();

        var loaded = (try mutation.load(alloc)) orelse return LoginError.NoSession;
        errdefer loaded.deinit(alloc);
        if (loaded.expired(io_mod.milliTimestamp())) {
            try credentials.refreshFxSession(alloc, transport, &mutation, &loaded);
        }
        break :blk loaded;
    };
    errdefer session.deinit(alloc);

    const teams = try fetchTeams(alloc, transport, session.access_token, session.issuer);
    return .{
        .session = session,
        .teams = teams,
    };
}

fn sameCredentialState(left: oauth_session.Session, right: oauth_session.Session) bool {
    return left.expires_at_ms == right.expires_at_ms and
        std.mem.eql(u8, left.issuer, right.issuer) and
        std.mem.eql(u8, left.client_id, right.client_id) and
        std.mem.eql(u8, left.access_token, right.access_token) and
        std.mem.eql(u8, left.refresh_token, right.refresh_token) and
        std.mem.eql(u8, left.scope, right.scope) and
        std.mem.eql(u8, left.token_type, right.token_type);
}

pub fn logout(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    before_revocation: ?oauth.BeforeRevocation,
) !LogoutResult {
    var local = try logoutLocally(alloc);
    defer if (local.session) |*session| session.deinit(alloc);
    var result = local.result;
    if (local.session) |session| {
        if (before_revocation) |notice| notice.run(notice.context);
        revokeLoggedOutSession(alloc, transport, session) catch |err| {
            result.remote_revocation_failed = true;
            result.retry_kept = local.kept != null and pending_revocation.retryable(err);
            if (local.kept != null and !result.retry_kept) pending_revocation.forget(alloc, .fx_login, session.refresh_token);
            return result;
        };
        if (local.kept != null) pending_revocation.forget(alloc, .fx_login, session.refresh_token);
    }
    return result;
}

/// The outcome of deleting the saved fx login session, with the deleted
/// session kept so its tokens can still be revoked.
pub const LocalLogout = struct {
    result: LogoutResult = .{},
    /// Owned by the caller when set; release it with `Session.deinit` using
    /// the allocator passed to `logoutLocally`.
    session: ?oauth_session.Session = null,
    /// The lease this fx holds on `session`'s tokens, kept to revoke later
    /// (`pending_revocation`), while it sends the revocation; null when they
    /// were not kept. Forget them once the revocation is confirmed.
    kept: ?pending_revocation.Lease = null,
};

/// Deletes the saved fx login session without contacting the issuer. Revoke
/// the returned session with `revokeLoggedOutSession`, then release it.
pub fn logoutLocally(alloc: Allocator) LogoutError!LocalLogout {
    var session: ?oauth_session.Session = null;
    var session_load_failed = false;
    var kept: ?pending_revocation.Lease = null;
    const delete_result = blk: {
        var mutation = (oauth_session.beginExistingMutation() catch {
            return LogoutError.SessionDeleteFailed;
        }) orelse return .{};
        defer mutation.deinit();
        session = mutation.load(alloc) catch |err| switch (err) {
            error.InvalidAuthSession => null,
            else => load: {
                session_load_failed = true;
                break :load null;
            },
        };
        // Kept before the login is deleted, so a revocation that never
        // completes still leaves the tokens for a later retry.
        if (session) |loaded| kept = pending_revocation.keep(alloc, .fx_login, keptTokens(loaded));
        const deleted = mutation.delete(alloc) catch oauth_session.DeleteResult{
            .local_cleanup_failed = true,
        };
        // Signing out forgets the team fx kept for the next sign-in.
        if (mutation.forgetTeam()) |forgotten| {
            if (forgotten) debug_trace.logf("auth", "kept team forgotten reason=logout", .{});
        } else |err| {
            debug_trace.logf("auth", "kept team not forgotten err={s}", .{@errorName(err)});
        }
        break :blk deleted;
    };
    if (kept != null and !delete_result.session_deleted) {
        // The login is still saved, so its tokens must not be revoked later.
        pending_revocation.forget(alloc, .fx_login, session.?.refresh_token);
        kept = null;
    }
    return .{
        .result = .{
            .session_deleted = delete_result.session_deleted,
            .local_durability_failed = delete_result.local_cleanup_failed,
            .remote_revocation_failed = session_load_failed,
        },
        .session = session,
        .kept = kept,
    };
}

fn keptTokens(session: oauth_session.Session) pending_revocation.Tokens {
    return .{
        .refresh_token = session.refresh_token,
        .access_token = session.access_token,
        .issuer = session.issuer,
        .client_id = session.client_id,
    };
}

/// Revokes the fx login sign-outs that earlier logouts kept because the
/// issuer did not confirm them (`pending_revocation.retry`).
pub fn retryKeptSignOuts(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    before_revocation: ?oauth.BeforeRevocation,
) pending_revocation.RetryOutcome {
    return pending_revocation.retry(alloc, .fx_login, .{ .context = &transport, .run = revokeKept }, before_revocation);
}

fn revokeKept(context: *const anyopaque, alloc: Allocator, tokens: pending_revocation.Tokens) anyerror!void {
    const transport: *const oauth_transport.Provider = @ptrCast(@alignCast(context));
    if (tokens.access_token.len == 0 or tokens.issuer.len == 0 or tokens.client_id.len == 0) return error.KeptSignOutUnusable;
    return revokeTokens(alloc, transport.*, tokens.issuer, tokens.client_id, tokens.refresh_token, tokens.access_token);
}

/// Revokes a signed-out session's refresh and access tokens at its issuer.
pub fn revokeLoggedOutSession(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    session: oauth_session.Session,
) !void {
    return revokeTokens(alloc, transport, session.issuer, session.client_id, session.refresh_token, session.access_token);
}

fn revokeTokens(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    issuer: []const u8,
    client_id: []const u8,
    refresh_token: []const u8,
    access_token: []const u8,
) !void {
    var metadata = try oauth.discover(alloc, transport, issuer);
    defer metadata.deinit(alloc);
    const endpoint = metadata.revocation_endpoint orelse return error.RevocationEndpointMissing;
    try oauth_session.validateE2EEndpoint(issuer, endpoint);
    const refresh_result = oauth.revokeToken(
        alloc,
        transport,
        endpoint,
        client_id,
        refresh_token,
        .refresh_token,
    );
    const access_result = oauth.revokeToken(
        alloc,
        transport,
        endpoint,
        client_id,
        access_token,
        .access_token,
    );
    try refresh_result;
    try access_result;
}

fn pollForTokenWithPrompt(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    prompt: *BrowserOpenPrompt,
    url_opener: host.UrlOpener,
) !oauth.TokenSet {
    // The CLI owns this process's stdin and stdout, so only this wait checks
    // them for a hang-up and reads Enter from stdin; a `SignInRuntime` worker
    // keeps the defaults, which never read process stdio.
    return pollForTokenWithDeps(alloc, transport, metadata, client_id, device, prompt, .{
        .url_opener = url_opener,
        .terminal_hung_up = if (host_target.is_wasm) unavailableTerminalHungUp else realTerminalHungUp,
        .wait_for_enter = if (host_target.is_wasm) unavailableWaitForEnter else realWaitForEnter,
    });
}

pub const LoginPollDeps = struct {
    ctx: ?*anyopaque = null,
    now_ms: *const fn (?*anyopaque) i64 = realNowMs,
    poll_device_token: *const fn (
        ?*anyopaque,
        Allocator,
        oauth_transport.Provider,
        oauth.Metadata,
        []const u8,
        []const u8,
        *std.atomic.Value(bool),
        std.Io.Clock.Timestamp,
    ) anyerror!oauth.PollResult = realPollDeviceToken,
    sleep_ms: *const fn (?*anyopaque, u64) void = realSleepMs,
    terminal_hung_up: *const fn (?*anyopaque) error{TerminalHungUp}!void = unavailableTerminalHungUp,
    wait_for_enter: *const fn (?*anyopaque, u64) error{TerminalHungUp}!bool = unavailableWaitForEnter,
    url_opener: host.UrlOpener = host.unavailable_url_opener,
    is_cancelled: *const fn (?*anyopaque) bool = neverCancelled,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    request_timeout_ms: i64 = poll_request_timeout_ms,
    /// Where a token the provider granted after a cancel goes, so its owner
    /// can revoke it. Null drops it.
    granted_after_cancel: ?*?oauth.TokenSet = null,
};

const LoginPollState = struct {
    expires_at_ms: i64,
    interval_ms: u64,
    next_poll_at_ms: i64,

    fn init(deps: LoginPollDeps, device: oauth.DeviceAuthorization) !LoginPollState {
        const now_ms = deps.now_ms(deps.ctx);
        return .{
            .expires_at_ms = try oauth.expiryTimestampMs(now_ms, device.expires_in),
            .interval_ms = try poll_interval_ms(device.interval),
            .next_poll_at_ms = now_ms,
        };
    }

    fn scheduleNext(self: *LoginPollState, now_ms: i64) !void {
        const interval_ms = std.math.cast(i64, self.interval_ms) orelse
            return oauth.OAuthError.InvalidOAuthResponse;
        self.next_poll_at_ms = std.math.add(i64, now_ms, interval_ms) catch
            return oauth.OAuthError.InvalidOAuthResponse;
    }

    fn waitMs(self: LoginPollState, now_ms: i64) u64 {
        if (now_ms >= self.next_poll_at_ms) return 0;
        return @intCast(self.next_poll_at_ms - now_ms);
    }
};

const LoginPollStep = union(enum) {
    waiting,
    succeeded: oauth.TokenSet,
};

fn pollForTokenWithDeps(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    prompt: *BrowserOpenPrompt,
    deps: LoginPollDeps,
) !oauth.TokenSet {
    var state = try LoginPollState.init(deps, device);
    while (true) {
        switch (try pollTokenStep(alloc, transport, metadata, client_id, device, deps, &state)) {
            .succeeded => |token| return token,
            .waiting => {
                const wait_ms = state.waitMs(deps.now_ms(deps.ctx));
                if (wait_ms > 0) try waitBetweenPolls(alloc, prompt, deps, wait_ms);
            },
        }
    }
}

fn pollTokenStep(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device: oauth.DeviceAuthorization,
    deps: LoginPollDeps,
    state: *LoginPollState,
) !LoginPollStep {
    const now_ms = deps.now_ms(deps.ctx);
    if (now_ms >= state.expires_at_ms) return LoginError.LoginTimedOut;
    if (pollCancelled(deps)) return error.Cancelled;
    if (now_ms < state.next_poll_at_ms) return .waiting;

    var local_cancel_flag = std.atomic.Value(bool).init(false);
    const cancel_flag = deps.cancel_flag orelse &local_cancel_flag;
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(deps.request_timeout_ms),
    });
    switch (try deps.poll_device_token(
        deps.ctx,
        alloc,
        transport,
        metadata,
        client_id,
        device.device_code,
        cancel_flag,
        deadline,
    )) {
        .success => |token| {
            if (pollCancelled(deps)) {
                var owned = token;
                if (deps.granted_after_cancel) |slot| {
                    if (slot.* == null) {
                        slot.* = owned;
                        debug_trace.logf("auth", "sign-in poll kept granted token after cancel to revoke it", .{});
                        return error.Cancelled;
                    }
                }
                owned.deinit(alloc);
                debug_trace.logf("auth", "sign-in poll discarded granted token after cancel", .{});
                return error.Cancelled;
            }
            return .{ .succeeded = token };
        },
        .pending => {},
        .slow_down => {
            state.interval_ms = std.math.add(u64, state.interval_ms, 5 * std.time.ms_per_s) catch
                return oauth.OAuthError.InvalidOAuthResponse;
            if (state.interval_ms > max_poll_interval_ms) return oauth.OAuthError.InvalidOAuthResponse;
        },
    }
    try state.scheduleNext(deps.now_ms(deps.ctx));
    return .waiting;
}

fn poll_interval_ms(interval_seconds: i64) oauth.OAuthError!u64 {
    const seconds = @max(interval_seconds, 1);
    const signed_interval_ms = std.math.mul(i64, seconds, std.time.ms_per_s) catch
        return oauth.OAuthError.InvalidOAuthResponse;
    const interval_ms = std.math.cast(u64, signed_interval_ms) orelse
        return oauth.OAuthError.InvalidOAuthResponse;
    if (interval_ms > max_poll_interval_ms) return oauth.OAuthError.InvalidOAuthResponse;
    return interval_ms;
}

fn waitBetweenPolls(
    alloc: Allocator,
    prompt: *BrowserOpenPrompt,
    deps: LoginPollDeps,
    interval_ms: u64,
) error{ Cancelled, TerminalHungUp }!void {
    var remaining_ms = interval_ms;
    while (remaining_ms > 0) {
        if (pollCancelled(deps)) return error.Cancelled;
        try deps.terminal_hung_up(deps.ctx);
        const slice_ms = @min(remaining_ms, poll_wait_slice_ms);
        if (prompt.enabled and !prompt.opened) {
            if (try deps.wait_for_enter(deps.ctx, slice_ms)) {
                prompt.opened = true;
                _ = deps.url_opener.open(alloc, prompt.url) catch false;
            }
        } else {
            deps.sleep_ms(deps.ctx, slice_ms);
        }
        remaining_ms -= slice_ms;
    }
    if (pollCancelled(deps)) return error.Cancelled;
}

/// Ends a login wait when the terminal hung up, so fx exits 129 quietly
/// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`). A login passes `null`
/// for stdin while its own stdin reader still reads it, since that reader sees
/// the hang-up itself, and passes stdin once that reader has closed.
pub fn failIfTerminalHungUp(stdin: ?std.posix.fd_t, stdout: std.posix.fd_t) error{TerminalHungUp}!void {
    if (stdin) |fd| {
        if (terminal_hangup.terminalHungUp(fd)) return error.TerminalHungUp;
    }
    if (terminal_hangup.terminalHungUp(stdout)) return error.TerminalHungUp;
}

fn realTerminalHungUp(_: ?*anyopaque) error{TerminalHungUp}!void {
    return failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
}

fn unavailableTerminalHungUp(_: ?*anyopaque) error{TerminalHungUp}!void {}

fn pollCancelled(deps: LoginPollDeps) bool {
    if (deps.is_cancelled(deps.ctx)) return true;
    const flag = deps.cancel_flag orelse return false;
    return flag.load(.seq_cst);
}

const BrowserOpenPrompt = struct {
    url: []const u8,
    enabled: bool = false,
    opened: bool = false,

    fn init(url: []const u8) !BrowserOpenPrompt {
        return initFromStdin(url, std.Io.File.stdin());
    }

    /// A stdin that hung up ends the sign-in quietly before a browser can open
    /// (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
    fn initFromStdin(url: []const u8, stdin: std.Io.File) !BrowserOpenPrompt {
        if (terminal_hangup.terminalHungUp(stdin.handle)) return error.TerminalHungUp;
        const stdin_is_tty = try stdin.isTty(io_mod.getIo());
        return .{
            .url = url,
            .enabled = browserOpenEnabled(io_mod.getenv("FX_NO_OPEN_BROWSER") != null, stdin_is_tty, host.current()),
        };
    }

    fn writeWaitingMessage(self: BrowserOpenPrompt) !void {
        if (self.enabled) {
            try writeStdout("Waiting for authentication. press enter to open this in your browser, or use the URL manually.\n");
        } else {
            try writeStdout("Waiting for authentication...\n");
        }
    }
};

fn browserOpenEnabled(no_open_browser: bool, stdin_is_tty: bool, host_capabilities: host.Capabilities) bool {
    return !no_open_browser and stdin_is_tty and host_capabilities.native_url_open;
}

fn realNowMs(_: ?*anyopaque) i64 {
    return io_mod.milliTimestamp();
}

fn realPollDeviceToken(
    _: ?*anyopaque,
    alloc: Allocator,
    transport: oauth_transport.Provider,
    metadata: oauth.Metadata,
    client_id: []const u8,
    device_code: []const u8,
    cancel_flag: *std.atomic.Value(bool),
    deadline: std.Io.Clock.Timestamp,
) !oauth.PollResult {
    return oauth.pollDeviceTokenBounded(
        alloc,
        transport,
        metadata,
        client_id,
        device_code,
        cancel_flag,
        deadline,
    );
}

fn neverCancelled(_: ?*anyopaque) bool {
    return false;
}

fn realSleepMs(_: ?*anyopaque, ms: u64) void {
    io_mod.sleep(ms *| std.time.ns_per_ms);
}

/// Reads no input, so it sleeps out the wait and reports no Enter. Returning at
/// once would spin `waitBetweenPolls` when a caller enables the prompt without
/// a reader (RULES R3.9).
fn unavailableWaitForEnter(_: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
    realSleepMs(null, timeout_ms);
    return false;
}

fn realWaitForEnter(_: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
    return waitForEnterFrom(
        std.posix.STDIN_FILENO,
        timeout_ms,
        std.posix.poll,
        std.posix.read,
        terminal_hangup.terminalGone,
        terminal_hangup.terminalInputGone,
        io_mod.sleep,
    );
}

/// Waits up to `timeout_ms` for Enter on `fd`. The poll, read, hang-up checks,
/// and sleep are parameters, so a test can script them and count the calls.
fn waitForEnterFrom(
    fd: std.posix.fd_t,
    timeout_ms: u64,
    comptime pollFn: anytype,
    comptime readFn: anytype,
    comptime goneFn: anytype,
    comptime inputGoneFn: anytype,
    comptime sleepFn: anytype,
) error{TerminalHungUp}!bool {
    var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const timeout: i32 = @intCast(@min(timeout_ms, @as(u64, @intCast(std.math.maxInt(i32)))));
    const slice_ns = timeout_ms *| std.time.ns_per_ms;
    const ready = pollFn(&fds, timeout) catch {
        sleepFn(slice_ns);
        return false;
    };
    if (ready == 0) return false;
    if ((fds[0].revents & std.posix.POLL.IN) == 0) {
        // A hang-up with no input: a live terminal waits out its slice, so the wait cannot spin.
        if (inputGoneFn(fd)) return error.TerminalHungUp;
        sleepFn(slice_ns);
        return false;
    }
    var chunk: [512]u8 = undefined;
    while (true) {
        const n = readFn(fd, &chunk) catch |err| {
            if (goneFn(fd, err)) return error.TerminalHungUp;
            sleepFn(slice_ns);
            return false;
        };
        if (n == 0) {
            if (inputGoneFn(fd)) return error.TerminalHungUp;
            return true;
        }
        if (std.mem.findScalar(u8, chunk[0..n], '\n') != null) return true;
    }
}

/// The team list a sign-in needs. When it cannot load, the sign-in fails and
/// saves nothing, so no login is saved without its team. Out of memory and a
/// cancel keep their own errors.
fn fetchTeamsForSignIn(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    issuer_url: []const u8,
) !std.ArrayList(Team) {
    return fetchTeams(alloc, transport, access_token, issuer_url) catch |err| {
        // The wasm host's error set has no `Cancelled`, so compare as `anyerror`.
        const any_err: anyerror = err;
        if (any_err == error.OutOfMemory or any_err == error.Cancelled) return err;
        debug_trace.logf("auth", "sign-in team list not loaded err={s}", .{@errorName(err)});
        return error.TeamRequestFailed;
    };
}

/// Lists the account's teams through `transport`, which bounds each request
/// with a deadline and the caller's cancel flag. `/v2/teams` returns a page
/// at a time; fx follows `pagination.next` up to `max_team_pages` pages, so
/// a saved team on a later page is still listed.
fn fetchTeams(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    issuer_url: []const u8,
) !std.ArrayList(Team) {
    const e2e_endpoint = if (oauth_session.isLoopbackE2EIssuer(issuer_url))
        try alloc.print("{s}/v2/teams", .{issuer_url})
    else
        null;
    defer if (e2e_endpoint) |endpoint| alloc.free(endpoint);
    const endpoint = e2e_endpoint orelse teams_endpoint;

    var teams: std.ArrayList(Team) = .empty;
    errdefer freeTeams(alloc, &teams);
    var until: ?i64 = null;
    var pages: usize = 0;
    for (0..max_team_pages) |page| {
        const url = if (until) |cursor| try alloc.print("{s}?until={d}", .{ endpoint, cursor }) else try alloc.dupe(u8, endpoint);
        defer alloc.free(url);
        const body = try fetchTeamsPage(alloc, transport, access_token, url);
        defer alloc.free(body);
        const next = try parseTeamsPage(alloc, body, &teams);
        pages = page + 1;
        // A cursor that does not move back in time would repeat a page.
        until = if (next) |cursor| (if (until == null or cursor < until.?) cursor else null) else null;
        if (until == null) break;
        if (page + 1 == max_team_pages) {
            debug_trace.logf("auth", "team list cut at {d} pages teams={d}", .{ max_team_pages, teams.items.len });
        }
    }
    var limited: usize = 0;
    for (teams.items) |team| {
        if (team.listed.limited) limited += 1;
    }
    sign_in_trace.record(.team_list, false, "outcome=loaded teams={d} pages={d} limited={d}", .{ teams.items.len, pages, limited });
    return teams;
}

/// One page of `/v2/teams`. The caller owns the returned body.
fn fetchTeamsPage(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    access_token: []const u8,
    url: []const u8,
) ![]u8 {
    if (comptime host_target.is_wasm) {
        var response = try js_host_auth.executeBearerGet(alloc, url, access_token);
        defer response.deinit(alloc);
        if (response.disposition != .accepted) return error.TeamRequestFailed;
        return alloc.dupe(u8, response.body);
    }
    const auth_header = try alloc.print("Bearer {s}", .{access_token});
    defer secret.zeroAndFree(alloc, auth_header);

    const request: oauth_transport.Request = .{
        .method = .get,
        .url = url,
        .authorization = auth_header,
        .max_response_bytes = teams_page_first_max_bytes,
    };
    var response = transport.execute(alloc, request) catch |err| retry: {
        if (err != error.OAuthResponseTooLarge) return err;
        debug_trace.logf("auth", "team page asked again reason=reply_over_cap cap_bytes={d}", .{teams_page_first_max_bytes});
        var larger = request;
        larger.max_response_bytes = teams_response_max_bytes;
        break :retry try transport.execute(alloc, larger);
    };
    defer response.deinit(alloc);
    if (response.disposition != .accepted) return error.TeamRequestFailed;
    return alloc.dupe(u8, response.body);
}

/// Adds the teams of one `/v2/teams` page to `teams` and returns the
/// page's `pagination.next` cursor, or null on the last page.
fn parseTeamsPage(alloc: Allocator, bytes: []const u8, teams: *std.ArrayList(Team)) !?i64 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();

    if (parsed.value != .object) return error.InvalidTeamsResponse;
    const teams_value = parsed.value.object.get("teams") orelse return error.InvalidTeamsResponse;
    if (teams_value != .array) return error.InvalidTeamsResponse;

    for (teams_value.array.items) |entry| {
        if (entry != .object) continue;
        const id = entry.object.get("id") orelse continue;
        const slug = entry.object.get("slug") orelse continue;
        if (id != .string or slug != .string) continue;
        // fx sends the id or the slug as the team and saves the slug, so a
        // team whose id or slug it could not send is left out.
        if (!types.validGatewayTeam(id.string) or !types.validGatewayTeam(slug.string)) {
            debug_trace.logf("auth", "team list entry skipped reason=invalid_team_id_or_slug", .{});
            continue;
        }
        // The picker and the team notices show the name, so a name that
        // would not draw as it is shows as the slug.
        const name_value = entry.object.get("name");
        const name = if (name_value != null and name_value.? == .string and name_value.?.string.len > 0 and
            text_utils.isTerminalSafe(name_value.?.string))
            name_value.?.string
        else
            slug.string;
        var team = try dupeTeam(alloc, id.string, slug.string, name, listedOf(entry.object));
        teams.append(alloc, team) catch |err| {
            team.deinit(alloc);
            return err;
        };
    }
    return nextPageCursor(parsed.value.object);
}

/// What the team list says about the login's access: `limited` with its
/// `limitedBy` reasons, and whether the team enforces SAML.
fn listedOf(entry: std.json.ObjectMap) team_readiness.Listed {
    var listed: team_readiness.Listed = .{};
    if (entry.get("limited")) |limited| listed.limited = limited == .bool and limited.bool;
    if (entry.get("limitedBy")) |reasons| if (reasons == .array) for (reasons.array.items) |reason| {
        if (reason != .string) continue;
        if (std.mem.eql(u8, reason.string, "scope")) listed.limited_by.scope = true;
        if (std.mem.eql(u8, reason.string, "mfa")) listed.limited_by.mfa = true;
        if (std.mem.eql(u8, reason.string, "invalidated")) listed.limited_by.invalidated = true;
    };
    if (entry.get("saml")) |saml| if (saml == .object) if (saml.object.get("enforced")) |enforced| {
        listed.saml_enforced = enforced == .bool and enforced.bool;
    };
    return listed;
}

fn nextPageCursor(page: std.json.ObjectMap) ?i64 {
    const pagination = page.get("pagination") orelse return null;
    if (pagination != .object) return null;
    const next = pagination.object.get("next") orelse return null;
    return switch (next) {
        .integer => |value| if (value > 0) value else null,
        // A cursor below 1 would truncate to `until=0`.
        .float => |value| if (value >= 1 and value < 9.0e15) @intFromFloat(value) else null,
        else => null,
    };
}

fn selectTeam(alloc: Allocator, teams: []const Team, current: ?[]const u8) !?usize {
    if (teams.len == 0) return null;
    if (teams.len == 1) return 0;
    if (comptime !host_target.is_wasm) {
        // A hung-up terminal ends the choice before the picker writes its list (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
        try failIfTerminalHungUp(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);
    }

    const current_index = currentTeamIndex(teams, current);
    const default_index = team_readiness.defaultIndex(teams, current_index);
    const index = if (canUseInteractiveTeamPicker())
        selectTeamInteractive(alloc, teams, default_index, current_index) catch |err| switch (err) {
            error.NotATerminal => try selectTeamByLine(alloc, teams, default_index),
            else => return err,
        }
    else
        try selectTeamByLine(alloc, teams, default_index);
    return index;
}

fn currentTeamIndex(teams: []const Team, current: ?[]const u8) ?usize {
    const needle = current orelse return null;
    for (teams, 0..) |team, i| {
        if (std.mem.eql(u8, team.id, needle) or std.mem.eql(u8, team.slug, needle)) return i;
    }
    return null;
}

fn selectTeamByLine(alloc: Allocator, teams: []const Team, default_index: usize) !usize {
    return pickTeamFromLines(alloc, teams, default_index, std.Io.File.stdin(), .{ .ctx = null, .write = writeStdoutSink });
}

const TeamSink = struct {
    ctx: ?*anyopaque,
    write: *const fn (?*anyopaque, []const u8) anyerror!void,
};

fn writeStdoutSink(_: ?*anyopaque, text: []const u8) anyerror!void {
    try writeStdout(text);
}

fn pickTeamFromLines(alloc: Allocator, teams: []const Team, default_index: usize, file: std.Io.File, sink: TeamSink) !usize {
    try sink.write(sink.ctx, "\nSelect a Vercel team for AI Gateway:\n");
    try sink.write(sink.ctx, "Model requests will use the selected team; Gateway access may still require billing or API setup.\n\n");
    for (teams, 0..) |team, i| {
        const marker = if (i == default_index) " (default)" else "";
        const mark = team_readiness.rowMark(team.state);
        const name = text_utils.terminalSafe(team.name);
        const slug = text_utils.terminalSafe(team.slug);
        const text = if (mark.len > 0)
            try alloc.print("  {d}. {f} ({f}) ({s}){s}\n", .{ i + 1, name, slug, mark, marker })
        else
            try alloc.print("  {d}. {f} ({f}){s}\n", .{ i + 1, name, slug, marker });
        defer alloc.free(text);
        try sink.write(sink.ctx, text);
    }

    var read_buf: [1024]u8 = undefined;
    var reader = file.readerStreaming(io_mod.getIo(), &read_buf);
    while (true) {
        // Checked before each prompt, so a terminal that hung up after an invalid answer gets no new prompt (`tests/tla/cli_hangup/CliHangup.tla` `GoneIsQuiet`).
        if (terminal_hangup.terminalHungUp(file.handle)) return error.TerminalHungUp;
        const prompt = try alloc.print("Team [{d}]: ", .{default_index + 1});
        defer alloc.free(prompt);
        try sink.write(sink.ctx, prompt);
        const input = try readTeamLine(alloc, file, &reader);
        defer alloc.free(input);
        const trimmed = std.mem.trim(u8, input, " \t\r\n");
        if (trimmed.len == 0) return default_index;
        const parsed_index = std.fmt.parseUnsigned(usize, trimmed, 10) catch {
            try sink.write(sink.ctx, "Enter a team number from the list.\n");
            continue;
        };
        if (parsed_index >= 1 and parsed_index <= teams.len) return parsed_index - 1;
        try sink.write(sink.ctx, "Enter a team number from the list.\n");
    }
}

/// One team's row in the interactive team picker: its name and slug, which
/// come from Vercel, then why it cannot be used, or "(current)" for the
/// team the login already uses. The caller owns the returned text.
fn teamPickerRow(alloc: Allocator, team: Team, current: bool) Allocator.Error![]u8 {
    const mark = team_readiness.rowMark(team.state);
    const name = text_utils.terminalSafe(team.name);
    const slug = text_utils.terminalSafe(team.slug);
    if (mark.len > 0) return alloc.print("{f} ({f}) ({s})", .{ name, slug, mark });
    return alloc.print("{f} ({f}){s}", .{ name, slug, if (current) " (current)" else "" });
}

/// `current_index` is the team the login already uses, labeled "(current)";
/// null when it has none in `teams`.
fn selectTeamInteractive(alloc: Allocator, teams: []const Team, default_index: usize, current_index: ?usize) !usize {
    const rows = try alloc.alloc([]const u8, teams.len);
    var filled: usize = 0;
    defer {
        for (rows[0..filled]) |row| alloc.free(row);
        alloc.free(rows);
    }
    for (teams, 0..) |team, i| {
        rows[i] = try teamPickerRow(alloc, team, current_index == i);
        filled += 1;
    }
    const heading = "\nSelect a Vercel team for AI Gateway:\n" ++
        "Model requests will use the selected team; Gateway access may still require billing or API setup.\n\n";
    return try pickRow(alloc, heading, rows, default_index) orelse LoginError.InvalidTeamSelection;
}

fn canUseInteractiveTeamPicker() bool {
    const stdin_tty = std.Io.File.stdin().isTty(io_mod.getIo()) catch false;
    return stdin_tty and std.c.isatty(std.posix.STDOUT_FILENO) != 0;
}

/// Writes `heading`, then `rows` as a numbered list, and returns the row the
/// person picks with the arrow keys and Enter, or by its number. Returns null
/// on Ctrl+C, Ctrl+D, or Esc, and `error.NotATerminal` when stdin or stdout is
/// not a terminal. The team and provider pickers of `fx login` share it.
pub fn pickRow(alloc: Allocator, heading: []const u8, rows: []const []const u8, default_index: usize) !?usize {
    if (rows.len == 0) return null;
    var raw = try TeamPickerRawMode.enable();
    defer raw.disable();

    try writeStdout(heading);

    var selected = @min(default_index, rows.len - 1);
    // The terminal's width when the rows were last drawn, if they were.
    var drawn_cols: ?usize = null;
    try renderPickerRows(alloc, rows, selected, &drawn_cols);

    while (true) {
        switch (try readTeamPickerKey()) {
            .up => {
                selected = if (selected == 0) rows.len - 1 else selected - 1;
                try renderPickerRows(alloc, rows, selected, &drawn_cols);
            },
            .down => {
                selected = if (selected + 1 == rows.len) 0 else selected + 1;
                try renderPickerRows(alloc, rows, selected, &drawn_cols);
            },
            .enter => return selected,
            .cancel => return null,
            .number => |number| {
                if (number >= 1 and number <= rows.len) return number - 1;
            },
            .ignored => {},
        }
    }
}

fn renderPickerRows(
    alloc: Allocator,
    rows: []const []const u8,
    selected: usize,
    drawn_cols: *?usize,
) !void {
    const cols = terminal_env.stdoutColumns() orelse 80;
    const frame = try pickerFrame(alloc, rows, selected, drawn_cols.*, cols);
    defer alloc.free(frame);
    try writeStdout(frame);
    drawn_cols.* = cols;
}

/// The picker's numbered rows, with `selected` marked, each on one line of
/// `cols` columns (`pickerLine`). After the first frame, whose width
/// `drawn_cols` names, it starts by moving the cursor up over the rows drawn
/// and clearing them. The terminal counts that move in lines: rows drawn
/// wider than `cols` now take more lines each, because a terminal made
/// narrower wraps its lines again, as tmux, iTerm2, Ghostty, and
/// Terminal.app do. The caller owns the returned text.
fn pickerFrame(alloc: Allocator, rows: []const []const u8, selected: usize, drawn_cols: ?usize, cols: usize) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (drawn_cols) |old_cols| {
        var lines: usize = 0;
        for (rows, 0..) |row, i| {
            var head_buf: [32]u8 = undefined;
            lines += pickerLine(&head_buf, row, i, false, old_cols).wrappedLines(cols);
        }
        out.writer.print("\x1b[{d}A\r\x1b[J", .{lines}) catch return error.OutOfMemory;
    }
    for (rows, 0..) |row, i| {
        var head_buf: [32]u8 = undefined;
        const line = pickerLine(&head_buf, row, i, i == selected, cols);
        out.writer.print("\x1b[2K{s}{s}{s}\n", .{ line.head, line.row, if (line.cut) "…" else "" }) catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}

/// One picker row as drawn on a line: its number, with "›" on the row
/// picked, then the row's text.
const PickerLine = struct {
    head: []const u8,
    row: []const u8,
    /// Whether the line is cut, and "…" follows it.
    cut: bool,

    /// The lines the row takes on a terminal `cols` columns wide that wraps
    /// it. A character that does not fit in what is left of a line starts
    /// the next one, so a wide one, such as 漢 or an emoji, can leave the
    /// last column of a line empty. A mark that takes no column, such as a
    /// combining accent, stays with the character before it.
    fn wrappedLines(self: PickerLine, cols: usize) usize {
        if (cols == 0) return 1;
        var lines: usize = 1;
        var col: usize = 0;
        for ([_][]const u8{ self.head, self.row, if (self.cut) "…" else "" }) |part| {
            var index: usize = 0;
            while (index < part.len) {
                const unit = display_width.displayUnitAt(part, index);
                index += @max(unit.byte_len, 1);
                if (unit.cell_width == 0) continue;
                if (col > 0 and col + unit.cell_width > cols) {
                    lines += 1;
                    col = 0;
                }
                col += unit.cell_width;
            }
        }
        return lines;
    }
};

/// Row `index` of the picker on a line of `cols` columns, with its number
/// written to `head_buf`. A line too wide is cut, the number too on a
/// terminal only a few columns wide, and "…" ends it. The last column stays
/// empty: a line that fills it leaves the cursor waiting to wrap on some
/// terminals.
fn pickerLine(head_buf: *[32]u8, row: []const u8, index: usize, selected: bool, cols: usize) PickerLine {
    var head: std.Io.Writer = .fixed(head_buf);
    head.print("{s}{d}. ", .{ if (selected) "  › " else "    ", index + 1 }) catch unreachable;
    const full = head.buffered();
    const line_width = cols -| 1;
    if (display_width.visibleWidth(full) + display_width.visibleWidth(row) <= line_width) return .{ .head = full, .row = row, .cut = false };
    if (line_width == 0) return .{ .head = "", .row = "", .cut = false };
    // "…" takes the line's last column.
    const room = line_width - 1;
    const shown_head = display_width.prefixByWidth(full, room);
    return .{
        .head = shown_head,
        .row = display_width.prefixByWidth(row, room - display_width.visibleWidth(shown_head)),
        .cut = true,
    };
}

const TeamPickerKey = union(enum) {
    up,
    down,
    enter,
    cancel,
    number: usize,
    ignored,
};

fn readTeamPickerKey() !TeamPickerKey {
    return readTeamPickerKeyFromFd(std.posix.STDIN_FILENO);
}

fn readTeamPickerKeyFromFd(fd: std.posix.fd_t) !TeamPickerKey {
    var buf: [8]u8 = undefined;
    const first_read = std.posix.read(fd, buf[0..1]) catch |err| {
        if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
        return err;
    };
    if (first_read == 0) {
        if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
        return .ignored;
    }

    var len = first_read;
    if (buf[0] == 0x1b) {
        while (len < buf.len) {
            if (escapeSequenceComplete(buf[0..len])) break;
            var fds = [_]std.posix.pollfd{.{
                .fd = fd,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const ready = std.posix.poll(&fds, 25) catch |err| {
                if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
                return err;
            };
            if (ready == 0) break;
            if ((fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0 and
                terminal_hangup.terminalInputGone(fd))
            {
                return error.TerminalHungUp;
            }
            if ((fds[0].revents & std.posix.POLL.IN) == 0) break;
            const n = std.posix.read(fd, buf[len .. len + 1]) catch |err| {
                if (terminal_hangup.terminalGone(fd, err)) return error.TerminalHungUp;
                return err;
            };
            if (n == 0) {
                if (terminal_hangup.terminalInputGone(fd)) return error.TerminalHungUp;
                break;
            }
            len += n;
        }
    }

    return parseTeamPickerKey(buf[0..len]);
}

fn escapeSequenceComplete(bytes: []const u8) bool {
    if (bytes.len < 3 or bytes[0] != 0x1b) return false;
    if (bytes[1] != '[' and bytes[1] != 'O') return true;
    const final = bytes[bytes.len - 1];
    return (final >= 'A' and final <= 'Z') or final == '~';
}

fn parseTeamPickerKey(bytes: []const u8) TeamPickerKey {
    if (bytes.len == 0) return .ignored;
    return switch (bytes[0]) {
        '\r', '\n' => .enter,
        3, 4 => .cancel,
        '1'...'9' => .{ .number = @intCast(bytes[0] - '0') },
        0x1b => parseEscapeTeamPickerKey(bytes),
        else => .ignored,
    };
}

fn parseEscapeTeamPickerKey(bytes: []const u8) TeamPickerKey {
    if (bytes.len >= 3 and (bytes[1] == '[' or bytes[1] == 'O')) {
        return switch (bytes[2]) {
            'A' => .up,
            'B' => .down,
            else => .ignored,
        };
    }
    return .cancel;
}

const TeamPickerRawMode = struct {
    original: std.posix.termios = undefined,
    active: bool = false,

    fn enable() !TeamPickerRawMode {
        try terminal_hangup.requireTerminals(std.posix.STDIN_FILENO, std.posix.STDOUT_FILENO);

        var self = TeamPickerRawMode{};
        self.original = io_mod.tcgetattr(std.posix.STDIN_FILENO) catch |err| {
            if (terminal_hangup.terminalInputGone(std.posix.STDIN_FILENO)) return error.TerminalHungUp;
            return err;
        };
        var raw = self.original;

        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.iflag.IXOFF = false;

        raw.cflag.CSIZE = .CS8;

        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;

        const vmin_idx = vminIndex();
        const vtime_idx = vtimeIndex();
        if (vmin_idx < raw.cc.len and vtime_idx < raw.cc.len) {
            raw.cc[vmin_idx] = 1;
            raw.cc[vtime_idx] = 0;
        }

        try terminal_hangup.tcsetattrOrHangUp(std.posix.STDIN_FILENO, .FLUSH, raw);
        self.active = true;
        return self;
    }

    fn disable(self: *TeamPickerRawMode) void {
        if (!self.active) return;
        io_mod.tcsetattr(std.posix.STDIN_FILENO, .FLUSH, self.original) catch {};
        self.active = false;
    }
};

fn vminIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 6,
        .macos, .ios, .tvos, .watchos, .visionos => 16,
        .freebsd, .netbsd, .dragonfly, .openbsd => 16,
        else => 16,
    };
}

fn vtimeIndex() usize {
    return switch (builtin.target.os.tag) {
        .linux => 5,
        .macos, .ios, .tvos, .watchos, .visionos => 17,
        .freebsd, .netbsd, .dragonfly, .openbsd => 17,
        else => 17,
    };
}

fn dupeTeam(alloc: Allocator, source_id: []const u8, source_slug: []const u8, source_name: []const u8, listed: team_readiness.Listed) !Team {
    const id = try alloc.dupe(u8, source_id);
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, source_slug);
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, source_name);
    errdefer alloc.free(name);
    return .{
        .id = id,
        .slug = slug,
        .name = name,
        .listed = listed,
        .state = team_readiness.fromList(listed),
    };
}

fn freeTeams(alloc: Allocator, teams: *std.ArrayList(Team)) void {
    for (teams.items) |*team| team.deinit(alloc);
    teams.deinit(alloc);
}

fn readTeamLine(alloc: Allocator, file: std.Io.File, reader: *std.Io.File.Reader) ![]u8 {
    const line = reader.interface.takeDelimiter('\n') catch |err| {
        if (terminal_hangup.lineReadGone(file.handle, err, reader.err) or
            terminal_hangup.terminalInputGone(file.handle))
        {
            return error.TerminalHungUp;
        }
        return try alloc.dupe(u8, "");
    };
    if (line == null and terminal_hangup.terminalInputGone(file.handle)) return error.TerminalHungUp;
    return try alloc.dupe(u8, line orelse "");
}

fn writeStdout(text: []const u8) !void {
    std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text) catch |err| {
        if (err == error.BrokenPipe) return error.OutputReaderGone;
        if (terminal_hangup.terminalGone(std.posix.STDOUT_FILENO, err)) return error.TerminalHungUp;
        return err;
    };
}

const ScriptedPollResult = enum {
    pending,
    slow_down,
    success,
};

const LoginPollTestState = struct {
    alloc: Allocator,
    results: []const ScriptedPollResult,
    poll_index: usize = 0,
    sleep_calls: std.ArrayList(u64) = .empty,
    wait_calls: std.ArrayList(u64) = .empty,
    enter_on_wait: ?usize = null,
    open_count: usize = 0,
    opened_url: ?[]const u8 = null,
    open_available: bool = true,
    open_error: bool = false,
    now_ms: i64 = 0,
    /// A sleep or wait that could not be recorded; the next poll reports it.
    record_error: ?Allocator.Error = null,
    /// The terminal check (1-based call count) that reports a hang-up, if any.
    hang_up_at: ?usize = null,
    check_calls: usize = 0,

    fn init(alloc: Allocator, results: []const ScriptedPollResult) LoginPollTestState {
        return .{ .alloc = alloc, .results = results };
    }

    fn deinit(self: *LoginPollTestState) void {
        self.sleep_calls.deinit(self.alloc);
        self.wait_calls.deinit(self.alloc);
    }

    fn deps(self: *LoginPollTestState) LoginPollDeps {
        return .{
            .ctx = self,
            .now_ms = testNowMs,
            .poll_device_token = testPollDeviceToken,
            .sleep_ms = testSleepMs,
            .terminal_hung_up = testTerminalHungUp,
            .wait_for_enter = testWaitForEnter,
            .url_opener = .{
                .context = self,
                .open_fn = testOpenBrowser,
            },
        };
    }

    fn testNowMs(raw: ?*anyopaque) i64 {
        const self = testState(raw);
        return self.now_ms;
    }

    fn testPollDeviceToken(
        raw: ?*anyopaque,
        alloc: Allocator,
        _: oauth_transport.Provider,
        _: oauth.Metadata,
        _: []const u8,
        _: []const u8,
        _: *std.atomic.Value(bool),
        _: std.Io.Clock.Timestamp,
    ) !oauth.PollResult {
        const self = testState(raw);
        if (self.record_error) |err| return err;
        if (self.poll_index >= self.results.len) return error.TestUnexpectedDevicePoll;
        const result = self.results[self.poll_index];
        self.poll_index += 1;
        return switch (result) {
            .pending => .pending,
            .slow_down => .slow_down,
            .success => .{ .success = try testTokenSet(alloc) },
        };
    }

    fn testSleepMs(raw: ?*anyopaque, ms: u64) void {
        const self = testState(raw);
        self.sleep_calls.append(self.alloc, ms) catch |err| {
            self.record_error = err;
        };
        self.now_ms += @intCast(ms);
    }

    fn testWaitForEnter(raw: ?*anyopaque, timeout_ms: u64) error{TerminalHungUp}!bool {
        const self = testState(raw);
        self.wait_calls.append(self.alloc, timeout_ms) catch |err| {
            self.record_error = err;
        };
        self.now_ms += @intCast(timeout_ms);
        return if (self.enter_on_wait) |index| self.wait_calls.items.len == index else false;
    }

    fn testTerminalHungUp(raw: ?*anyopaque) error{TerminalHungUp}!void {
        const self = testState(raw);
        self.check_calls += 1;
        if (self.hang_up_at == self.check_calls) return error.TerminalHungUp;
    }

    fn testOpenBrowser(
        raw: ?*anyopaque,
        _: Allocator,
        url: []const u8,
    ) host.UrlOpenError!bool {
        const self = testState(raw);
        self.open_count += 1;
        self.opened_url = url;
        if (self.open_error) return error.OutOfMemory;
        return self.open_available;
    }

    fn testState(raw: ?*anyopaque) *LoginPollTestState {
        return @ptrCast(@alignCast(raw.?));
    }
};

fn testTokenSet(alloc: Allocator) !oauth.TokenSet {
    return .{
        .access_token = try alloc.dupe(u8, "access"),
        .refresh_token = try alloc.dupe(u8, "refresh"),
        .expires_in = 3600,
        .scope = try alloc.dupe(u8, oauth.default_scope),
        .token_type = try alloc.dupe(u8, "Bearer"),
    };
}

/// Answers the team list as a server error, or as a 200 with `accepted_body`,
/// or fails the request with `err`.
const FailingTeamsTransport = struct {
    err: ?anyerror = null,
    accepted_body: ?[]const u8 = null,

    fn provider(self: *FailingTeamsTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, _: oauth_transport.Request) !oauth_transport.Response {
        const self: *FailingTeamsTransport = @ptrCast(@alignCast(raw.?));
        if (self.err) |err| return err;
        if (self.accepted_body) |body| return .{ .disposition = .accepted, .body = try alloc.dupe(u8, body) };
        return .{ .disposition = .rejected, .body = try alloc.dupe(u8, "") };
    }
};

/// Serves one team page of `page_bytes` bytes, and refuses it, as the
/// OAuth transport does, when the request's cap is smaller.
const LargeTeamPageTransport = struct {
    page_bytes: usize,
    caps: std.ArrayList(usize) = .empty,

    fn provider(self: *LargeTeamPageTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *LargeTeamPageTransport = @ptrCast(@alignCast(raw.?));
        const cap = request.max_response_bytes.?;
        try self.caps.append(std.testing.allocator, cap);
        if (self.page_bytes > cap) return error.OAuthResponseTooLarge;
        const head = "{\"teams\":[{\"id\":\"team_big\",\"slug\":\"big\",\"name\":\"Big\",\"padding\":\"";
        const tail = "\"}]}";
        const body = try alloc.alloc(u8, self.page_bytes);
        @memcpy(body[0..head.len], head);
        @memset(body[head.len .. body.len - tail.len], 'x');
        @memcpy(body[body.len - tail.len ..], tail);
        return .{ .disposition = .accepted, .body = body };
    }
};

/// Serves a team sign-in's requests: the team list, the issuer metadata,
/// and token revocation, which it counts.
const TeamSignInTransport = struct {
    teams_body: []const u8,
    revocations: usize = 0,
    /// When set, a revocation sets this flag and fails, as Esc during it does.
    cancel_on_revoke: ?*std.atomic.Value(bool) = null,
    /// When set, a revocation fails with it, as a lost connection does.
    revoke_error: ?anyerror = null,

    fn provider(self: *TeamSignInTransport) oauth_transport.Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: oauth_transport.Request) !oauth_transport.Response {
        const self: *TeamSignInTransport = @ptrCast(@alignCast(raw.?));
        const body: []const u8 = if (std.mem.find(u8, request.url, "/v2/teams") != null)
            self.teams_body
        else if (std.mem.find(u8, request.url, "/.well-known/") != null)
            "{\"issuer\":\"https://vercel.test\",\"device_authorization_endpoint\":\"https://vercel.test/device\",\"token_endpoint\":\"https://vercel.test/token\",\"revocation_endpoint\":\"https://vercel.test/revoke\"}"
        else if (std.mem.endsWith(u8, request.url, "/revoke")) body: {
            self.revocations += 1;
            if (self.cancel_on_revoke) |flag| {
                flag.store(true, .seq_cst);
                return error.Cancelled;
            }
            if (self.revoke_error) |err| return err;
            break :body "{}";
        } else return error.UnexpectedTestRequest;
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, body) };
    }
};

/// Answers each team's model list request by team id.
const TeamAnswers = struct {
    answers: []const struct { team_id: []const u8, answer: team_readiness.Answer },
    /// Counts the model list requests the checks send, when set.
    calls: ?*std.atomic.Value(usize) = null,

    fn checker(self: *const TeamAnswers) TeamChecker {
        return .{ .context = @constCast(self), .check_fn = check };
    }

    fn check(raw: ?*anyopaque, _: Allocator, credential: credentials.Credential, _: *std.atomic.Value(bool)) Allocator.Error!team_readiness.Answer {
        const self: *const TeamAnswers = @ptrCast(@alignCast(raw.?));
        if (self.calls) |calls| _ = calls.fetchAdd(1, .seq_cst);
        for (self.answers) |entry| {
            if (std.mem.eql(u8, entry.team_id, credential.team_id.?)) return entry.answer;
        }
        return .{ .models = 1 };
    }
};

/// A team sink that hangs up the terminal when the picker refuses an answer,
/// which is after the read and before the next prompt.
const HangUpOnRefusedTeam = struct {
    out: *std.Io.Writer,
    master: ?std.Io.File,

    fn write(ctx: ?*anyopaque, text: []const u8) anyerror!void {
        const self: *HangUpOnRefusedTeam = @ptrCast(@alignCast(ctx.?));
        try self.out.writeAll(text);
        if (std.mem.find(u8, text, "Enter a team number") == null) return;
        if (self.master) |master| master.close(io_mod.getIo());
        self.master = null;
    }
};
