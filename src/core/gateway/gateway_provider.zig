const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const output_contracts = @import("../output/output_contracts.zig");
const model_catalog = @import("model_catalog.zig");
const model_catalog_metadata = @import("model_catalog_metadata.zig");
const token_pass_team = @import("token_pass_team.zig");

const Allocator = std.mem.Allocator;

pub const ResolveChatUrlFn = *const fn (?*anyopaque, []const u8) []const u8;

pub const ChatUrlProvider = struct {
    /// When set, context must remain valid until every in-flight `resolve` returns.
    context: ?*anyopaque = null,
    resolve_fn: ResolveChatUrlFn,

    pub fn resolve(self: ChatUrlProvider, fallback: []const u8) []const u8 {
        return self.resolve_fn(self.context, fallback);
    }
};

pub const CliModelCatalogInput = struct {
    access: credentials.CatalogAccess = .{ .public_only = .no_credential },
    endpoint: []const u8,
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const CliModelCatalogResult = union(enum) {
    loaded: struct {
        /// Owned model id strings; the caller frees them with `collections.freeStringList`.
        ids: std.ArrayList([]u8),
        /// Owned catalog entries behind `ids`, from a provider whose catalog carries model
        /// metadata; empty otherwise. The caller frees them with `model_catalog.freeModelCatalog`.
        entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
        provenance: model_catalog.Provenance,
        /// Owned text for one line on stderr, such as why part of the list is
        /// missing, or null. The caller frees it.
        notice: ?[]u8 = null,
    },
    failure: model_catalog.FailedOutcome,
};

pub const FetchCliModelCatalogFn = *const fn (
    ?*anyopaque,
    Allocator,
    CliModelCatalogInput,
) CliModelCatalogResult;

pub const CliModelCatalogProvider = struct {
    /// When set, context must remain valid until every in-flight `fetch` returns.
    context: ?*anyopaque = null,
    fetch_fn: FetchCliModelCatalogFn,

    pub fn fetch(
        self: CliModelCatalogProvider,
        alloc: Allocator,
        input: CliModelCatalogInput,
    ) CliModelCatalogResult {
        return self.fetch_fn(self.context, alloc, input);
    }
};

pub const CreditsLookupInput = struct {
    credential: ?[]const u8,
    credential_source: ?credentials.Source = null,
    tenant: ?[]const u8,
    /// Setting it ends an in-flight lookup early with an error snapshot.
    cancel_flag: ?*std.atomic.Value(bool) = null,
};

pub const FetchCreditsFn = *const fn (
    ?*anyopaque,
    Allocator,
    CreditsLookupInput,
) output_contracts.CreditsSnapshot;

pub const CreditsProvider = struct {
    /// When set, context must remain valid until every in-flight `fetch` returns.
    context: ?*anyopaque = null,
    fetch_fn: FetchCreditsFn,

    /// The returned snapshot owns its populated provider fields. The caller
    /// must call `CreditsSnapshot.deinit`.
    pub fn fetch(
        self: CreditsProvider,
        alloc: Allocator,
        input: CreditsLookupInput,
    ) output_contracts.CreditsSnapshot {
        return self.fetch_fn(self.context, alloc, input);
    }
};

fn fetchCreditsUnavailable(
    _: ?*anyopaque,
    alloc: Allocator,
    _: CreditsLookupInput,
) output_contracts.CreditsSnapshot {
    return .{
        .err_message = alloc.dupe(u8, "Credits are unavailable for the selected provider.") catch null,
    };
}

pub const unavailable_credits_provider = CreditsProvider{
    .fetch_fn = fetchCreditsUnavailable,
};

pub const Provider = struct {
    oauth_transport: oauth_transport.Provider,
    chat_url: ChatUrlProvider,
};

const CapabilityResolverState = enum {
    idle,
    ready,
    failed,
};

pub const CapabilityResolver = struct {
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty,
    state: CapabilityResolverState = .idle,
    last_attempt_ms: i64 = 0,
    requested_access: ?model_catalog.AccessMetadata = null,
    provider_id: ?model_provider.ProviderId = null,
    /// A load `resolveWithin` or `refreshWithin` started whose wait was
    /// cancelled, kept for the next call to wait on.
    pending_load: ?*CatalogLoad = null,
    /// Loads given up on before they connected. Each runs until its own
    /// deadline; a later load frees the ones that ended, and `deinit` waits
    /// for the rest.
    abandoned_loads: ?*CatalogLoad = null,
    /// Why the last refresh failed, until one loads.
    last_failure: ?model_catalog.FailureCategory = null,
    /// Each load this resolver starts on its own thread writes one byte here
    /// when it ends, so an owner that waits for other input too, such as the
    /// ACP reader, wakes for it. The owner keeps the file open until `deinit`
    /// has joined every load; `snapshot` leaves it out.
    load_ended_fd: ?std.posix.fd_t = null,

    pub fn deinit(self: *CapabilityResolver, alloc: Allocator) void {
        if (self.pending_load) |load| load.discard(alloc);
        self.pending_load = null;
        while (self.abandoned_loads) |load| {
            self.abandoned_loads = load.next;
            load.discard(alloc);
        }
        model_catalog.freeModelCatalog(alloc, &self.catalog);
    }

    /// A copy of this resolver that a reader owns: it shares no memory with
    /// this one, so an adoption or refresh here leaves the copy as it was.
    /// A load in flight is not copied. The copy loads for itself if it is
    /// asked before anything loaded. Free it with `deinit`.
    pub fn snapshot(self: *const CapabilityResolver, alloc: Allocator) Allocator.Error!CapabilityResolver {
        return .{
            .catalog = try model_catalog.cloneModelCatalog(alloc, self.catalog.items),
            .state = self.state,
            .last_attempt_ms = self.last_attempt_ms,
            .requested_access = self.requested_access,
            .provider_id = self.provider_id,
            .last_failure = self.last_failure,
        };
    }

    /// Why the catalog is down, or null while it has entries or has not been
    /// asked yet.
    pub fn downFailure(self: *const CapabilityResolver) ?model_catalog.FailureCategory {
        if (self.state != .failed) return null;
        return self.last_failure orelse .runtime;
    }

    /// The owner must exclude capability readers during refresh. Borrowed
    /// catalog entries stay valid until the next exclusive refresh or adoption.
    pub fn refreshIfDue(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) model_capabilities.ResolveError!void {
        const now = model_catalog.clockMs();
        const requested = model_catalog.AccessMetadata.init(input.access);
        if (!self.loadDue(provider, requested, now)) return;
        self.leaveLoadForOtherAccess(provider, input.access);

        try self.adopt(alloc, provider, requested, now, model_catalog.fetchWithPublicFallback(provider, alloc, input));
    }

    /// Whether the catalog needs a load for `requested` access at `now`: it
    /// never loaded, its access changed, or its refresh interval passed.
    fn loadDue(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        now: i64,
    ) bool {
        const expired = if (provider.refresh_interval_ms) |interval|
            now < self.last_attempt_ms or now - self.last_attempt_ms >= interval
        else
            false;
        return self.state == .idle or self.accessChanged(provider, requested) or expired;
    }

    fn accessChanged(
        self: *const CapabilityResolver,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
    ) bool {
        return !std.meta.eql(self.provider_id, provider.provider_id) or
            self.requested_access == null or !std.meta.eql(self.requested_access.?, requested);
    }

    /// Whether the catalog loaded, or its load failed, for `provider` and
    /// `access`, so a request for them has its answer without a first load.
    pub fn holdsCatalogFor(self: *const CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return self.state != .idle and !self.accessChanged(provider, .init(access));
    }

    /// Whether `refreshWithin` for `provider` and `access` loads the catalog
    /// now, rather than returning at once.
    pub fn refreshDue(self: *const CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return self.loadDue(provider, .init(access), model_catalog.clockMs());
    }

    /// Takes ownership of `result`, a fetch for `requested` access that
    /// started at `attempt_ms`.
    fn adopt(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        requested: model_catalog.AccessMetadata,
        attempt_ms: i64,
        result: model_catalog.FetchResult,
    ) model_capabilities.ResolveError!void {
        const access_changed = self.accessChanged(provider, requested);
        const loaded = switch (result) {
            .loaded => |loaded| loaded,
            .failed => |failed| {
                if (failed.failure.category == .cancellation) return error.Cancelled;
                self.last_attempt_ms = attempt_ms;
                self.requested_access = requested;
                self.provider_id = provider.provider_id;
                self.last_failure = failed.failure.category;
                if (access_changed) {
                    if (self.catalog.items.len > 0) debug_trace.logf("gateway", "dropping model catalog after access changed entries={d}", .{self.catalog.items.len});
                    model_catalog.freeModelCatalog(alloc, &self.catalog);
                    self.catalog = .empty;
                    publishTokenPassModels(provider, self.catalog.items);
                }
                if (self.catalog.items.len == 0) self.state = .failed;
                debug_trace.logf("gateway", "model catalog refresh failed category={t} retained={}", .{ failed.failure.category, self.state == .ready });
                return;
            },
        };
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = loaded.catalog;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.last_attempt_ms = attempt_ms;
        self.requested_access = requested;
        self.provider_id = provider.provider_id;
        self.last_failure = null;
    }

    /// `resolve` for a caller that must not wait out a first load that cannot
    /// reach the catalog. The load runs as `loadWithin` describes; when it is
    /// given up on, the catalog counts as failed and `fallback` answers, as
    /// after any failed load.
    pub fn resolveWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
        wait_ms: i64,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        // A load for other access, such as one before sign-in that failed for
        // want of a credential, is not the answer for this access.
        if (!self.holdsCatalogFor(provider, input.access)) try self.loadWithin(alloc, provider, input, wait_ms);
        return self.resolve(alloc, provider, input, model, fallback);
    }

    /// Starts the load that `resolveWithin` or `refreshWithin` would run, on
    /// its own thread, and returns at once. Their next call waits on it, from
    /// its start, as `loadWithin` describes. It starts nothing when the
    /// catalog needs no load, a load for the same access already runs, or the
    /// provider loads only on the caller's thread; the next call then loads
    /// as before. A load for another provider or access is left first.
    pub fn startLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
    ) void {
        if (comptime builtin.single_threaded) return;
        if (!provider.reports_connection) return;
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        self.leaveLoadForOtherAccess(provider, input.access);
        if (self.pending_load != null) return;
        self.pending_load = CatalogLoad.start(alloc, provider, input, self.load_ended_fd) catch |err| {
            debug_trace.logf("gateway", "model catalog load not started early err={s}", .{@errorName(err)});
            return;
        };
    }

    /// Whether a load started on its own thread still runs.
    pub fn loadRunning(self: *const CapabilityResolver) bool {
        const load = self.pending_load orelse return false;
        return !load.finished.load(.acquire);
    }

    /// Takes the result of a load for `provider` and `access` that has
    /// ended, without waiting and without starting one. Returns whether it
    /// took one. A cancelled load counts as failed.
    pub fn adoptEndedLoad(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
    ) bool {
        const load = self.pending_load orelse return false;
        if (!load.finished.load(.acquire) or !load.serves(provider, access)) return false;
        self.pending_load = null;
        const requested = model_catalog.AccessMetadata.init(load.input.access);
        const started_ms = load.started_ms;
        // A load that ended cancelled is not adopted, as after any wait.
        self.adopt(alloc, provider, requested, started_ms, load.finish(alloc)) catch
            debug_trace.logf("gateway", "model catalog load ended cancelled", .{});
        return true;
    }

    /// The loaded catalog when it is `provider`'s, else null: a catalog
    /// loaded for another provider does not list this one's models.
    pub fn catalogEntriesFor(self: *const CapabilityResolver, provider: model_provider.ProviderId) ?[]const model_catalog.ModelCatalogEntry {
        const held = self.provider_id orelse return null;
        if (!std.meta.eql(held, provider)) return null;
        return self.catalogEntries();
    }

    /// `refreshIfDue` for a caller that must not wait out a refresh that
    /// cannot reach the catalog. A due load runs as `loadWithin` describes;
    /// one given up on fails as any failed refresh does, so the catalog
    /// already loaded for the same access stays in use until the next
    /// refresh is due.
    pub fn refreshWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
    ) model_capabilities.ResolveError!void {
        if (!self.loadDue(provider, .init(input.access), model_catalog.clockMs())) return;
        try self.loadWithin(alloc, provider, input, wait_ms);
    }

    /// Loads the catalog on a thread of its own, because on a dead network
    /// the load can sit in a DNS lookup that std.Io cannot cut short until
    /// the system resolver gives up. When its request still has no
    /// connection `wait_ms` after the load started, the load counts as a
    /// transport failure; it is cancelled, never adopted, and freed once it
    /// ends. A load whose request has connected is waited for until it ends,
    /// within its own deadline, so a slow link still gets the catalog. A
    /// provider that does not report its connection loads inline, as
    /// `refreshIfDue` does. A cancelled wait leaves the load running for the
    /// next call. A cancelled load's request walks away from a lookup that
    /// still hangs (`gateway_client.openRequestOnJob`), so freeing the load
    /// at shutdown does not wait the lookup out.
    fn loadWithin(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        wait_ms: i64,
    ) model_capabilities.ResolveError!void {
        if (comptime builtin.single_threaded) return self.refreshIfDue(alloc, provider, input);
        self.leaveLoadForOtherAccess(provider, input.access);
        if (!provider.reports_connection) return self.refreshIfDue(alloc, provider, input);
        self.freeEndedAbandonedLoads(alloc);
        const kind: []const u8 = if (self.state == .idle) "first load" else "refresh";
        const load = self.pending_load orelse started: {
            const started = CatalogLoad.start(alloc, provider, input, self.load_ended_fd) catch |err| {
                debug_trace.logf("gateway", "model catalog {s} runs inline err={s}", .{ kind, @errorName(err) });
                return self.refreshIfDue(alloc, provider, input);
            };
            self.pending_load = started;
            break :started started;
        };
        if (!load.finished.load(.acquire)) debug_trace.logf("gateway", "model catalog {s} wait started", .{kind});
        while (!load.finished.load(.acquire)) {
            if (input.cancel_flag) |flag| {
                if (flag.load(.seq_cst)) return error.Cancelled;
            }
            const waited_ms = model_catalog.clockMs() - load.started_ms;
            if (waited_ms >= wait_ms and !load.connected.load(.acquire)) {
                self.abandonPendingLoad();
                debug_trace.logf("gateway", "model catalog {s} abandoned before it connected waited_ms={d}", .{ kind, waited_ms });
                const requested = model_catalog.AccessMetadata.init(load.input.access);
                return self.adopt(alloc, provider, requested, load.started_ms, .{ .failed = .{
                    .access = requested,
                    .anonymous_fallback_used = false,
                    .failure = .{ .category = .transport },
                } });
            }
            if (builtin.is_test) _ = test_load_waits_while_running.fetchAdd(1, .monotonic);
            waitLoadPoll(load);
        }
        self.pending_load = null;
        const requested = model_catalog.AccessMetadata.init(load.input.access);
        const started_ms = load.started_ms;
        try self.adopt(alloc, provider, requested, started_ms, load.finish(alloc));
    }

    /// Leaves a pending load started for another provider or access, such as
    /// by `startLoad`: it would answer for the wrong catalog. Every call that
    /// loads or adopts a catalog leaves it first, also for a provider that
    /// loads on the caller's thread.
    fn leaveLoadForOtherAccess(self: *CapabilityResolver, provider: model_catalog.Provider, access: credentials.CatalogAccess) void {
        const pending = self.pending_load orelse return;
        if (pending.serves(provider, access)) return;
        const kind: []const u8 = if (self.state == .idle) "first load" else "refresh";
        debug_trace.logf("gateway", "model catalog {s} left: started for another provider or access", .{kind});
        self.abandonPendingLoad();
    }

    /// Cancels the pending load and keeps it until it ends, unadopted.
    fn abandonPendingLoad(self: *CapabilityResolver) void {
        const load = self.pending_load orelse return;
        load.cancel_requested.store(true, .seq_cst);
        self.pending_load = null;
        load.next = self.abandoned_loads;
        self.abandoned_loads = load;
    }

    /// Waits up to one load poll for `load` to finish. A cancelled task gets
    /// `Canceled` at once, so that case sleeps the poll as before instead of
    /// looping without a wait.
    fn waitLoadPoll(load: *CatalogLoad) void {
        const timeout: std.Io.Timeout = .{ .duration = .{ .raw = .fromNanoseconds(@intCast(loadPollNs())), .clock = .awake } };
        load.done.waitTimeout(io_mod.getIo(), timeout) catch |err| {
            if (builtin.is_test and err == error.Canceled) test_load_wait_cancelled.set(io_mod.getIo());
            switch (err) {
                error.Timeout => {},
                error.Canceled => io_mod.sleep(loadPollNs()),
            }
        };
    }

    fn freeEndedAbandonedLoads(self: *CapabilityResolver, alloc: Allocator) void {
        var link = &self.abandoned_loads;
        while (link.*) |load| {
            if (load.finished.load(.acquire)) {
                link.* = load.next;
                load.discard(alloc);
            } else {
                link = &load.next;
            }
        }
    }

    pub fn resolve(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        input: model_catalog.FetchInput,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
    ) model_capabilities.ResolveError!model_capabilities.Capabilities {
        if (!self.holdsCatalogFor(provider, input.access)) {
            try self.refreshIfDue(alloc, provider, input);
        }

        if (self.state == .failed) {
            debug_trace.logf(
                "gateway",
                "model catalog lookup outcome=cache_failed model={s}",
                .{model},
            );
            return fallback;
        }
        for (self.catalog.items) |entry| {
            if (std.mem.eql(u8, entry.id, model)) {
                debug_trace.logf(
                    "gateway",
                    "model catalog lookup outcome=ready_hit model={s}",
                    .{model},
                );
                return model_capabilities.mergeCapabilities(
                    fallback,
                    model_catalog_metadata.fromCatalogEntry(entry),
                );
            }
        }
        debug_trace.logf(
            "gateway",
            "model catalog lookup outcome=missing_entry model={s}",
            .{model},
        );
        return fallback;
    }

    pub fn available(
        self: *const CapabilityResolver,
        model: []const u8,
        fallback: model_capabilities.Capabilities,
    ) model_capabilities.Capabilities {
        if (self.state == .ready) {
            for (self.catalog.items) |entry| {
                if (std.mem.eql(u8, entry.id, model)) {
                    return model_capabilities.mergeCapabilities(
                        fallback,
                        model_catalog_metadata.fromCatalogEntry(entry),
                    );
                }
            }
        }
        return fallback;
    }

    pub fn catalogEntries(self: *const CapabilityResolver) ?[]const model_catalog.ModelCatalogEntry {
        if (self.state != .ready) return null;
        return self.catalog.items;
    }

    pub fn adoptOwnedCatalog(
        self: *CapabilityResolver,
        alloc: Allocator,
        provider: model_catalog.Provider,
        access: credentials.CatalogAccess,
        owned_catalog: *std.ArrayList(model_catalog.ModelCatalogEntry),
    ) void {
        self.leaveLoadForOtherAccess(provider, access);
        model_catalog.freeModelCatalog(alloc, &self.catalog);
        self.catalog = owned_catalog.*;
        owned_catalog.* = .empty;
        publishTokenPassModels(provider, self.catalog.items);
        self.state = .ready;
        self.last_attempt_ms = model_catalog.clockMs();
        self.requested_access = .init(access);
        self.provider_id = provider.provider_id;
    }
};

