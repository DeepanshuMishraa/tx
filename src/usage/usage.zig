//! `/usage`: the module's front door. tx hands in a `Host` (HTTP, clock,
//! home directory) and a `Credential` for the provider in use; the TUI and
//! CLI call the `Dashboard` and render its `Snapshot`. AI Gateway sign-ins
//! read usage reports; a ChatGPT plan through Codex reads its limits, and a
//! Grok plan its allowance and credits. All usage logic lives here.

const std = @import("std");
const builtin = @import("builtin");
pub const report = @import("report.zig");
pub const policy = @import("policy.zig");
pub const cache = @import("cache.zig");
pub const view = @import("view.zig");
pub const codex = @import("codex.zig");
pub const grok = @import("grok.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Period = view.Period;
pub const View = view.View;
pub const Scope = report.Scope;

/// Which service a request goes to; tx resolves the origin.
pub const Service = enum {
    /// `ai-gateway.vercel.sh` (`/v1/report`).
    gateway,
    /// `api.vercel.com` (`/ai-gateway/usage-report`).
    vercel_api,
    /// `chatgpt.com` (`/backend-api/wham/usage`).
    chatgpt,
    /// The Grok CLI proxy, `cli-chat-proxy.grok.com/v1` (`/billing`).
    grok,
};

pub const Request = struct {
    service: Service,
    path: []const u8,
    bearer: []const u8,
    /// Sent as `x-vercel-ai-gateway-team` when set.
    team: ?[]const u8,
    /// The provider account: `chatgpt-account-id` for ChatGPT, `x-userid`
    /// for Grok.
    account_id: ?[]const u8 = null,
};

pub const Response = struct {
    status: u16,
    body: []u8,
};

/// `Unavailable` means no usable answer arrived. `BadResponse` means an answer
/// arrived but cannot be used.
pub const FetchError = error{ Cancelled, Unavailable, BadResponse, OutOfMemory };

pub const Host = struct {
    ctx: ?*anyopaque = null,
    /// Performs one GET. The body is allocated with `alloc`; caller frees it.
    fetch_fn: *const fn (ctx: ?*anyopaque, alloc: Allocator, request: Request, cancel: *std.atomic.Value(bool)) FetchError!Response,
    /// Milliseconds since the Unix epoch.
    now_fn: *const fn (ctx: ?*anyopaque) i64,
    /// The I/O implementation for files, locks and the worker.
    io_fn: *const fn (ctx: ?*anyopaque) Io,
    /// The folder that holds tx's folder: the user's home directory, or the
    /// parent of `$TX_HOME`. The cache lives in `<home>/<tx_dir_name>`.
    home: []const u8,
    /// The name of tx's folder inside `home`.
    tx_dir_name: []const u8 = ".tx",
    /// After the provider refuses a sign-in, a newer token for the same
    /// sign-in that another tx process saved since, or null. Allocated with
    /// `alloc`. Runs where the fetch runs, never under the dashboard's lock.
    /// Null when the host cannot renew sign-ins.
    renew_fn: ?*const fn (ctx: ?*anyopaque, alloc: Allocator, renewal: Renewal) ?[]u8 = null,
};

/// The sign-in a refused fetch sent, for `Host.renew_fn`. Borrowed.
pub const Renewal = struct {
    scope: Scope,
    rejected: []const u8,
    team: ?[]const u8,
    account_id: ?[]const u8,
};

/// The sign-in `/usage` reads with. The bearer is borrowed only for the call
/// that receives it; the dashboard keeps its own copy.
pub const Credential = struct {
    scope: Scope,
    bearer: []const u8,
    /// Required for `.member`.
    team: ?[]const u8,
    /// Stable per person: the tx login account, the ChatGPT account, or the
    /// API key itself.
    subject: []const u8,
    /// For `.codex` and `.grok`: the provider account the plan belongs to.
    account_id: ?[]const u8 = null,
    /// Who the numbers belong to, shown in the heading, e.g.
    /// `acme-design-tools-platform (tx login)`. Never a secret.
    label: []const u8 = "",
};

/// Why usage cannot be shown at all.
pub const Unavailable = enum {
    /// Not signed in to AI Gateway (a subscription provider, or no sign-in).
    no_gateway_sign_in,
    /// tx login without a team.
    no_team,
    /// Signed in to a provider whose usage `/usage` cannot show yet.
    unsupported_provider,
    /// The provider's sign-in has expired; it renews on the next message.
    refresh_needed,
};

/// Why the last refresh failed. Cached numbers stay on screen.
pub const Failure = enum {
    network,
    /// 401/403: the provider refused this sign-in.
    refused,
    /// 402/404: the team cannot use usage reports.
    not_available,
    rate_limited,
    server,
    bad_response,
    cache,
};

pub const Status = union(enum) {
    ready,
    fetching,
    failed: Failure,
    unavailable: Unavailable,
};

/// Everything `/usage` shows at one moment: a view per period, the status,
/// and who the numbers belong to. Caller owns it.
pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// Indexed by `@intFromEnum(Period)`.
    views: [Period.all.len]View,
    status: Status,
    label: []const u8,
    /// When the snapshot was taken, for "updated Nm ago".
    now_ms: i64,
    /// Whose usage this is; null when there is no usable sign-in.
    scope: ?Scope = null,
    /// For `.codex`: the ChatGPT plan's limits, when fetched.
    codex_usage: ?codex.Usage = null,
    codex_at_ms: ?i64 = null,
    /// For `.grok`: the Grok plan's allowance and credits, when fetched.
    grok_usage: ?grok.Usage = null,
    grok_at_ms: ?i64 = null,

    pub fn of(self: *const Snapshot, period: Period) *const View {
        return &self.views[@backingInt(period)];
    }

    /// The member's budget, when AI Gateway reported one.
    pub fn budget(self: *const Snapshot) ?report.Budget {
        return self.views[0].budget;
    }

    /// The UTC day the budget next resets, when known.
    pub fn budgetResetDay(self: *const Snapshot) ?i64 {
        const b = self.budget() orelse return null;
        return report.budgetResetDay(b.period, report.utcDay(self.now_ms));
    }

    /// Codex tokens for `period` from ChatGPT's daily activity, when known.
    pub fn codexTokens(self: *const Snapshot, period: Period) ?u64 {
        const u = self.codex_usage orelse return null;
        const profile = u.profile orelse return null;
        const range = self.days(period);
        return profile.tokensBetween(range[0], range[1]);
    }

    /// Each Codex model and speed's share of `period`, largest first.
    pub fn codexModelShares(self: *const Snapshot, period: Period, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        const range = self.days(period);
        return b.modelShares(range[0], range[1], out);
    }

    /// Each surface's share of `period` (cli, desktop app, ...), largest first.
    pub fn codexSurfaceShares(self: *const Snapshot, period: Period, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        const range = self.days(period);
        return b.surfaceShares(range[0], range[1], out);
    }

    /// Every Codex model and speed over all the breakdown's days: the names
    /// the model table makes room for in every period.
    pub fn codexModelsAll(self: *const Snapshot, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        return b.modelShares(std.math.minInt(i64), std.math.maxInt(i64), out);
    }

    /// Every surface over all the breakdown's days, largest first: the
    /// surface table's columns in every period.
    pub fn codexSurfacesAll(self: *const Snapshot, out: *[codex.max_shares]codex.Share) []codex.Share {
        const b = self.codexBreakdown() orelse return out[0..0];
        return b.surfaceShares(std.math.minInt(i64), std.math.maxInt(i64), out);
    }

    pub fn codexBreakdown(self: *const Snapshot) ?codex.Breakdown {
        const u = self.codex_usage orelse return null;
        return u.breakdown;
    }

    /// The first and last UTC day of `period`, ending today.
    fn days(self: *const Snapshot, period: Period) [2]i64 {
        const today = report.utcDay(self.now_ms);
        return .{ switch (period) {
            .today => today,
            .days_7 => today - 6,
            .month => report.monthStart(today),
        }, today };
    }

    /// When the numbers on screen were fetched, if any are shown.
    pub fn fetchedAtMs(self: *const Snapshot) ?i64 {
        return self.fetchedAtMsFor(.today);
    }

    /// When the numbers shown for `period` were fetched, if today's numbers are included.
    pub fn fetchedAtMsFor(self: *const Snapshot, period: Period) ?i64 {
        if (self.scope == .codex) return self.codex_at_ms;
        if (self.scope == .grok) return self.grok_at_ms;
        return self.of(period).fetched_at_ms;
    }

    pub fn deinit(self: *Snapshot) void {
        for (&self.views) |*v| v.deinit();
        self.arena.deinit();
    }
};

