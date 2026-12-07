//! fx doctor's network and process checks, under one deadline.
//!
//! The provider catalog request runs as a `std.Io` task and writes only its
//! own slot, then sets `done` with release. Each MCP server is checked by its
//! own `fx mcp show NAME --json` child, so one process makes one connect, and
//! at most `serverCap()` of them run at a time; the rest wait in a queue that
//! `wait` starts from as slots free. In a repository, `gh repo view --json
//! url` runs as one more child, outside that cap. Each child runs in its own
//! process group. One `std.Io` task per child reads its pipe to the end,
//! reaps it, and then kills whatever the child left in its group.
//!
//! `wait` stops and joins all of it before it returns. At the deadline, or
//! when an ending signal arrives, it notes which probes finished in time,
//! cancels the catalog request and awaits it, kills every child still running
//! together with every process it started (also those in groups of their
//! own, such as the stdio servers an `fx mcp show` child starts), and joins
//! every waiter. The signal handler only records the signal; doctor's own
//! thread does the stopping and then ends by the signal. The caller reads
//! each result once, and a probe that finished after the deadline counts as
//! not finished (`tests/tla/doctor/Doctor.tla` NoTornReport,
//! NoChildAfterExit, NoTaskAfterReport, NoStartAfterSignalSeen, Reports).
//!
//! Probes are allocated with `std.heap.c_allocator` and left to the process
//! exit, which follows the report.
const std = @import("std");
const builtin = @import("builtin");
const model_catalog = @import("../gateway/model_catalog.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const credentials = @import("../auth/credentials.zig");
const model_provider = @import("../config/model_provider.zig");
const mcp_runtime = @import("../mcp_host/runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const process_tree = @import("../execution/process_tree.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const testing_pid = @import("../shared/testing_pid.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const doctor_runtime = @import("doctor_runtime.zig");
const child_status = @import("doctor_child_status.zig");

const Allocator = std.mem.Allocator;
const Check = doctor_runtime.Check;
const CheckStatus = doctor_runtime.CheckStatus;
const ServerResult = output_contracts.McpServerResult;
const ChildStatusReader = child_status.ChildStatusReader;
const appendCheck = doctor_runtime.appendCheckOwnedFix;
const appendStaticFix = doctor_runtime.appendCheckOwnedStaticFix;

const default_deadline_ms: i64 = 5_000;
const max_test_deadline_ms: i64 = 60_000;
/// After the deadline kills the children still running, how long their
/// waiters get to reap them before `wait` cancels the ones still blocked.
const reap_grace_ms: i64 = 1_000;
/// How long the stops of the checks still running get, all together, to
/// land before doctor looks at what each one started.
const stop_land_ms: i64 = 100;
/// How often `wait` looks at the done flags and the stop signal, and starts
/// queued MCP server checks.
const poll_ms: u64 = 5;
/// The fewest and the most MCP server checks that run at once.
const min_server_checks: usize = 4;
const max_server_checks: usize = 16;
/// The most of the limit a queued MCP server check must have left to start,
/// and the part of a shorter limit it needs instead (`checkShareMs`).
const max_check_share_ms: i64 = 1_000;
const check_share_divisor: i64 = 4;
/// gh's exit code for a command that needs a sign-in (`gh help exit-codes`).
const gh_auth_required: u8 = 4;

/// The one deadline for every probe. `FX_TEST_DOCTOR_DEADLINE_MS` shortens it
/// for tests; 0 ends it at once, so a test sees every check the limit cuts.
pub fn deadlineMs() i64 {
    return parseDeadlineMs(io_mod.getenv("FX_TEST_DOCTOR_DEADLINE_MS"));
}

fn parseDeadlineMs(raw: ?[]const u8) i64 {
    const value = std.fmt.parseInt(i64, raw orelse return default_deadline_ms, 10) catch return default_deadline_ms;
    if (value < 0 or value > max_test_deadline_ms) return default_deadline_ms;
    return value;
}

pub const CatalogOutcome = union(enum) {
    loaded: struct {
        has_model: bool,
        refused_key: bool,
        /// Why only the public list loaded; null when the provider answered
        /// for the credential.
        public_only: ?credentials.CatalogPublicOnlyReason,
    },
    failed: model_catalog.FailureCategory,
};

pub const CatalogProbe = struct {
    provider: gateway_provider.CliModelCatalogProvider,
    access: credentials.CatalogAccess,
    endpoint: []const u8,
    model: []const u8,
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Whether the request finished by the deadline, as `wait` saw it. A
    /// result that came later is dropped.
    in_time: bool = false,
    /// Why no task could run the request; the probe is then done at once.
    start_error: ?anyerror = null,
    outcome: CatalogOutcome = .{ .failed = .runtime },
    task: ?std.Io.Future(void) = null,

    fn run(self: *CatalogProbe) void {
        const result = self.provider.fetch(std.heap.c_allocator, .{
            .access = self.access,
            .endpoint = self.endpoint,
            .cancel_flag = &self.cancel,
        });
        self.outcome = switch (result) {
            .loaded => |loaded| .{ .loaded = .{
                .has_model = contains(loaded.ids.items, self.model),
                .refused_key = if (loaded.provenance.fallback_failure) |f| f.category == .authentication else false,
                .public_only = loaded.provenance.access.public_only_reason,
            } },
            .failure => |failed| .{ .failed = failed.failure.category },
        };
        self.done.store(true, .release);
    }

    /// Starts the request as a `std.Io` task, which `wait` awaits or
    /// cancels. `self` and everything it borrows must outlive `wait`.
    pub fn start(self: *CatalogProbe) void {
        self.task = io_mod.getIo().concurrent(run, .{self}) catch |err| {
            debug_trace.logf("doctor", "provider check could not start err={s}", .{@errorName(err)});
            self.start_error = err;
            self.done.store(true, .release);
            return;
        };
    }

    /// At the deadline: notes whether the request finished in time, and if
    /// not, cancels it. Either way, joins its task.
    fn finish(self: *CatalogProbe, io: std.Io) void {
        self.in_time = self.done.load(.acquire);
        var task = self.task orelse return;
        self.task = null;
        if (self.in_time) return task.await(io);
        // The fetch polls the flag; the Io cancel also ends a read or a
        // connect that is blocked.
        self.cancel.store(true, .release);
        task.cancel(io);
        debug_trace.logf("doctor", "provider check did not finish by the deadline; its late result is dropped", .{});
    }
};

fn contains(ids: []const []u8, model: []const u8) bool {
    for (ids) |id| if (std.mem.eql(u8, id, model)) return true;
    return false;
}

/// One child process, in its own process group, whose exit doctor reads
/// after reaping it.
pub const ProcessProbe = struct {
    name: []const u8,
    /// What `spawn` runs. A queued check keeps it until a slot frees, and
    /// `spawn` drops it once it has tried the start, so `argv` may point
    /// into a frame that ends after the start.
    argv: []const []const u8 = &.{},
    child: std.process.Child = undefined,
    /// The child's entry in the process door's list, which `spawn` sets
    /// once it starts.
    slot: process_group.Slot = undefined,
    /// Taken at spawn, before the waiter can reap the child. It is also the
    /// id of the child's process group.
    pid: std.posix.pid_t = 0,
    spawn_error: ?anyerror = null,
    /// Never started, because too little of the limit was left to start
    /// it, the limit came while it waited for a slot, or a signal came first.
    not_started: bool = false,
    /// Never started for the first of those reasons, before the limit itself
    /// was reached.
    start_cutoff: bool = false,
    /// Killed at the deadline or at an ending signal, so it did not finish
    /// in time.
    stopped: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,
    /// Reads the child's stdout as it arrives. Null when doctor needs only
    /// the exit status, and then the child's stdout goes nowhere.
    status: ?*ChildStatusReader = null,
    /// The SIGSTOP `stopTrees` sent has landed. Doctor's own thread only.
    stop_landed: bool = false,
    /// When `spawn` started it, and, once `wait` has stopped it, how long it
    /// had run by then. Doctor's own thread only.
    started_at: i64 = 0,
    stopped_after_ms: i64 = 0,

    /// A check of `argv` that has not started. The caller adds it to the
    /// list `wait` stops before it spawns it.
    fn create(alloc: Allocator, name: []const u8, argv: []const []const u8, status: ?*ChildStatusReader) !*ProcessProbe {
        const probe = try alloc.create(ProcessProbe);
        probe.* = .{ .name = name, .argv = argv, .status = status };
        return probe;
    }

    /// Spawns `argv` in a new process group, with `environ_map` or doctor's
    /// own environment, then reads its stdout to the end and reaps it in a
    /// task of `waiters`. Its stderr, and its stdout when it has no status
    /// reader, go nowhere and are never read. A spawn that fails, or a child
    /// no task can wait for, is done at once with `spawn_error` set.
    fn spawn(self: *ProcessProbe, waiters: *std.Io.Group, environ_map: ?*const std.process.Environ.Map) void {
        // The start copies `argv`, and nothing reads it after.
        defer self.argv = &.{};
        // Before the first child exists, so a signal never ends doctor while
        // a child it started is left running.
        installStopHandler();
        debug_trace.logf("doctor", "starting check {s}", .{self.name});
        const io = io_mod.getIo();
        self.started_at = io_mod.milliTimestamp();
        const spawned = process_group.spawn(io, .{
            .argv = self.argv,
            .environ_map = environ_map,
            .stdin = .ignore,
            .stdout = if (self.status != null) .pipe else .ignore,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            self.spawn_error = err;
            self.done.store(true, .release);
            return;
        };
        self.child = spawned.child;
        self.slot = spawned.slot;
        self.pid = self.child.id.?;
        waiters.concurrent(io, waitForExit, .{self}) catch |err| {
            // Nothing would read or reap it, so it stops now.
            debug_trace.logf("doctor", "check {s} has no task to wait for it err={s}; killing it with what it started", .{ self.name, @errorName(err) });
            stopTrees(&.{self});
            process_group.release(self.slot);
            self.child.kill(io);
            self.spawn_error = err;
            self.done.store(true, .release);
        };
    }

    fn waitForExit(self: *ProcessProbe) void {
        const io = io_mod.getIo();
        if (self.child.stdout) |file| {
            var chunk: [4096]u8 = undefined;
            while (true) {
                const n = file.readStreaming(io, &.{&chunk}) catch |err| {
                    if (err == error.Canceled) debug_trace.logf("doctor", "check {s}: stopped reading its output, which a process outside its group held open", .{self.name});
                    break;
                };
                // A read into a buffer with room returns 0 only at the end.
                if (n == 0) break;
                if (self.status) |reader| reader.feed(chunk[0..n]);
            }
        }
        if (self.status) |reader| reader.end();
        // `wait` cancels this task only after it killed the child, so the
        // reap ends at once; it must not be cut short, or the child stays a
        // zombie.
        const protection = io.swapCancelProtection(.blocked);
        self.term = self.child.wait(io) catch null;
        _ = io.swapCancelProtection(protection);
        process_group.release(self.slot);
        // Whatever the child started in its group goes with it. The group id
        // stays taken while any member lives, so this reaches only them.
        std.posix.kill(-self.pid, .KILL) catch {};
        self.done.store(true, .release);
    }
};

/// Kills each check in `probes` that is still running, with everything it
/// started, in three steps over all of them: every check's group is
/// stopped, so none starts anything more; doctor waits, `stop_land_ms` in
/// all, until each stop has landed or the check has exited, since kill(2)
/// only queues a SIGSTOP and a check still running could start a server
/// after doctor looked; then each tree is walked and killed. Their waiters
/// then reap them.
fn stopTrees(probes: []const *ProcessProbe) void {
    for (probes) |p| if (!p.done.load(.acquire) and p.pid != 0) std.posix.kill(-p.pid, .STOP) catch {};
    const limit = io_mod.milliTimestamp() + stop_land_ms;
    while (true) {
        var waiting = false;
        for (probes) |p| {
            if (p.stop_landed or p.pid == 0) continue;
            // A check that has exited can start nothing, so it counts as stopped.
            if (p.done.load(.acquire) or (process_tree.processIsStopped(std.heap.c_allocator, p.pid) catch false)) {
                p.stop_landed = true;
            } else {
                waiting = true;
            }
        }
        if (!waiting or io_mod.milliTimestamp() >= limit) break;
        io_mod.sleep(std.time.ns_per_ms);
    }
    for (probes) |p| {
        if (p.done.load(.acquire) or p.pid == 0) continue;
        if (!p.stop_landed) debug_trace.logf("doctor", "check {s} did not stop within {d} ms; killing it with what it started anyway", .{ p.name, stop_land_ms });
        killTree(p.pid);
    }
}

/// Test builds only. The test "stopping a check that keeps starting processes
/// in groups of their own leaves none of them" sets it to run, with the pid of
/// the check, once `killTree` has listed what the check started and before it
/// stops them: the moment a stop path that left the check running loses what
/// the check starts next.
var test_after_listing: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The test "a process a check started whose stop lands
/// late leaves none of what it starts" sets it to run, with the pid of the
/// check, right after `killTree` has sent a stop to each process it found:
/// the moment a stop that has not landed yet lets a process start more.
var test_after_stop: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The same test sets it to run, with the pid of the check,
/// each time `killTree` has listed the check's tree again after a stop and
/// before it decides whether it has everything: the moment a stop path that
/// listed before its stops landed loses what a process starts next.
var test_after_relisting: if (builtin.is_test) ?*const fn (root: std.posix.pid_t) void else void = if (builtin.is_test) null else {};

/// Test builds only. The test "a process whose state cannot be read counts as
/// running until the stop wait ends" sets it to answer for
/// `process_tree.processIsStopped` in `waitForStops`.
var test_stop_probe: if (builtin.is_test) ?*const fn (pid: std.posix.pid_t) anyerror!bool else void = if (builtin.is_test) null else {};

/// The most times `killTree` stops what it found and looks again before it
/// kills what it has. Each look after the first finds only what a process
/// started before its stop landed, so a few are enough.
const max_stop_rounds: usize = 8;

/// Kills the process group of `pid`, which `stopTrees` has stopped, and
/// every process `pid` started outside it, such as the stdio MCP servers an
/// `fx mcp show` child starts in groups of their own, and their helper. A
/// group kill alone would leave a server the child had started but not yet
/// told its helper about. A child that started nothing is only killed. Any
/// other tree is stopped, looked at again until no process in it is new
/// (`stopUntilNoneNew`), and killed whole, and a process the kill skipped is
/// resumed (`process_tree.Tracker`). Only for a child not yet reaped, so its
/// id cannot have been reused.
fn killTree(pid: std.posix.pid_t) void {
    var tree = process_tree.Tracker.init(std.heap.c_allocator) catch return killGroup(pid);
    defer tree.deinit();
    tree.refresh(pid) catch |err| debug_trace.logf("doctor", "check {d}: could not list the processes it started err={s}", .{ pid, @errorName(err) });
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);
    const outside_group = tree.processes.items.len > 0;
    if (outside_group) _ = stopUntilNoneNew(&tree, pid);
    // The group goes first, so the pass below, which resumes what it
    // stopped and did not kill, cannot let the child run again.
    killGroup(pid);
    if (!outside_group) return;
    const outside = tree.signalOutsideProcessGroupChecked(.KILL, pid);
    if (outside.incomplete) debug_trace.logf("doctor", "check {d}: some processes it started outside its group could not be killed", .{pid});
}

fn killGroup(pid: std.posix.pid_t) void {
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
}

/// Stops every process `tree` lists, waits until each stop has landed, and
/// lists the tree of the check `pid` again, until a listing finds no process
/// it did not have (`process_tree.Tracker.stopUntilNoneNew`). A process the
/// check started outside its group, such as the MCP owner with the servers of
/// the other checks still to start, can start one more after a listing that
/// came before its stop landed. Each round waits at most `stop_land_ms`, as
/// `stopTrees` does, and after `max_stop_rounds` doctor kills what it has.
/// Says whether a listing found nothing new.
fn stopUntilNoneNew(tree: *process_tree.Tracker, pid: std.posix.pid_t) StopRounds {
    var subject_buf: [32]u8 = undefined;
    return tree.stopUntilNoneNew(pid, .{
        .trace_scope = "doctor",
        .subject = std.mem.print(&subject_buf, "check {d}", .{pid}) catch "check",
        .max_rounds = max_stop_rounds,
        .land_ms = stop_land_ms,
        .after_stop = if (builtin.is_test) test_after_stop else null,
        .after_relisting = if (builtin.is_test) test_after_relisting else null,
        .stop_probe = if (builtin.is_test) test_stop_probe else null,
    });
}

const StopRounds = process_tree.Tracker.StopRounds;

/// The signals that end doctor early. Each child is in its own group, so the
/// terminal's Ctrl-C reaches only doctor, which then stops the children.
const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
/// The first ending signal, or 0. The handler only records it. Doctor's own
/// thread looks at it after each child it starts and in `wait`, stops every
/// check, and then ends by it with the handler removed.
var stop_signal: std.atomic.Value(@typeInfo(std.posix.SIG).@"enum".tag_type) = .init(0);
var previous_actions: [ending_signals.len]std.posix.Sigaction = undefined;
var handles_ending_signals = false;

/// Only doctor's own thread calls this, before it starts a child.
fn installStopHandler() void {
    if (handles_ending_signals or builtin.is_test) return;
    handles_ending_signals = true;
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = recordStopSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    for (ending_signals, &previous_actions) |sig, *previous| {
        std.posix.sigaction(sig, &action, previous);
        // A signal doctor was started to ignore stays ignored.
        if (previous.handler.handler == std.posix.SIG.IGN) std.posix.sigaction(sig, previous, null);
    }
}

fn restoreSignalActions() void {
    if (!handles_ending_signals) return;
    handles_ending_signals = false;
    for (ending_signals, previous_actions) |sig, previous| std.posix.sigaction(sig, &previous, null);
}

/// Async-signal-safe: one atomic compare-and-swap, on whichever thread the
/// signal reached.
fn recordStopSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = stop_signal.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
}

/// Whether an ending signal reached doctor while its handler was in place.
pub fn stopRequested() bool {
    return stop_signal.load(.seq_cst) != 0;
}

/// Whether doctor stops its checks early: an ending signal came, or the
/// terminal hung up (`hung_up`, which doctor's stdout watch sets). A hang-up
/// stops the checks as a signal does (`tests/tla/doctor/Doctor.tla` Signal),
/// and doctor then exits quietly instead of by a signal.
fn stopping(hung_up: *const std.atomic.Value(bool)) bool {
    return stopRequested() or hung_up.load(.seq_cst);
}

/// The `hung_up` of a run whose terminal never hangs up, such as a test's.
const terminal_open: std.atomic.Value(bool) = .init(false);

/// Ends doctor by the signal `wait` returned, as the signal would have ended
/// it without doctor's handler, which `wait` has removed. Returns only when
/// what doctor found in place lets the process go on.
pub fn endBySignal(sig: std.posix.SIG) void {
    _ = std.c.raise(sig);
}

/// `fx mcp show` and the other `fx mcp` commands read a name that starts
/// with "-" as an option, and take no "--" before a name, so such a server
/// gets no child and no command in its fix.
fn readsAsOption(name: []const u8) bool {
    return name.len > 0 and name[0] == '-';
}

/// How many MCP server checks run at once on this machine (`serverCapFor`).
pub fn serverCap() usize {
    return serverCapFor(std.Thread.getCpuCount() catch min_server_checks);
}

/// One check for each of `cpus` CPUs, between `min_server_checks` and
/// `max_server_checks`, so many servers do not starve each other of the one
/// deadline.
fn serverCapFor(cpus: usize) usize {
    return std.math.clamp(cpus, min_server_checks, max_server_checks);
}

/// How much of a `limit_ms` limit must be left for a queued check to start:
/// `max_check_share_ms`, or a quarter (`check_share_divisor`) of a shorter
/// limit, so a short test limit still starts checks.
fn checkShareMs(limit_ms: i64) i64 {
    return @min(max_check_share_ms, @divTrunc(limit_ms, check_share_divisor));
}

/// Why checks still queued were never started: too little of the limit was
/// left to start one, the limit came while every slot was taken, an ending
/// signal came, or the terminal hung up.
const DropReason = enum { cutoff, limit, signal, hang_up };

/// The MCP server checks, one for each idle server in config order. At most
/// `cap` of them run at a time; the ones from `next` on wait for a slot.
pub const ServerChecks = struct {
    probes: []const *ProcessProbe = &.{},
    next: usize = 0,
    cap: usize = 1,
    /// The last moment a queued check may start: the deadline less the
    /// check's share of the limit (`checkShareMs`).
    last_start: i64 = std.math.maxInt(i64),
    /// Set when the terminal hung up (`stopping`).
    hung_up: *const std.atomic.Value(bool) = &terminal_open,

    /// Starts the queued checks in order while fewer than `cap` run. Before
    /// each start it looks, in this order, at `last_start`, past which it
    /// drops the rest, so a check the limit cuts has had at least its share
    /// of it; then at an ending signal or a hang-up, and the deadline.
    /// Doctor's own thread only.
    pub fn startMore(self: *ServerChecks, waiters: *std.Io.Group, deadline: i64) void {
        while (self.next < self.probes.len and self.running() < self.cap) {
            if (io_mod.milliTimestamp() >= self.last_start) return self.dropQueued(.cutoff);
            if (stopping(self.hung_up) or io_mod.milliTimestamp() >= deadline) return;
            self.probes[self.next].spawn(waiters, null);
            self.next += 1;
        }
    }

    /// The checks started that have not ended. A check holds its slot until
    /// its waiter has reaped it.
    fn running(self: *const ServerChecks) usize {
        var count: usize = 0;
        for (self.probes[0..self.next]) |p| {
            if (!p.done.load(.acquire)) count += 1;
        }
        return count;
    }

    /// The checks still queued are never started. Each gets a trace line
    /// that names it and says why.
    fn dropQueued(self: *ServerChecks, reason: DropReason) void {
        const why = switch (reason) {
            .cutoff => "too little of doctor's limit was left to start it",
            .limit => "doctor's limit came while it waited for a slot",
            .signal => "doctor got a signal first",
            .hang_up => "doctor's terminal hung up first",
        };
        for (self.probes[self.next..]) |p| {
            debug_trace.logf("doctor", "check {s} was never started, since {s}; dropping it", .{ p.name, why });
            p.start_cutoff = reason == .cutoff;
            p.not_started = true;
            p.done.store(true, .release);
        }
        self.next = self.probes.len;
    }
};

/// Queues one `fx mcp show NAME --json` check for each idle server, appends
/// each to `processes`, and starts the first ones up to `cap`, as
/// `ServerChecks.startMore` allows under `deadline`, which ends a limit of
/// `limit_ms`; `wait` starts the rest. An unapproved, rejected, or disabled
/// server is never idle, so it never gets a check. A queued check is in
/// `processes` before it can start, so `wait` always reaches it. No check
/// starts once `hung_up` is set.
pub fn startServerChildren(
    alloc: Allocator,
    waiters: *std.Io.Group,
    processes: *std.ArrayList(*ProcessProbe),
    statuses: []const mcp_runtime.Status,
    self_exe: []const u8,
    deadline: i64,
    limit_ms: i64,
    cap: usize,
    hung_up: *const std.atomic.Value(bool),
) !ServerChecks {
    const first = processes.items.len;
    for (statuses) |status| {
        if (status.state != .idle or readsAsOption(status.name)) continue;
        try processes.ensureUnusedCapacity(alloc, 1);
        const name = try alloc.dupe(u8, status.name);
        const argv = try alloc.dupe([]const u8, &.{ self_exe, "mcp", "show", name, "--json" });
        const reader = try alloc.create(ChildStatusReader);
        reader.init();
        processes.appendAssumeCapacity(try ProcessProbe.create(alloc, name, argv, reader));
    }
    // A copy, since gh's append may move the list.
    var servers: ServerChecks = .{
        .probes = try alloc.dupe(*ProcessProbe, processes.items[first..]),
        .cap = @max(1, cap),
        .last_start = deadline - checkShareMs(limit_ms),
        .hung_up = hung_up,
    };
    servers.startMore(waiters, deadline);
    return servers;
}

/// Starts `gh repo view --json url` in the workspace, which doctor runs in,
/// unless an ending signal or a hang-up came first (`stopping`), and appends
/// it to `processes`. gh
/// then reads the repository's remotes, the host, the active account,
/// `GH_HOST`, and `GH_REPO` itself, as it does for `fx pr` and `fx issue`.
/// It gets the environment those get, with prompts and the update check
/// turned off, so it never waits on a person or writes its update state.
pub fn startGh(alloc: Allocator, waiters: *std.Io.Group, processes: *std.ArrayList(*ProcessProbe), hung_up: *const std.atomic.Value(bool)) !?*ProcessProbe {
    if (stopping(hung_up)) {
        const why = if (stopRequested()) "doctor got a signal first" else "doctor's terminal hung up first";
        debug_trace.logf("doctor", "check gh was never started, since {s}", .{why});
        return null;
    }
    try processes.ensureUnusedCapacity(alloc, 1);
    const probe = try ProcessProbe.create(alloc, "gh", &.{ "gh", "repo", "view", "--json", "url" }, null);
    processes.appendAssumeCapacity(probe);
    var environ = io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            probe.spawn_error = err;
            probe.done.store(true, .release);
            return probe;
        },
    };
    defer environ.deinit();
    try environ.put("GH_PROMPT_DISABLED", "1");
    try environ.put("GH_NO_UPDATE_NOTIFIER", "1");
    probe.spawn(waiters, &environ);
    return probe;
}