/// Hands an AI Gateway catalog's Token Pass marks to `token_pass_team`, for
/// `fx ask` and ACP, which resolve models through this catalog. Another
/// provider's catalog says nothing about the AI Gateway team.
fn publishTokenPassModels(provider: model_catalog.Provider, entries: []const model_catalog.ModelCatalogEntry) void {
    if (provider.provider_id != .gateway) return;
    token_pass_team.publishCatalog(entries);
}

/// How long a request waits for a model catalog load to connect, for
/// `CapabilityResolver.resolveWithin` and `refreshWithin`. A healthy network
/// connects well within this, and a connected load is waited for until it
/// ends. On a dead network the load would hold the request until its DNS
/// lookup or connect timed out, 20 to 30 seconds, before the request could
/// go on.
pub const catalog_connect_wait_ms: i64 = 2_000;

/// How often `CapabilityResolver.loadWithin` checks its cancel flag and connect
/// wait while a load runs.
const load_poll_ns = 2 * std.time.ns_per_ms;
var test_load_poll_ns: ?u64 = null;
/// Waits `CapabilityResolver.loadWithin` began while its load still ran.
var test_load_waits_while_running: std.atomic.Value(u32) = .init(0);
/// Set when a wait in `CapabilityResolver.waitLoadPoll` returned `Canceled`.
var test_load_wait_cancelled: std.Io.Event = .unset;
/// How long a test waits for `CapabilityResolver.loadWithin` to wait, or for
/// its wait to be cancelled, before it fails.
const test_load_wait_limit_ms: i64 = 3_000;
/// How long a `GatedCatalog` fetch waits for its release before it fails.
/// Longer than every test wait, so the test's own check fails first; it only
/// keeps a catalog that is never released from hanging the thread that joins
/// its load.
const gated_catalog_hold_limit_ms: i64 = 2 * test_load_wait_limit_ms;