const Session = struct {
    identity: cache.Identity,
    scope: Scope,
    bearer: []u8,
    team: ?[]u8,
    label: []u8,
    account_id: ?[]u8 = null,

    fn deinit(self: *Session, gpa: Allocator) void {
        std.crypto.secureZero(u8, self.bearer);
        gpa.free(self.bearer);
        if (self.team) |t| gpa.free(t);
        gpa.free(self.label);
        if (self.account_id) |a| gpa.free(a);
    }
};

pub const Dashboard = struct {
    gpa: Allocator,
    host: Host,

    mutex: Io.Mutex = .init,
    is_open: bool = false,
    fetch_state: policy.State = .{},
    /// A new sign-in that has not had a fetch of its own finish or start yet,
    /// because the previous sign-in's fetch was still running when it arrived.
    fetch_owed: bool = false,
    session: ?Session = null,
    unavailable: ?Unavailable = null,
    entry: ?cache.Owned = null,
    /// In-memory partial result for the fetch in flight (or retained after a
    /// later request fails); never written to the shared cache file.
    partial: ?Partial = null,
    failure: ?Failure = null,
    /// Bumps on every change the UI should redraw for. `usize` keeps it
    /// atomic on wasm32; readers only compare it, so wrapping is harmless.
    generation: std.atomic.Value(usize) = .init(0),
    worker: ?std.Thread = null,
    /// Runs each fetch inside `tick` and `waitForFetch` instead of on a worker
    /// thread: always in single-threaded builds (wasm), and in tests of that
    /// path.
    inline_fetches: bool = builtin.single_threaded,
    /// A fetch `inline_fetches` started, waiting for `tick` or `waitForFetch`
    /// to run it outside the lock.
    queued_job: ?Job = null,
    cancel: std.atomic.Value(bool) = .init(false),

    /// Comptime-callable, so an owner can hold a default dashboard.
    pub fn init(gpa: Allocator, host: Host) Dashboard {
        return .{ .gpa = gpa, .host = host };
    }

    fn io(self: *const Dashboard) Io {
        return self.host.io_fn(self.host.ctx);
    }

    /// Cancels the fetch in flight and frees everything. Safe to call twice.
    pub fn deinit(self: *Dashboard) void {
        self.cancel.store(true, .release);
        self.joinWorker();
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (self.queued_job) |*job| job.deinit(self.gpa);
        self.queued_job = null;
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = null;
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.is_open = false;
    }

    /// Enter on `/usage`: show what is cached for this sign-in at once, and
    /// fetch when the floor allows. Never waits on the network.
    pub fn open(self: *Dashboard, credential: ?Credential) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = true;
        self.installCredentialLocked(credential);
        _ = self.maybeStartLocked(.open);
        self.bump();
    }

    /// Enter on `/usage` when there is nothing to fetch with: shows why.
    pub fn openUnavailable(self: *Dashboard, reason: Unavailable) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = true;
        self.dropSessionLocked(reason);
        self.bump();
    }

    pub fn close(self: *Dashboard) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.is_open = false;
    }

    /// `Ctrl+R`. Returns whether a fetch started.
    pub fn refresh(self: *Dashboard) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const started = self.maybeStartLocked(.manual);
        if (started) self.bump();
        return started;
    }

    /// Call from the event loop; starts the 15-minute refresh when due, and a
    /// new sign-in's first fetch once the previous sign-in's has finished.
    /// With `inline_fetches`, it also runs the fetch `open`, `refresh` or this
    /// call started, so call it only where the host's fetch may pulse the
    /// event loop.
    pub fn tick(self: *Dashboard) void {
        {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            if (self.maybeStartLocked(if (self.fetch_owed) .open else .timer)) self.bump();
        }
        self.runQueuedFetch();
    }

    /// The host's clock, which snapshots are taken by.
    pub fn nowMs(self: *const Dashboard) i64 {
        return self.host.now_fn(self.host.ctx);
    }

    /// Changes whenever the snapshot may differ; redraw when it moves.
    pub fn generationCount(self: *const Dashboard) u64 {
        return self.generation.load(.acquire);
    }

    const PartialState = struct {
        entry: ?cache.Entry,
        days_7_entry: ?cache.Entry,
        month_entry: ?cache.Entry,
        available: view.Availability,
    };

    fn resolveSnapshotPartialLocked(
        self: *const Dashboard,
        gpa: Allocator,
        now: i64,
        merged_partial: *?cache.Owned,
    ) PartialState {
        const base: ?cache.Entry = if (self.entry) |e| e.entry else null;
        const fallback: PartialState = .{
            .entry = base,
            .days_7_entry = base,
            .month_entry = base,
            .available = .{},
        };
        const s = self.session orelse return fallback;
        const p = self.partial orelse return fallback;
        if (!std.mem.eql(u8, &s.identity, &p.identity)) return fallback;
        const today = report.utcDay(now);
        const base_fin = if (base) |b| cache.finishedBy(b.finished, now) else null;
        const base_finished_today = if (base_fin) |f| f.day == today else false;
        const base_has_finished = base_fin != null;
        var incoming = p.owned.entry;
        if (base_finished_today and !p.available.month) incoming.finished = null;
        const combined = cache.merge(base orelse .{}, incoming, now);
        merged_partial.* = cache.own(gpa, p.identity, combined) catch return fallback;
        const merged = merged_partial.*.?.entry;
        return .{
            .entry = merged,
            .days_7_entry = if (p.available.days_7 or base_finished_today or !base_has_finished) merged else base,
            .month_entry = if (p.available.month or base_finished_today or !base_has_finished) merged else base,
            .available = .{
                .days_7 = base_has_finished or p.available.days_7,
                .month = base_has_finished or p.available.month,
            },
        };
    }

    pub fn snapshot(self: *Dashboard, gpa: Allocator) Allocator.Error!Snapshot {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.reloadEntryLocked();
        const now = self.host.now_fn(self.host.ctx);
        var merged_partial: ?cache.Owned = null;
        defer if (merged_partial) |*m| m.deinit();
        const state = self.resolveSnapshotPartialLocked(gpa, now, &merged_partial);
        const entry = state.entry;
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const label = try arena.allocator().dupe(u8, if (self.session) |s| s.label else "");
        var views: [Period.all.len]View = undefined;
        var built: usize = 0;
        errdefer for (views[0..built]) |*v| v.deinit();
        for (Period.all, 0..) |period, i| {
            const period_entry = switch (period) {
                .today => state.entry,
                .days_7 => state.days_7_entry,
                .month => state.month_entry,
            };
            views[i] = try view.buildParts(gpa, period_entry, period, now, state.available);
            built += 1;
        }
        const status: Status = if (self.unavailable) |u|
            .{ .unavailable = u }
        else if (self.fetch_state.in_flight)
            .fetching
        else if (self.failure) |f|
            .{ .failed = f }
        else
            .ready;
        const codex_entry: ?cache.Codex = if (entry) |e| e.codex else null;
        // Allocate before the arena is copied into the result.
        const codex_usage: ?codex.Usage = if (codex_entry) |c| try c.value.clone(arena.allocator()) else null;
        const grok_entry: ?cache.Grok = if (entry) |e| e.grok else null;
        const grok_usage: ?grok.Usage = if (grok_entry) |g| try g.value.clone(arena.allocator()) else null;
        return .{
            .arena = arena,
            .views = views,
            .status = status,
            .label = label,
            .now_ms = now,
            .scope = if (self.session) |s| s.scope else null,
            .codex_usage = codex_usage,
            .codex_at_ms = if (codex_entry) |c| c.at_ms else null,
            .grok_usage = grok_usage,
            .grok_at_ms = if (grok_entry) |g| g.at_ms else null,
        };
    }

    /// `waitForFetch` that stops waiting once `stop` is set: it then cancels
    /// the fetch in flight, which ends at its next look at the cancel, and
    /// joins it. For `tx usage`, which stops when its terminal hangs up. A
    /// fetch that runs inline, with no worker, runs to its end.
    pub fn waitForFetchUnless(self: *Dashboard, stop: *const std.atomic.Value(bool)) void {
        self.runQueuedFetch();
        while (self.fetchInFlight()) {
            if (stop.load(.seq_cst)) {
                self.cancel.store(true, .release);
                break;
            }
            // The worker and the caller's watch only set flags, so the wait
            // polls them. A cancelled sleep ends the polling and cancels the
            // fetch, so the join below does not wait on a fetch nobody stops.
            self.io().sleep(.fromMilliseconds(stop_poll_ms), .awake) catch {
                self.cancel.store(true, .release);
                break;
            };
        }
        self.joinWorker();
    }

    /// How often `waitForFetchUnless` looks at its stop flag.
    const stop_poll_ms = 10;

    fn fetchInFlight(self: *Dashboard) bool {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        return self.fetch_state.in_flight;
    }

    /// Runs a fetch `inline_fetches` queued, without the lock: while a request
    /// waits, the host's fetch may pulse the event loop, which calls back into
    /// the dashboard to redraw.
    fn runQueuedFetch(self: *Dashboard) void {
        const job = blk: {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            const queued = self.queued_job orelse return;
            self.queued_job = null;
            break :blk queued;
        };
        runJob(self, job);
    }

    fn bump(self: *Dashboard) void {
        _ = self.generation.fetchAdd(1, .acq_rel);
    }

    fn joinWorker(self: *Dashboard) void {
        const thread = blk: {
            self.mutex.lockUncancelable(self.io());
            defer self.mutex.unlock(self.io());
            const t = self.worker orelse return;
            self.worker = null;
            break :blk t;
        };
        thread.join();
    }

    fn installCredentialLocked(self: *Dashboard, credential: ?Credential) void {
        const c = credential orelse {
            self.dropSessionLocked(.no_gateway_sign_in);
            return;
        };
        const team = c.team orelse "";
        if (c.scope == .member and team.len == 0) {
            self.dropSessionLocked(.no_team);
            return;
        }
        const identity = cache.identityOf(c.scope, c.subject, team);
        if (self.session) |*s| {
            if (std.mem.eql(u8, &s.identity, &identity)) {
                // Same person; take the fresher token.
                const bearer = self.gpa.dupe(u8, c.bearer) catch return;
                std.crypto.secureZero(u8, s.bearer);
                self.gpa.free(s.bearer);
                s.bearer = bearer;
                return;
            }
        }
        const bearer = self.gpa.dupe(u8, c.bearer) catch return self.dropSessionLocked(.no_gateway_sign_in);
        const team_copy: ?[]u8 = if (c.team) |t| (self.gpa.dupe(u8, t) catch {
            self.gpa.free(bearer);
            return self.dropSessionLocked(.no_gateway_sign_in);
        }) else null;
        const label = self.gpa.dupe(u8, c.label) catch {
            self.gpa.free(bearer);
            if (team_copy) |t| self.gpa.free(t);
            return self.dropSessionLocked(.no_gateway_sign_in);
        };
        const account_copy: ?[]u8 = if (c.account_id) |a| (self.gpa.dupe(u8, a) catch {
            self.gpa.free(bearer);
            if (team_copy) |t| self.gpa.free(t);
            self.gpa.free(label);
            return self.dropSessionLocked(.no_gateway_sign_in);
        }) else null;
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = .{
            .identity = identity,
            .scope = c.scope,
            .bearer = bearer,
            .team = team_copy,
            .label = label,
            .account_id = account_copy,
        };
        self.unavailable = null;
        self.failure = null;
        // The floor is per sign-in: another sign-in's fetch says nothing about
        // how fresh these numbers are. A fetch still running for it finishes
        // first, so the first fetch for this one may be owed to `tick`.
        self.fetch_state.last_start_ms = null;
        self.fetch_state.failed_at_ms = null;
        self.fetch_owed = true;
        // Another identity's numbers never stay on screen (ShowsOwnIdentity).
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.reloadEntryLocked();
    }

    fn dropSessionLocked(self: *Dashboard, reason: Unavailable) void {
        if (self.session) |*s| s.deinit(self.gpa);
        self.session = null;
        if (self.partial) |*p| p.owned.deinit();
        self.partial = null;
        if (self.entry) |*e| e.deinit();
        self.entry = null;
        self.unavailable = reason;
    }

    /// Re-reads this sign-in's entry from the shared cache, which other tx
    /// processes may have written since, keeping the newer of each part. The
    /// file normally holds at least what is in memory, but after it was
    /// unreadable a store may have started over from less. A missing or
    /// unreadable file keeps what is in memory.
    fn reloadEntryLocked(self: *Dashboard) void {
        const s = self.session orelse return;
        var fresh = self.readCache(s.identity) orelse return;
        const now = self.host.now_fn(self.host.ctx);
        const base: cache.Entry = if (self.entry) |*e| e.entry else .{};
        const merged = cache.own(self.gpa, s.identity, cache.merge(base, fresh.entry, now)) catch {
            // Keep the existing in-memory entry (or null) on OOM so an unfiltered future-day cache never enters self.entry.
            fresh.deinit();
            return;
        };
        fresh.deinit();
        if (self.entry) |*e| e.deinit();
        self.entry = merged;
    }

    /// A copy of the entry the dashboard holds, when it is for `identity`.
    /// Called by the worker; the copy outlives the lock.
    fn ownedEntryFor(self: *Dashboard, identity: cache.Identity) ?cache.Owned {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const s = self.session orelse return null;
        if (!std.mem.eql(u8, &s.identity, &identity)) return null;
        const e = self.entry orelse return null;
        return cache.own(self.gpa, identity, e.entry) catch null;
    }

    fn readCache(self: *Dashboard, identity: cache.Identity) ?cache.Owned {
        var tx_dir = self.openTxDir() orelse return null;
        defer tx_dir.close(self.io());
        return cache.read(self.gpa, self.io(), tx_dir, identity);
    }

    /// The home directory, if the host gave an absolute one. An empty or
    /// relative `$HOME` counts as none, as everywhere else in tx.
    fn openHome(self: *Dashboard) ?Io.Dir {
        if (!Io.Dir.path.isAbsolute(self.host.home)) return null;
        return Io.Dir.openDirAbsolute(self.io(), self.host.home, .{}) catch null;
    }

    fn openTxDir(self: *Dashboard) ?Io.Dir {
        var home = self.openHome() orelse return null;
        defer home.close(self.io());
        return home.openDir(self.io(), self.host.tx_dir_name, .{}) catch null;
    }

    /// `~/.tx`, created private when missing: `tx usage` with only an API
    /// key may run before anything else made it.
    fn openOrCreateTxDir(self: *Dashboard) ?Io.Dir {
        var home = self.openHome() orelse return null;
        defer home.close(self.io());
        home.createDir(self.io(), self.host.tx_dir_name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return null,
        };
        return home.openDir(self.io(), self.host.tx_dir_name, .{}) catch null;
    }

    fn maybeStartLocked(self: *Dashboard, trigger: policy.Trigger) bool {
        const s = self.session orelse return false;
        const now = self.host.now_fn(self.host.ctx);
        if (!policy.due(trigger, self.is_open, self.fetch_state, now)) return false;
        // Another process may already hold today's finished days.
        self.reloadEntryLocked();
        const finished_day: ?i64 = if (self.entry) |e| (if (e.entry.finished) |f| f.day else null) else null;
        const job = Job.init(self.gpa, s, policy.plan(s.scope, finished_day, now), now) catch return false;
        if (builtin.single_threaded or self.inline_fetches) {
            // `open` and `refresh` only queue it, because a key read during
            // a model turn can call them; `tick` or `waitForFetch` runs it
            // once the lock is free.
            self.cancel.store(false, .release);
            self.queued_job = job;
        } else {
            // The previous worker has finished (in_flight is false); reap it.
            if (self.worker) |t| {
                t.join();
                self.worker = null;
            }
            self.cancel.store(false, .release);
            self.worker = std.Thread.spawn(.{}, runJob, .{ self, job }) catch {
                var j = job;
                j.deinit(self.gpa);
                return false;
            };
        }
        self.fetch_state.in_flight = true;
        self.fetch_state.last_start_ms = now;
        self.fetch_owed = false;
        return true;
    }

    fn finishJob(self: *Dashboard, job: *const Job, outcome: Outcome) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        self.fetch_state.in_flight = false;
        switch (outcome) {
            .stored => |owned| {
                self.fetch_state.failed_at_ms = null;
                self.installOwnedLocked(job, owned);
            },
            .failed => |failure| {
                // Only this sign-in's own failures hold its floor.
                const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;
                if (current) {
                    self.fetch_owed = false;
                    self.fetch_state.failed_at_ms = self.host.now_fn(self.host.ctx);
                    self.failure = failure;
                }
            },
            .cancelled => {},
        }
        self.bump();
    }

    fn installOwnedLocked(self: *Dashboard, job: *const Job, owned: cache.Owned) void {
        const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;
        if (current) {
            // This sign-in has had its fetch.
            self.fetch_owed = false;
            self.failure = null;
            if (self.partial) |*p| p.owned.deinit();
            self.partial = null;
            if (self.entry) |*e| e.deinit();
            self.entry = owned;
            self.adoptRenewedBearerLocked(job);
        } else {
            // The sign-in changed mid-fetch: the answer is cached
            // for its own identity but not shown.
            var o = owned;
            o.deinit();
        }
    }

    fn publishPartial(self: *Dashboard, job: *const Job, fetched: cache.Entry, available: view.Availability) void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        const s = self.session orelse return;
        if (!std.mem.eql(u8, &s.identity, &job.identity)) return;
        const now = self.host.now_fn(self.host.ctx);
        const existing: ?Partial = if (self.partial) |p| (if (std.mem.eql(u8, &p.identity, &job.identity)) p else null) else null;
        const base: ?cache.Entry = if (existing) |p| p.owned.entry else if (self.entry) |e| e.entry else null;
        const base_fin = if (base) |b| cache.finishedBy(b.finished, now) else null;
        const base_days_7 = if (existing) |p| p.available.days_7 else base_fin != null;
        const base_month = if (existing) |p| p.available.month else base_fin != null;
        var incoming = fetched;
        var inc_fin = cache.finishedBy(incoming.finished, now);
        if (base_month and base_fin != null and inc_fin != null and base_fin.?.day == inc_fin.?.day and !available.month) {
            incoming.finished = null;
            inc_fin = null;
        }
        const merged = cache.merge(base orelse .{}, incoming, now);
        const owned = cache.own(self.gpa, job.identity, merged) catch return;
        if (self.partial) |*p| p.owned.deinit();
        const took_incoming = inc_fin != null and (base_fin == null or inc_fin.?.day >= base_fin.?.day);
        self.partial = .{
            .identity = job.identity,
            .owned = owned,
            .available = if (took_incoming)
                available
            else if (base_fin != null)
                .{ .days_7 = base_days_7, .month = base_month }
            else
                .{ .days_7 = false, .month = false },
        };
        self.failure = null;
        self.adoptRenewedBearerLocked(job);
        self.bump();
    }

    /// Later fetches send the token a refused fetch renewed to, unless the
    /// session took a fresher one from tx while the fetch ran.
    fn adoptRenewedBearerLocked(self: *Dashboard, job: *const Job) void {
        const rejected = job.rejected orelse return;
        const s = if (self.session) |*session| session else return;
        if (!std.mem.eql(u8, s.bearer, rejected)) return;
        const bearer = self.gpa.dupe(u8, job.bearer) catch return;
        std.crypto.secureZero(u8, s.bearer);
        self.gpa.free(s.bearer);
        s.bearer = bearer;
    }
};