fn allDone(catalog: ?*CatalogProbe, processes: []const *ProcessProbe) bool {
    if (catalog) |c| if (!c.done.load(.acquire)) return false;
    for (processes) |p| if (!p.done.load(.acquire)) return false;
    return true;
}

/// Waits until every probe is done, the deadline passes, an ending signal
/// arrives, or the terminal hangs up (`hung_up`), starting queued server
/// checks as slots free, then stops and
/// joins everything doctor started, so nothing runs after it returns. It
/// notes which probes finished in time, marks the checks still queued as
/// never started, cancels and awaits a catalog request still out, kills
/// every child still running with what it started, gives the waiters a
/// short grace to reap them, and then cancels and joins the waiters. It then
/// removes the signal handler and returns the signal that arrived, if one
/// did, for `endBySignal`.
pub fn wait(deadline: i64, catalog: ?*CatalogProbe, processes: []const *ProcessProbe, waiters: *std.Io.Group, servers: ?*ServerChecks, hung_up: *const std.atomic.Value(bool)) ?std.posix.SIG {
    const io = io_mod.getIo();
    while (true) {
        if (servers) |queue| queue.startMore(waiters, deadline);
        if (io_mod.milliTimestamp() >= deadline or allDone(catalog, processes) or stopping(hung_up)) break;
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    const reason: DropReason = if (stopRequested()) .signal else if (hung_up.load(.seq_cst)) .hang_up else .limit;
    if (servers) |queue| queue.dropQueued(reason);
    const why = switch (reason) {
        .signal => "before doctor got a signal",
        .hang_up => "before doctor's terminal hung up",
        .limit, .cutoff => "by the deadline",
    };
    if (catalog) |c| c.finish(io);
    const stopped_at = io_mod.milliTimestamp();
    for (processes) |p| if (!p.done.load(.acquire) and p.pid != 0) {
        debug_trace.logf("doctor", "check {s} did not finish {s}; killing it with what it started and dropping its late result", .{ p.name, why });
        p.stopped_after_ms = stopped_at - p.started_at;
        p.stopped.store(true, .release);
    };
    stopTrees(processes);
    const reap_deadline = io_mod.milliTimestamp() + reap_grace_ms;
    while (io_mod.milliTimestamp() < reap_deadline and !allDone(null, processes)) {
        io_mod.sleep(poll_ms * std.time.ns_per_ms);
    }
    for (processes) |p| if (!p.done.load(.acquire)) {
        debug_trace.logf("doctor", "check {s} was not reaped within the grace; cancelling its waiter", .{p.name});
    };
    waiters.cancel(io);
    // A signal from here on takes the action doctor found in place.
    restoreSignalActions();
    const raw = stop_signal.load(.seq_cst);
    if (raw == 0) return null;
    return @fromBackingInt(raw);
}

/// The network checks doctor waits on, for its wait notice.
pub const Waiting = struct {
    /// The provider whose model list doctor asked for, if it asked.
    provider: ?model_provider.ProviderId = null,
    /// The MCP server checks started or queued.
    mcp_servers: usize = 0,
    gh: enum { not_checked, checking } = .not_checked,
};

/// The line doctor writes to a terminal's stderr while it waits on the
/// network checks it started, such as `checking AI Gateway, 3 MCP servers,
/// and gh (up to 5 s)...`, or null when it started none. The caller owns it.
pub fn waitNotice(alloc: Allocator, waiting: Waiting, deadline_ms: i64) Allocator.Error!?[]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    var server_text: ?[]u8 = null;
    defer if (server_text) |text| alloc.free(text);
    if (waiting.provider) |id| try parts.append(alloc, providerLabel(id));
    if (waiting.mcp_servers > 0) {
        server_text = try fmt_rt.allocPrint(alloc, "{d} MCP server{s}", .{ waiting.mcp_servers, if (waiting.mcp_servers == 1) "" else "s" });
        try parts.append(alloc, server_text.?);
    }
    if (waiting.gh == .checking) try parts.append(alloc, "gh");
    const limit = seconds(deadline_ms);
    const p = parts.items;
    return switch (p.len) {
        0 => null,
        1 => try fmt_rt.allocPrint(alloc, "checking {s} (up to {d} s)...\n", .{ p[0], limit }),
        2 => try fmt_rt.allocPrint(alloc, "checking {s} and {s} (up to {d} s)...\n", .{ p[0], p[1], limit }),
        else => try fmt_rt.allocPrint(alloc, "checking {s}, {s}, and {s} (up to {d} s)...\n", .{ p[0], p[1], p[2], limit }),
    };
}