fn loadPollNs() u64 {
    if (builtin.is_test) {
        if (test_load_poll_ns) |ns| return ns;
    }
    return load_poll_ns;
}

/// A catalog load on a thread of its own. It owns copies of the access and
/// endpoint, because the caller's credential can be replaced while the load
/// runs, and its own cancel and connection flags.
const CatalogLoad = struct {
    provider: model_catalog.Provider,
    input: model_catalog.FetchInput,
    started_ms: i64,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    /// Set by the provider once the load's request has a connection.
    connected: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    /// Set after `finished`, to wake `CapabilityResolver.loadWithin`.
    done: std.Io.Event = .unset,
    /// Set before `finished`; owns any loaded catalog.
    result: model_catalog.FetchResult = undefined,
    thread: std.Thread = undefined,
    /// The next load in `CapabilityResolver.abandoned_loads`.
    next: ?*CatalogLoad = null,
    /// `CapabilityResolver.load_ended_fd` when the load started.
    ended_fd: ?std.posix.fd_t,

    fn start(alloc: Allocator, provider: model_catalog.Provider, input: model_catalog.FetchInput, ended_fd: ?std.posix.fd_t) !*CatalogLoad {
        const load = try alloc.create(CatalogLoad);
        errdefer alloc.destroy(load);
        const endpoint = try alloc.dupe(u8, input.endpoint);
        errdefer alloc.free(endpoint);
        const access = try dupeCatalogAccess(alloc, input.access);
        errdefer freeCatalogAccess(alloc, access);
        load.* = .{
            .provider = provider,
            .input = .{
                .access = access,
                .endpoint = endpoint,
                .cancel_flag = &load.cancel_requested,
                .view = input.view,
                .connected = &load.connected,
            },
            .started_ms = model_catalog.clockMs(),
            .ended_fd = ended_fd,
        };
        load.thread = try std.Thread.spawn(.{}, run, .{ load, alloc });
        return load;
    }

    fn run(self: *CatalogLoad, alloc: Allocator) void {
        self.result = model_catalog.fetchWithPublicFallback(self.provider, alloc, self.input);
        const ended_fd = self.ended_fd;
        self.finished.store(true, .release);
        // Safe: the waiter frees the load only after joining this thread.
        self.done.set(io_mod.getIo());
        // The owner keeps the file open until it joined this thread. A write
        // that fails finds the pipe full, which already holds a wake.
        if (ended_fd) |fd| _ = std.c.write(fd, &[1]u8{0}, 1);
    }

    fn serves(self: *const CatalogLoad, provider: model_catalog.Provider, access: credentials.CatalogAccess) bool {
        return std.meta.eql(self.provider.provider_id, provider.provider_id) and
            std.meta.eql(model_catalog.AccessMetadata.init(self.input.access), model_catalog.AccessMetadata.init(access));
    }

    /// Joins a finished load, frees it, and returns its result.
    fn finish(self: *CatalogLoad, alloc: Allocator) model_catalog.FetchResult {
        self.thread.join();
        const result = self.result;
        self.destroy(alloc);
        return result;
    }

    /// Cancels the load, waits for it, and frees it with anything it loaded.
    fn discard(self: *CatalogLoad, alloc: Allocator) void {
        self.cancel_requested.store(true, .seq_cst);
        self.thread.join();
        switch (self.result) {
            .loaded => |loaded| {
                var catalog = loaded.catalog;
                debug_trace.logf("gateway", "model catalog load discarded entries={d}", .{catalog.items.len});
                model_catalog.freeModelCatalog(alloc, &catalog);
            },
            .failed => {},
        }
        self.destroy(alloc);
    }

    fn destroy(self: *CatalogLoad, alloc: Allocator) void {
        freeCatalogAccess(alloc, self.input.access);
        alloc.free(self.input.endpoint);
        alloc.destroy(self);
    }
};