const Partial = struct {
    identity: cache.Identity,
    owned: cache.Owned,
    available: view.Availability,
};

const Outcome = union(enum) {
    stored: cache.Owned,
    failed: Failure,
    cancelled,
};

const Job = struct {
    identity: cache.Identity,
    scope: Scope,
    bearer: []u8,
    team: ?[]u8,
    account_id: ?[]u8,
    plan: policy.Plan,
    started_ms: i64,
    /// The token the provider refused, once `bearer` holds its renewal.
    rejected: ?[]u8 = null,

    fn init(gpa: Allocator, s: Session, plan: policy.Plan, now: i64) !Job {
        const bearer = try gpa.dupe(u8, s.bearer);
        errdefer gpa.free(bearer);
        const team = if (s.team) |t| try gpa.dupe(u8, t) else null;
        errdefer if (team) |t| gpa.free(t);
        return .{
            .identity = s.identity,
            .scope = s.scope,
            .bearer = bearer,
            .team = team,
            .account_id = if (s.account_id) |a| try gpa.dupe(u8, a) else null,
            .plan = plan,
            .started_ms = now,
        };
    }

    fn deinit(self: *Job, gpa: Allocator) void {
        std.crypto.secureZero(u8, self.bearer);
        gpa.free(self.bearer);
        if (self.rejected) |r| {
            std.crypto.secureZero(u8, r);
            gpa.free(r);
        }
        if (self.team) |t| gpa.free(t);
        if (self.account_id) |a| gpa.free(a);
    }

    /// Swaps in a newer token for the refused one: once, when the host has
    /// one. Returns whether the fetch can run again.
    fn renew(self: *Job, dashboard: *Dashboard) bool {
        if (self.rejected != null) return false;
        const renew_fn = dashboard.host.renew_fn orelse return false;
        if (dashboard.cancel.load(.acquire)) return false;
        const fresh = renew_fn(dashboard.host.ctx, dashboard.gpa, .{
            .scope = self.scope,
            .rejected = self.bearer,
            .team = self.team,
            .account_id = self.account_id,
        }) orelse return false;
        self.rejected = self.bearer;
        self.bearer = fresh;
        return true;
    }
};