fn providerLabel(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => "AI Gateway",
        .codex => "ChatGPT",
        .grok => "Grok",
        .google => "Google",
        .configured => "the configured provider",
    };
}

/// The provider and model checks from the catalog slot, read after `wait`:
/// a request that had not finished by the deadline is a provider that could
/// not be reached. The credential counts as accepted only when the provider
/// answered for it; a public list says nothing about it.
pub fn catalogChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    probe: *const CatalogProbe,
    provider: model_provider.ProviderId,
    deadline_ms: i64,
) !void {
    const label = providerLabel(provider);
    const login = doctor_runtime.loginCommand(provider);
    if (probe.start_error) |err| {
        try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "fx could not start the check of {s} ({s})", .{ label, @errorName(err) }), "run fx doctor again");
        return;
    }
    if (!probe.in_time) {
        try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "could not reach {s} in {d} s", .{ label, seconds(deadline_ms) }), "check the network connection, then run fx doctor again");
        return;
    }
    switch (probe.outcome) {
        .failed => |category| switch (category) {
            .authentication => try appendStaticFix(checks, alloc, "auth", .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login),
            .rate_limited => try appendStaticFix(checks, alloc, "provider", .warn, try fmt_rt.allocPrint(alloc, "{s} rate-limited the check, so the credential is not confirmed", .{label}), "run fx doctor again in a minute"),
            .malformed_response => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "{s} sent a model list fx cannot read", .{label}), "run fx doctor again later"),
            .resource_exhausted => try appendStaticFix(checks, alloc, "provider", .fail, try alloc.dupe(u8, "fx ran out of memory reading the model list"), "close other programs, then run fx doctor again"),
            // The provider answered, but with an error status.
            .gateway_unavailable, .http_status => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "{s} answered the check with an error", .{label}), "run fx doctor again later"),
            .cancellation, .transport, .runtime => try appendStaticFix(checks, alloc, "provider", .fail, try fmt_rt.allocPrint(alloc, "could not reach {s}", .{label}), "check the network connection, then run fx doctor again"),
        },
        .loaded => |loaded| {
            if (loaded.refused_key) {
                try appendStaticFix(checks, alloc, "auth", .fail, try fmt_rt.allocPrint(alloc, "{s} refused the credential", .{label}), login);
            } else if (loaded.public_only) |reason| {
                const fix = if (reason == .fx_login_team_required) "fx teams" else login;
                try appendStaticFix(checks, alloc, "auth", .warn, try fmt_rt.allocPrint(alloc, "{s} sent only its public model list, so the credential is not confirmed", .{label}), fix);
            } else {
                try appendCheck(checks, alloc, "auth", .ok, try fmt_rt.allocPrint(alloc, "{s} accepted the credential", .{label}), null);
            }
            if (loaded.has_model) {
                try appendCheck(checks, alloc, "model", .ok, try fmt_rt.allocPrint(alloc, "{s} is available", .{probe.model}), null);
            } else if (loaded.public_only != null) {
                try appendStaticFix(checks, alloc, "model", .warn, try fmt_rt.allocPrint(alloc, "{s} is not in the models fx can see", .{probe.model}), "fx models");
            } else {
                try appendStaticFix(checks, alloc, "model", .fail, try fmt_rt.allocPrint(alloc, "{s} is not an available model", .{probe.model}), "fx models");
            }
        },
    }
}