/// Returns `access` with its credential, team, and account copied; free it
/// with `freeCatalogAccess`.
fn dupeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) Allocator.Error!credentials.CatalogAccess {
    var owned = switch (access) {
        .public_only, .host_managed => return access,
        .authenticated => |borrowed| borrowed,
    };
    const credential = try alloc.dupe(u8, owned.credential);
    errdefer secret.zeroAndFree(alloc, credential);
    const team_context = if (owned.team_context) |team| try alloc.dupe(u8, team) else null;
    errdefer if (team_context) |team| alloc.free(team);
    const account_id = if (owned.account_id) |account| try alloc.dupe(u8, account) else null;
    owned.credential = credential;
    owned.team_context = team_context;
    owned.account_id = account_id;
    return .{ .authenticated = owned };
}

fn freeCatalogAccess(alloc: Allocator, access: credentials.CatalogAccess) void {
    switch (access) {
        .public_only, .host_managed => {},
        .authenticated => |owned| {
            secret.zeroAndFree(alloc, @constCast(owned.credential));
            if (owned.team_context) |team| alloc.free(team);
            if (owned.account_id) |account| alloc.free(account);
        },
    }
}

const FakeCatalog = struct {
    outcome: enum {
        cancelled,
        unavailable,
        authenticated_rejected_then_ready,
        /// Fails as an authentication error without a credential, as Codex,
        /// Grok and an auth-required Gateway catalog do, and is ready with one.
        needs_credential,
        ready,
    },
    calls: usize = 0,
    saw_authenticated_access: bool = false,
    saw_public_retry: bool = false,

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: model_catalog.FetchInput,
    ) Allocator.Error!model_catalog.ProviderResult {
        const self: *FakeCatalog = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.outcome == .authenticated_rejected_then_ready) {
            if (self.calls == 1) {
                self.saw_authenticated_access =
                    std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key") and
                    std.mem.eql(u8, input.access.teamContext() orelse "", "team_123");
                return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
            }
            self.saw_public_retry =
                input.access.authorizationCredential() == null and
                input.access.teamContext() == null and
                input.access.publicOnlyReason() == .authenticated_credential_rejected;
            self.outcome = .ready;
        }
        if (self.outcome == .needs_credential and input.access.authorizationCredential() == null) {
            return .{ .failure = .{ .category = .authentication, .http_status = .unauthorized } };
        }
        switch (self.outcome) {
            .cancelled => return .{ .failure = .{ .category = .cancellation } },
            .unavailable => return .{ .failure = .{ .category = .transport } },
            .authenticated_rejected_then_ready => unreachable,
            .ready, .needs_credential => {
                var entries: std.ArrayList(model_catalog.ModelCatalogEntry) = .empty;
                errdefer model_catalog.freeModelCatalog(alloc, &entries);
                const id = try alloc.dupe(u8, "provider/model");
                errdefer alloc.free(id);
                const model_type = try alloc.dupe(u8, "language");
                errdefer alloc.free(model_type);
                const entry = model_catalog.ModelCatalogEntry{
                    .id = id,
                    .model_type = model_type,
                    .has_vision = true,
                    .has_file_input = true,
                    .context_window = 256_000,
                    .max_tokens = 32_000,
                };
                try entries.append(alloc, entry);
                return .{ .catalog = entries };
            },
        }
    }

    fn provider(self: *FakeCatalog) model_catalog.Provider {
        return .{
            .context = self,
            .fetch_fn = fetch,
        };
    }
};