fn runJob(dashboard: *Dashboard, job_value: Job) void {
    var job = job_value;
    defer job.deinit(dashboard.gpa);
    var outcome = fetchAll(dashboard, &job);
    // Another tx process may have renewed the sign-in since tx read it, and
    // the provider then refuses the old token: one more fetch with the new one.
    if (outcome == .failed and outcome.failed == .refused and job.renew(dashboard)) {
        outcome = fetchAll(dashboard, &job);
    }
    dashboard.finishJob(&job, outcome);
}

/// The failure that stopped a fetch, carried beside `error.Stop`.
const Run = struct {
    dashboard: *Dashboard,
    job: *const Job,
    stop: Outcome = .cancelled,
    parts: std.ArrayList(report.Rows) = .empty,
    codex_part: ?codex.Owned = null,
    profile_part: ?codex.ProfileOwned = null,
    breakdown_part: ?codex.BreakdownOwned = null,
    grok_part: ?grok.Owned = null,
    settings_part: ?grok.SettingsOwned = null,

    fn deinit(self: *Run) void {
        for (self.parts.items) |*p| p.deinit();
        self.parts.deinit(self.dashboard.gpa);
        if (self.codex_part) |*c| c.deinit();
        if (self.profile_part) |*p| p.deinit();
        if (self.breakdown_part) |*b| b.deinit();
        if (self.grok_part) |*g| g.deinit();
        if (self.settings_part) |*s| s.deinit();
    }

    fn fail(self: *Run, outcome: Outcome) error{Stop} {
        self.stop = outcome;
        return error.Stop;
    }

    /// For an extra part, such as the budget line, that stopped: a failure
    /// keeps the rest of the fetch, but a cancel stops the whole fetch, which
    /// then stores nothing.
    fn keepGoingUnlessCancelled(self: *Run) error{Stop}!void {
        if (self.stop == .cancelled) return error.Stop;
    }
};