fn seconds(ms: i64) i64 {
    return @max(1, @divCeil(ms, 1000));
}

/// One line for each MCP server checked by a child, read after `wait`, and
/// what doctor found for each in `results`.
pub fn serverChildChecks(
    checks: *std.ArrayList(Check),
    results: *std.ArrayList(ServerResult),
    alloc: Allocator,
    children: []const *ProcessProbe,
    deadline_ms: i64,
) !void {
    for (children) |c| {
        try results.ensureUnusedCapacity(alloc, 1);
        const found = try serverChildCheck(checks, alloc, c, deadline_ms);
        results.appendAssumeCapacity(.{ .name = c.name, .connection = found.connection, .authentication = found.authentication });
    }
}

const Found = struct {
    connection: ServerResult.Connection,
    authentication: ServerResult.Authentication = .not_checked,
};

/// `fx mcp VERB NAME` with NAME quoted for a shell, so a name from a config
/// file is always one argument and never a command of its own. The caller
/// owns it.
fn mcpCommand(alloc: Allocator, verb: []const u8, name: []const u8) Allocator.Error![]u8 {
    const quoted = try command_lex.quoteWord(alloc, name);
    defer alloc.free(quoted);
    return fmt_rt.allocPrint(alloc, "fx mcp {s} {s}", .{ verb, quoted });
}