const FakeChatUrl = struct {
    resolved: []const u8,

    fn resolve(raw: ?*anyopaque, fallback: []const u8) []const u8 {
        const self: *FakeChatUrl = @ptrCast(@alignCast(raw.?));
        _ = fallback;
        return self.resolved;
    }
};

/// A catalog that answers like `FakeCatalog.ready` once released, and fails
/// as cancelled once its fetch is cancelled, like a lookup on a dead network.
/// It reports its connection, at once when `connects` is set.
const GatedCatalog = struct {
    connects: bool = false,
    /// False for a fetch that cannot be cut short, which answers only once
    /// released.
    honors_cancel: bool = true,
    reports_connection: bool = true,
    released: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(usize) = .init(0),
    /// Set once the fetch saw its cancel; a test waits on it.
    saw_cancel: std.Io.Event = .unset,
    saw_credential: std.atomic.Value(bool) = .init(false),

    fn fetch(
        raw: ?*anyopaque,
        alloc: Allocator,
        input: model_catalog.FetchInput,
    ) Allocator.Error!model_catalog.ProviderResult {
        const self: *GatedCatalog = @ptrCast(@alignCast(raw.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        if (self.connects) input.connected.?.store(true, .release);
        if (std.mem.eql(u8, input.access.authorizationCredential() orelse "", "test-key")) {
            self.saw_credential.store(true, .seq_cst);
        }
        const zio = io_mod.getIo();
        const started = std.Io.Clock.Timestamp.now(zio, .awake);
        while (!self.released.load(.seq_cst)) {
            if (self.honors_cancel) if (input.cancel_flag) |flag| if (flag.load(.seq_cst)) {
                self.saw_cancel.set(zio);
                return .{ .failure = .{ .category = .cancellation } };
            };
            if (started.durationTo(std.Io.Clock.Timestamp.now(zio, .awake)).raw.toMilliseconds() >= gated_catalog_hold_limit_ms) {
                return .{ .failure = .{ .category = .runtime } };
            }
            io_mod.sleep(std.time.ns_per_ms);
        }
        var ready = FakeCatalog{ .outcome = .ready };
        return FakeCatalog.fetch(&ready, alloc, input);
    }

    fn provider(self: *GatedCatalog) model_catalog.Provider {
        return .{ .context = self, .fetch_fn = fetch, .reports_connection = self.reports_connection };
    }
};