fn fetchAll(dashboard: *Dashboard, job: *const Job) Outcome {
    var run: Run = .{ .dashboard = dashboard, .job = job };
    defer run.deinit();
    const fetched = collect(&run) catch return run.stop;
    // A cancel that came after the last request still stores nothing, as
    // `deinit` and `waitForFetchUnless` expect.
    if (dashboard.cancel.load(.acquire)) return .cancelled;

    const now = dashboard.host.now_fn(dashboard.host.ctx);
    // What the dashboard holds now counts too: the plan may have skipped
    // parts it already had, and the file may hold less after it was unreadable.
    var latest = dashboard.ownedEntryFor(job.identity);
    defer if (latest) |*l| l.deinit();
    const held: ?cache.Entry = if (latest) |l| l.entry else null;
    var tx_dir = dashboard.openOrCreateTxDir() orelse return unsaved(dashboard, job, fetched, now, held);
    defer tx_dir.close(dashboard.io());
    const stored = cache.store(dashboard.gpa, dashboard.io(), tx_dir, job.identity, fetched, now, held) catch |err| switch (err) {
        // The fetch itself is unfit to keep.
        error.InvalidCache => return .{ .failed = .cache },
        else => return unsaved(dashboard, job, fetched, now, held),
    };
    return .{ .stored = stored };
}