/// Appends a check whose fix is `fx mcp VERB NAME`. It takes `detail` and frees it when the fix cannot be made, which
/// `appendCheck` could not do for a detail it never received.
fn appendMcpCheck(checks: *std.ArrayList(Check), alloc: Allocator, status: CheckStatus, detail: []u8, verb: []const u8, name: []const u8) !void {
    const fix = mcpCommand(alloc, verb, name) catch |err| {
        alloc.free(detail);
        return err;
    };
    try appendCheck(checks, alloc, "mcp", status, detail, fix);
}

fn serverChildCheck(checks: *std.ArrayList(Check), alloc: Allocator, c: *const ProcessProbe, deadline_ms: i64) !Found {
    const failed: Found = .{ .connection = .failed };
    const timed_out: Found = .{ .connection = .timed_out };
    if (c.not_started) {
        const detail = if (c.start_cutoff)
            try fmt_rt.allocPrint(alloc, "{s} was not checked: too little of doctor's {d} s limit was left to start it", .{ c.name, seconds(deadline_ms) })
        else
            try fmt_rt.allocPrint(alloc, "{s} was not checked: doctor reached its {d} s limit before it could start the check", .{ c.name, seconds(deadline_ms) });
        try appendMcpCheck(checks, alloc, .fail, detail, "show", c.name);
        return timed_out;
    }
    if (c.stopped.load(.acquire)) {
        // Its own time, which a check started late in the limit had less of.
        const tenths = @divTrunc(c.stopped_after_ms + 50, 100);
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not answer in {d}.{d} s, when doctor's {d} s limit ended", .{ c.name, @divTrunc(tenths, 10), @mod(tenths, 10), seconds(deadline_ms) }), "show", c.name);
        return timed_out;
    }
    if (c.spawn_error) |err| {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} could not be checked: fx could not start a check ({s})", .{ c.name, @errorName(err) }), "show", c.name);
        return failed;
    }
    const term = c.term orelse {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} could not be checked: fx lost its check", .{c.name}), "show", c.name);
        return failed;
    };
    if (term != .exited) {
        try appendMcpCheck(checks, alloc, .fail, try alloc.print("{s}: fx crashed while checking it ({f})", .{ c.name, term }), "show", c.name);
        return failed;
    }
    const parsed = c.status.?.result() catch {
        try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s}: fx could not read its check", .{c.name}), "show", c.name);
        return failed;
    };
    const word = std.meta.stringToEnum(ChildWord, parsed.status) orelse return wordFailure(checks, alloc, c.name, parsed.status, parsed.err);
    switch (word) {
        .ready => {
            try appendCheck(checks, alloc, "mcp", .ok, try fmt_rt.allocPrint(alloc, "{s} ready, {d} tool{s}", .{ c.name, parsed.tools, if (parsed.tools == 1) "" else "s" }), null);
            return .{ .connection = .ready, .authentication = .ok };
        },
        .needs_login => {
            try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} needs sign-in", .{c.name}), "login", c.name);
            return .{ .connection = .failed, .authentication = .needs_login };
        },
        .connecting, .retrying, .not_started => {
            try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} did not start", .{c.name}), "show", c.name);
            return failed;
        },
        // Not connected yet, with a login saved: an idle server whose sign-in is in order gets no line (`statusLine`).
        .saved_login => return .{ .connection = .not_checked },
        .failed => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
        // Doctor starts a check only for an idle server, so these mean the config changed after doctor read it.
        .disabled, .waiting_for_approval, .rejected, .not_supported, .missing_env, .invalid_env => return wordFailure(checks, alloc, c.name, parsed.status, parsed.err),
    }
}

/// The `status` words `fx mcp show NAME --json` writes: `statusToken` in `src/core/mcp_host/verbs.zig`, which a test here walks.
const ChildWord = enum {
    ready,
    needs_login,
    connecting,
    retrying,
    not_started,
    saved_login,
    failed,
    disabled,
    waiting_for_approval,
    rejected,
    not_supported,
    missing_env,
    invalid_env,
};

/// A failed line in the child's own word and error, for a status that has no finding of its own.
fn wordFailure(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, word: []const u8, err: ?[]const u8) !Found {
    try appendMcpCheck(checks, alloc, .fail, try fmt_rt.allocPrint(alloc, "{s} {s}: {s}", .{ name, word, err orelse "no detail" }), "show", name);
    return .{ .connection = .failed };
}

/// Lines for servers that get no child, as the doctor process's own runtime
/// reads them without starting any.
pub fn serverStatusChecks(checks: *std.ArrayList(Check), alloc: Allocator, statuses: []const mcp_runtime.Status) !void {
    for (statuses) |s| {
        const status, const detail = (try statusLine(alloc, s)) orelse continue;
        const fix = statusFix(alloc, s) catch |err| {
            alloc.free(detail);
            return err;
        };
        try appendCheck(checks, alloc, "mcp", status, detail, fix);
    }
}