fn publishProgress(run: *Run, fetched: cache.Entry, available: view.Availability) void {
    run.dashboard.publishPartial(run.job, fetched, available);
}

/// What a fetch shows when the cache cannot be written (a read-only or
/// misplaced `~/.tx/usage-cache`): the fetch merged with whatever can still
/// be read, or else with what the dashboard holds, kept in memory only.
fn unsaved(dashboard: *Dashboard, job: *const Job, fetched: cache.Entry, now: i64, held: ?cache.Entry) Outcome {
    var on_disk = dashboard.readCache(job.identity);
    defer if (on_disk) |*d| d.deinit();
    const base: cache.Entry = if (on_disk) |d| (if (held) |h| cache.merge(h, d.entry, now) else d.entry) else held orelse .{};
    const merged = cache.merge(base, fetched, now);
    const owned = cache.own(dashboard.gpa, job.identity, merged) catch return .{ .failed = .cache };
    return .{ .stored = owned };
}

fn collect(run: *Run) error{Stop}!cache.Entry {
    const job = run.job;
    if (job.scope == .codex) return .{ .codex = .{ .at_ms = job.started_ms, .value = try fetchCodex(run) } };
    if (job.scope == .grok) return .{ .grok = .{ .at_ms = job.started_ms, .value = try fetchGrok(run) } };
    var fetched: cache.Entry = .{
        .today = .{ .day = job.plan.day, .at_ms = job.started_ms, .models = try fetchRows(run, job.plan.todayRange()) },
    };
    if (job.plan.finished or job.plan.budget) publishProgress(run, fetched, .{ .days_7 = false, .month = false });
    if (job.plan.finished) {
        const week_rows = try fetchRows(run, job.plan.weekRange());
        const month_range = job.plan.monthRange();
        fetched.finished = .{
            .day = job.plan.day,
            .at_ms = job.started_ms,
            .days_7 = week_rows,
            .month = &.{},
        };
        if (month_range != null or job.plan.budget) publishProgress(run, fetched, .{ .days_7 = true, .month = month_range == null });
        if (month_range) |range| {
            fetched.finished = .{
                .day = job.plan.day,
                .at_ms = job.started_ms,
                .days_7 = week_rows,
                .month = try fetchRows(run, range),
            };
            if (job.plan.budget) publishProgress(run, fetched, .{ .days_7 = true, .month = true });
        }
    }
    if (job.plan.budget) {
        // The budget line is extra: a failure here keeps the usage numbers.
        if (fetchBudget(run)) |budget| {
            if (budget) |value| fetched.budget = .{ .at_ms = job.started_ms, .value = value };
        } else |_| try run.keepGoingUnlessCancelled();
    }
    return fetched;
}

fn fetchRows(run: *Run, range: [2]i64) error{Stop}![]const report.ModelRow {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    var path_buf: [256]u8 = undefined;
    const path = report.reportPath(&path_buf, job.scope, range[0], range[1]) catch return run.fail(.{ .failed = .bad_response });
    const body = try get(run, .{
        .service = .gateway,
        .path = path,
        .bearer = job.bearer,
        .team = if (job.scope == .member) job.team else null,
    });
    defer gpa.free(body);
    var rows = report.parseModelRows(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.parts.append(gpa, rows) catch {
        rows.deinit();
        return run.fail(.{ .failed = .bad_response });
    };
    return rows.models;
}

/// A ChatGPT plan's limits, then its token activity and its usage by model
/// and surface. Borrows from `run`.
fn fetchCodex(run: *Run) error{Stop}!codex.Usage {
    const job = run.job;
    const dashboard = run.dashboard;
    const body = try get(run, .{
        .service = .chatgpt,
        .path = codex.path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer dashboard.gpa.free(body);
    const owned = codex.parse(dashboard.gpa, body, dashboard.host.now_fn(dashboard.host.ctx)) catch return run.fail(.{ .failed = .bad_response });
    run.codex_part = owned;
    var value = owned.usage;
    publishProgress(run, .{ .codex = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    // The activity and breakdown are extra: a failure keeps the limits, and
    // the cache keeps what it already has.
    if (fetchProfile(run)) |profile| {
        value.profile = profile;
        publishProgress(run, .{ .codex = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    } else |_| try run.keepGoingUnlessCancelled();
    if (fetchBreakdown(run)) |breakdown| value.breakdown = breakdown else |_| try run.keepGoingUnlessCancelled();
    return value;
}

/// From the earlier of the month's first day and six days ago, so one
/// request covers today, 7d and the month.
fn fetchBreakdown(run: *Run) error{Stop}!codex.Breakdown {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const today = report.utcDay(job.started_ms);
    var path_buf: [160]u8 = undefined;
    const path = codex.breakdownPath(&path_buf, @min(report.monthStart(today), today - 6)) catch return run.fail(.{ .failed = .bad_response });
    const body = try get(run, .{
        .service = .chatgpt,
        .path = path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer gpa.free(body);
    const owned = codex.parseBreakdown(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.breakdown_part = owned;
    return owned.breakdown;
}

fn fetchProfile(run: *Run) error{Stop}!codex.Profile {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .chatgpt,
        .path = codex.profile_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer gpa.free(body);
    const owned = codex.parseProfile(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.profile_part = owned;
    return owned.profile;
}

/// A Grok plan's billing, then its settings for the plan's name. Borrows
/// from `run`.
fn fetchGrok(run: *Run) error{Stop}!grok.Usage {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .grok,
        .path = grok.billing_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer gpa.free(body);
    const owned = grok.parseBilling(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.grok_part = owned;
    var value = owned.usage;
    publishProgress(run, .{ .grok = .{ .at_ms = job.started_ms, .value = value } }, .{ .days_7 = false, .month = false });
    // The plan's name is extra: a failure keeps the billing, and the cache
    // keeps the name it already has.
    if (fetchGrokSettings(run)) |settings| value.settings = settings else |_| try run.keepGoingUnlessCancelled();
    return value;
}

fn fetchGrokSettings(run: *Run) error{Stop}!grok.Settings {
    const job = run.job;
    const gpa = run.dashboard.gpa;
    const body = try get(run, .{
        .service = .grok,
        .path = grok.settings_path,
        .bearer = job.bearer,
        .team = null,
        .account_id = job.account_id,
    });
    defer gpa.free(body);
    const owned = grok.parseSettings(gpa, body) catch return run.fail(.{ .failed = .bad_response });
    run.settings_part = owned;
    return owned.settings;
}

fn fetchBudget(run: *Run) error{Stop}!?report.Budget {
    const job = run.job;
    const team = job.team orelse return null;
    var path_buf: [256]u8 = undefined;
    const path = report.budgetPath(&path_buf, team, job.plan.day) catch return null;
    const body = try get(run, .{ .service = .vercel_api, .path = path, .bearer = job.bearer, .team = null });
    defer run.dashboard.gpa.free(body);
    return report.parseBudget(run.dashboard.gpa, body) catch run.fail(.{ .failed = .bad_response });
}

/// One GET; returns the body of a 200, or stops with the failure it maps to.
fn get(run: *Run, request: Request) error{Stop}![]u8 {
    const dashboard = run.dashboard;
    const response = dashboard.host.fetch_fn(dashboard.host.ctx, dashboard.gpa, request, &dashboard.cancel) catch |err| return run.fail(switch (err) {
        error.Cancelled => .cancelled,
        error.BadResponse => .{ .failed = .bad_response },
        error.Unavailable, error.OutOfMemory => .{ .failed = .network },
    });
    if (response.status == 200) return response.body;
    dashboard.gpa.free(response.body);
    return run.fail(.{ .failed = statusFailure(response.status) });
}

fn statusFailure(status: u16) Failure {
    return switch (status) {
        401, 403 => .refused,
        402, 404 => .not_available,
        429 => .rate_limited,
        else => if (status >= 500) .server else .bad_response,
    };
}

// ---------------------------------------------------------------------------
// Dashboard tests

const testing = std.testing;

const FakeGateway = struct {
    mutex: Io.Mutex = .init,
    now_ms: i64 = 20737 * std.time.ms_per_day + 3 * std.time.ms_per_hour,
    status: u16 = 200,
    /// For `wham/profiles/me` only.
    profile_status: u16 = 200,
    /// For Grok's `/settings` only.
    settings_status: u16 = 200,
    paths: [16][160]u8 = undefined,
    path_lens: [16]usize = undefined,
    teams: [16]bool = undefined,
    accounts: [16]bool = undefined,
    count: usize = 0,
    /// While set, every request waits, so a test can keep a fetch in flight.
    held: std.atomic.Value(bool) = .init(false),
    /// When set, every request waits until the dashboard cancels it, as a
    /// provider that never answers does.
    held_until_cancel: bool = false,
    /// Ends a `held_until_cancel` wait with no cancel, so a test that finds
    /// none can still join the fetch.
    escape: std.atomic.Value(bool) = .init(false),
    /// Requests whose path contains `cancel_match` signal `slow_entered` and
    /// wait until the dashboard cancels them.
    cancel_match: ?[]const u8 = null,
    /// While set, requests whose path contains `slow_match` signal `slow_entered`
    /// and wait until `slow_release` is set.
    slow_match: ?[]const u8 = null,
    slow_entered: std.atomic.Value(bool) = .init(false),
    slow_release: std.atomic.Value(bool) = .init(true),
    /// Status returned for requests whose path contains `fail_match`.
    fail_match: ?[]const u8 = null,
    fail_status: u16 = 500,
    /// When set, every request first redraws and ticks this dashboard, as the
    /// WebAssembly terminal's pulse does while a request waits.
    reenter: ?*Dashboard = null,
    reentries: usize = 0,
    /// A token the provider refuses with 401, as after another tx process
    /// renewed the sign-in.
    refused_bearer: ?[]const u8 = null,
    refusals: usize = 0,
    /// What `renew_fn` offers for the refused token; null offers nothing.
    renewed_bearer: ?[]const u8 = null,
    renewals: usize = 0,
    /// When set, every request fails with this error, as the host's send does.
    fail_with: ?FetchError = null,
    /// Optional override for `/v1/report` response bodies in tests.
    gateway_body_fn: ?*const fn ([]const u8) []const u8 = null,

    const today_body = "{\"results\":[{\"model\":\"anthropic/claude-opus-5.5\",\"request_count\":10,\"input_tokens\":5,\"total_cost\":2.5}]}";
    const window_body = "{\"results\":[{\"model\":\"anthropic/claude-opus-5.5\",\"request_count\":90,\"total_cost\":40},{\"model\":\"openai/gpt-5.6-luna\",\"request_count\":7,\"total_cost\":0.5}]}";
    const budget_body = "{\"users\":[{\"budget\":{\"limitAmount\":31600,\"currentSpend\":6596.55,\"refreshPeriod\":\"monthly\"}}]}";
    const codex_body = "{\"plan_type\":\"plus\",\"rate_limit\":{\"allowed\":true,\"limit_reached\":false,\"primary_window\":{\"used_percent\":42,\"limit_window_seconds\":18000,\"reset_after_seconds\":600,\"reset_at\":null}},\"credits\":{\"has_credits\":false,\"unlimited\":false,\"balance\":null}}";

    const profile_body = "{\"profile\":{\"display_name\":\"samdoe\"},\"stats\":{\"lifetime_tokens\":1000," ++
        "\"daily_usage_buckets\":[{\"start_date\":\"2026-10-11\",\"tokens\":40},{\"start_date\":\"2026-10-06\",\"tokens\":2}]," ++
        "\"top_invocations\":[{\"type\":\"skill\",\"skill_name\":\"tx-review\",\"usage_count\":3}]}," ++
        "\"metadata\":{\"stats_as_of\":\"2026-10-11\"}}";
    const breakdown_body = "{\"data\":[" ++
        "{\"date\":\"2026-10-05\",\"product_surface_usage_values\":{\"desktop_app\":4},\"models\":[{\"model\":\"gpt-6-astra\",\"speed\":\"fast\",\"credits\":4}]}," ++
        "{\"date\":\"2026-10-11\",\"product_surface_usage_values\":{\"cli\":4},\"models\":[{\"model\":\"gpt-6.1-sol\",\"speed\":\"fast\",\"credits\":3},{\"model\":\"gpt-6.1-sol\",\"speed\":\"standard\",\"credits\":1}]}]," ++
        "\"units\":\"percent\",\"group_by\":\"day\"}";

    const grok_billing_body = "{\"config\":{\"creditUsagePercent\":42.5,\"currentPeriod\":{\"type\":\"USAGE_PERIOD_TYPE_WEEKLY\",\"end\":\"2026-10-15T00:00:00Z\"}," ++
        "\"productUsage\":[{\"product\":\"PRODUCT_GROK_BUILD\",\"usagePercent\":61.2}],\"prepaidBalance\":{\"val\":1250},\"onDemandCap\":{\"val\":10000},\"onDemandUsed\":{}}}";
    const grok_settings_body = "{\"subscription_tier_display\":\"SuperGrok\",\"on_demand_enabled\":true}";

    fn host(self: *FakeGateway, home: []const u8) Host {
        return .{ .ctx = self, .fetch_fn = fetch, .now_fn = now, .io_fn = testIo, .home = home, .renew_fn = renew };
    }

    fn renew(ctx: ?*anyopaque, alloc: Allocator, renewal: Renewal) ?[]u8 {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        self.renewals += 1;
        const refused = self.refused_bearer orelse return null;
        std.debug.assert(std.mem.eql(u8, renewal.rejected, refused));
        const renewed = self.renewed_bearer orelse return null;
        return alloc.dupe(u8, renewed) catch null;
    }

    fn now(ctx: ?*anyopaque) i64 {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        return self.now_ms;
    }

    fn testIo(_: ?*anyopaque) Io {
        return testing.io;
    }

    fn fetch(ctx: ?*anyopaque, alloc: Allocator, request: Request, cancel: *std.atomic.Value(bool)) FetchError!Response {
        const self: *FakeGateway = @ptrCast(@alignCast(ctx.?));
        if (self.held_until_cancel) {
            while (!cancel.load(.acquire) and !self.escape.load(.acquire)) std.atomic.spinLoopHint();
            return error.Cancelled;
        }
        if (self.cancel_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            self.slow_entered.store(true, .release);
            while (!cancel.load(.acquire)) std.atomic.spinLoopHint();
            return error.Cancelled;
        };
        if (self.reenter) |dashboard| {
            var redraw = try dashboard.snapshot(alloc);
            redraw.deinit();
            dashboard.tick();
            self.reentries += 1;
        }
        while (self.held.load(.acquire)) std.atomic.spinLoopHint();
        if (self.slow_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            self.slow_entered.store(true, .release);
            while (!self.slow_release.load(.acquire)) std.atomic.spinLoopHint();
        };
        self.mutex.lockUncancelable(testing.io);
        defer self.mutex.unlock(testing.io);
        if (self.fail_with) |err| return err;
        const i = self.count;
        self.count += 1;
        @memcpy(self.paths[i][0..request.path.len], request.path);
        self.path_lens[i] = request.path.len;
        self.teams[i] = request.team != null;
        self.accounts[i] = request.account_id != null;
        if (self.fail_match) |needle| if (std.mem.find(u8, request.path, needle) != null) {
            return .{ .status = self.fail_status, .body = try alloc.dupe(u8, "{}") };
        };
        if (self.refused_bearer) |refused| if (std.mem.eql(u8, request.bearer, refused)) {
            self.refusals += 1;
            return .{ .status = 401, .body = try alloc.dupe(u8, "{}") };
        };
        if (std.mem.eql(u8, request.path, codex.profile_path))
            return .{ .status = self.profile_status, .body = try alloc.dupe(u8, profile_body) };
        if (std.mem.startsWith(u8, request.path, codex.breakdown_path))
            return .{ .status = 200, .body = try alloc.dupe(u8, breakdown_body) };
        if (request.service == .grok) return if (std.mem.eql(u8, request.path, grok.settings_path))
            .{ .status = self.settings_status, .body = try alloc.dupe(u8, grok_settings_body) }
        else
            .{ .status = self.status, .body = try alloc.dupe(u8, grok_billing_body) };
        const body = if (request.service == .chatgpt)
            codex_body
        else if (request.service == .vercel_api)
            budget_body
        else if (self.gateway_body_fn) |f|
            f(request.path)
        else if (std.mem.find(u8, request.path, "start_date=2026-10-11") != null)
            today_body
        else
            window_body;
        return .{ .status = self.status, .body = try alloc.dupe(u8, body) };
    }

    fn path(self: *FakeGateway, i: usize) []const u8 {
        return self.paths[i][0..self.path_lens[i]];
    }
};

const member: Credential = .{ .scope = .member, .bearer = "vca_token", .team = "team_1", .subject = "acct_1", .label = "team-one (tx login)" };