/// The status and detail of a server that gets no child, or null when it
/// gets one or needs no line. The caller owns the detail.
fn statusLine(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error!?struct { CheckStatus, []u8 } {
    return switch (s.state) {
        .idle => if (readsAsOption(s.name)) .{ .warn, try fmt_rt.allocPrint(alloc, "{s} was not checked: fx mcp show reads a name that starts with \"-\" as an option", .{s.name}) } else null,
        .waiting_for_approval => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} is waiting for approval", .{s.name}) },
        .missing_env, .invalid_env => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} needs {s}", .{ s.name, s.missing orelse "an environment variable" }) },
        .unsupported => .{ .warn, try fmt_rt.allocPrint(alloc, "{s} uses a transport fx does not support", .{s.name}) },
        .failed => .{ .fail, try fmt_rt.allocPrint(alloc, "{s} failed: {s}", .{ s.name, s.last_error orelse "no detail" }) },
        .connecting, .ready, .retrying, .rejected, .disabled => null,
    };
}

/// The fix on a server's status line. Every `fx mcp` command reads a name
/// that starts with "-" as an option and takes no "--" before it, so such a
/// server, whatever its state, can only be renamed in the file it comes
/// from; that is decided before the state is. The caller owns it.
fn statusFix(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    if (readsAsOption(s.name)) {
        const file = try configFile(alloc, s);
        defer alloc.free(file);
        return fmt_rt.allocPrint(alloc, "rename the server in {s} so its name does not start with \"-\"", .{file});
    }
    return switch (s.state) {
        .waiting_for_approval => mcpCommand(alloc, "approve", s.name),
        .missing_env, .invalid_env => {
            const variable = if (s.missing) |name| try command_lex.quoteWord(alloc, name) else try alloc.dupe(u8, "the variable");
            defer alloc.free(variable);
            return fmt_rt.allocPrint(alloc, "set {s}, then run fx doctor again", .{variable});
        },
        .unsupported => {
            const quoted = try command_lex.quoteWord(alloc, s.name);
            defer alloc.free(quoted);
            if (s.source == .mod) {
                const file = try configFile(alloc, s);
                defer alloc.free(file);
                return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL in {s}", .{ quoted, file });
            }
            return fmt_rt.allocPrint(alloc, "give {s} a stdio command or an HTTP URL, or run fx mcp remove {s}", .{ quoted, quoted });
        },
        .idle, .failed, .connecting, .ready, .retrying, .rejected, .disabled => mcpCommand(alloc, "show", s.name),
    };
}

/// The file a server's config comes from, as fx names it to the user. Only
/// an ACP client gives `acp` servers, and doctor never runs under one.
fn configFile(alloc: Allocator, s: mcp_runtime.Status) Allocator.Error![]u8 {
    return switch (s.source) {
        .workspace => alloc.dupe(u8, ".mcp.json"),
        .profile, .acp => alloc.dupe(u8, profile_paths.displayText("~/.fx/mcp.json")),
        .mod => fmt_rt.allocPrint(alloc, "{s}/mods/{s}/mod.json", .{ profile_paths.displayRoot(), s.mod_name orelse "unknown" }),
    };
}

/// The gh line, read after `wait`, from how `gh repo view --json url` ended:
/// 0 when gh can use this repository, `gh_auth_required` when it needs a
/// sign-in. gh's output is never read, since it can hold remote URLs and
/// tokens; only its exit status is traced. Null `probe`: a signal ended the
/// checks before gh started, and doctor does not report.
pub fn ghCheck(checks: *std.ArrayList(Check), alloc: Allocator, probe: ?*const ProcessProbe, deadline_ms: i64) !void {
    const p = probe orelse return;
    const see_why = "run gh repo view to see why";
    if (p.spawn_error) |err| {
        const why = "fx pr --create and fx issue --create need it";
        if (err == error.FileNotFound) {
            return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "GitHub CLI not found on PATH; {s}", .{why}), "install gh from https://cli.github.com");
        }
        return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "GitHub CLI could not start ({s}); {s}", .{ @errorName(err), why }), "gh --version");
    }
    if (p.stopped.load(.acquire)) {
        return appendStaticFix(checks, alloc, "gh", .warn, try fmt_rt.allocPrint(alloc, "gh repo view did not answer in {d} s", .{seconds(deadline_ms)}), see_why);
    }
    const term = p.term orelse return appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh repo view gave no result"), see_why);
    debug_trace.logf("doctor", "gh repo view ended {f}", .{term});
    switch (term) {
        .exited => |code| switch (code) {
            0 => try appendCheck(checks, alloc, "gh", .ok, try alloc.dupe(u8, "gh can use this repository"), null),
            gh_auth_required => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh is not signed in for this repository"), "gh auth login"),
            else => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.dupe(u8, "gh could not use this repository"), see_why),
        },
        else => try appendStaticFix(checks, alloc, "gh", .warn, try alloc.print("gh repo view ended early ({f})", .{term}), see_why),
    }
}

/// Gives `reader` one whole child answer, as `waitForExit` does.
fn answer(reader: *ChildStatusReader, bytes: []const u8) void {
    reader.init();
    reader.feed(bytes);
    reader.end();
}

/// How long a test waits for a stop path that may block before its watchdog
/// kills what the test started. A stop that works returns in about a second.
const stop_bound_ms: i64 = 10_000;

/// Kills `pids` and their groups if `disarm` has not been called `stop_bound_ms`
/// after `arm`. A check that nothing kills stays stopped by `stopTrees`, and
/// the waiter that `wait` cancels can only end when the check does, so a
/// missing kill would hang the test. It kills with `std.posix.kill` itself, so
/// a bug planted in the stop path cannot disable it.
const StopWatchdog = struct {
    pids: []const std.posix.pid_t,
    over: std.Io.Event = .unset,
    /// Written by the watchdog's thread, read after `disarm` joins it.
    fired: bool = false,
    thread: ?std.Thread = null,

    fn run(self: *StopWatchdog) void {
        const limit = io_mod.milliTimestamp() + stop_bound_ms;
        while (!self.over.isSet()) {
            const left = limit - io_mod.milliTimestamp();
            if (left <= 0) {
                self.fired = true;
                killStarted(self.pids);
                return;
            }
            // A timeout or a wake-up with no signal sends the loop back to the clock and the flag.
            self.over.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(left) } }) catch {};
        }
    }
};

/// Kills each of `pids` and its group. A pid of 0 or 1 would signal the test's
/// own group or every process, so it is skipped (`testing_pid.group`).
fn killStarted(pids: []const std.posix.pid_t) void {
    for (pids) |pid| {
        const group = testing_pid.group(pid) catch continue;
        // A group that has already ended is what the kill is for.
        std.posix.kill(group, .KILL) catch {};
        // So is a process that has.
        std.posix.kill(pid, .KILL) catch {};
    }
}
