//! The one door every child tx starts goes through (`spawn`, `runChild`,
//! `run`), and the one list of the children tx has not reaped yet and of
//! its connections to the shared MCP owner.
//!
//! Each entry is listed with its owner and with how it stops, until its
//! caller reaps the child, or closes the connection, and calls `release`:
//! - `group`: a child that leads a process group of its own is killed with
//!   its group; `process`: one in another's group, tx's own included, is
//!   killed alone, never by group;
//! - `supervisor`: a command's foreground supervisor gets its force request
//!   and stops the command's whole tree itself;
//! - `terminal`: a terminal's launcher is never signalled. Its terminal stops
//!   by its own stop (hang-up, grace, kill, record marked lost), which the
//!   terminal client registers (`setTerminalStop`), and only then is the
//!   launcher reaped. When tx dies, the launcher's watchdog kills the shell's
//!   group as tx's end closes its pipe;
//! - `connection`: a connection to the shared MCP owner is shut down, so the
//!   owner stops the servers only this tx held.
//!
//! The owner is the hooks runtime that started a hook, or 0 for a child that
//! belongs to tx itself. A cancel stops only what the turns own
//! (`killTurnChildren`), and leaves tx's own children to tx's exit. A close,
//! the end of the client's input, and the window's hang-up while no turn
//! runs stop every entry, each by how it stops, in the same one pass
//! (`stopEvery`). A handler that ends tx in signal context stops every child
//! it can by signal (`killLive`) (`tests/tla/recovery/HeadlessClose.tla`
//! CloseStop, StopsByKind, CancelScope).
//!
//! A start takes its slot in one step with the check that tx's end began
//! (`stopEvery`, `stopAll`): once it began, no start spawns. From a close's
//! save on, a start holds on the close's latch until the closer ends tx. A
//! stop first waits for the starts that took a slot to list their child
//! (`HeadlessClose.tla` NoStepAfterClose, ChildrenStopped). A child listed
//! after the save is stopped at once. A child that must outlive tx, the
//! shared MCP owner and the MCP stop helper, starts through
//! `spawnOutliving`: it holds and is refused the same way, and is not
//! listed. scripts/check-process-door-boundary.sh refuses a start anywhere
//! else.
//!
//! `run` runs a child the way `std.process.run` does, but in a process group
//! of its own, so nothing the child starts outlives the run: when the run
//! ends, after the child exits, a time limit, a cancel, or an error, tx kills
//! whatever is left in the group, as `tx doctor` does with its checks.
//!
//! The group also keeps the terminal's signals from the child, so tx kills
//! the group itself when an ending signal (SIGINT, SIGTERM, or SIGHUP) ends
//! tx. While a run is in flight, such a signal that is at its default goes to
//! `forwardSignal`, which kills every listed group, and tx then ends by the
//! signal as soon as no run is in flight. Code that handles one of these
//! signals itself stops first (`stopEvery`, `stopAll`, or `killLive` in
//! signal context) before it ends tx or puts the signal's default back, and
//! so does tx's normal exit. A signal tx was started to ignore
//! stays ignored. `tests/tla/process_group/ProcessGroup.tla` models this.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const close_latch = @import("close_latch.zig");

/// The `std.process.RunOptions` fields that tx's callers set.
pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
    /// Counts from the start of the run, not again after each read.
    timeout: std.Io.Timeout = .none,
};

/// Like `std.process.run`: the caller owns the result's `stdout` and `stderr`.
/// Fails with `error.Canceled`, and starts no child, once tx is ending.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options) std.process.RunError!std.process.RunResult {
    const deadline = options.timeout.toDeadline(io);
    try enter(io);
    defer leave(io);
    if (builtin.is_test) if (test_after_enter) |hook| hook();

    // The door holds from a close's save, lists the group, and kills it at
    // once when an ending signal, `stopAll`, or a close came between the
    // spawn and the list (`ProcessGroup.tla` `PromptStop`).
    const spawned = spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{}) catch |err| return switch (err) {
        error.TooManyChildren => error.SystemResources,
        else => |e| e,
    };
    var child = spawned.child;
    const pid = child.id.?;
    const slot = spawned.slot;
    var reaped = false;
    defer if (!reaped) {
        // The child is not reaped yet, so the id that names its group is
        // still its own.
        killGroup(pid);
        release(slot);
        child.kill(io);
    };
    if (builtin.is_test) if (test_after_listing) |hook| hook(pid);

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(64, deadline)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    reaped = true;
    release(slot);
    // The group id stays taken while any member lives, so this reaches only
    // what the child started; an empty group fails with no such process,
    // which leaves nothing to do.
    killGroup(pid);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// How a listed entry stops, fixed when it is listed.
pub const Stop = enum(u3) {
    /// It runs in tx's own process group, or in another's: only its pid is
    /// killed, so a signal never reaches tx's own group.
    process = 1,
    /// It leads a process group of its own (spawned with `pgid = 0`): its
    /// whole group is killed.
    group = 2,
    /// A foreground supervisor: it gets `supervisor_stop_signal`, its force
    /// request, and stops the command's whole tree itself. Killing it would
    /// leave the descendants that left the command's group, and on gVisor
    /// killing a subreaper that still has children ends the whole sandbox.
    supervisor = 3,
    /// A terminal's launcher. It leads the terminal's session, and the shell
    /// runs in a group of its own, so killing the launcher would lose the
    /// terminal and leave its command running: its terminal stops by its own
    /// stop (`setTerminalStop`), and no signal from tx reaches it.
    terminal = 4,
    /// A connection to the shared MCP owner, by its descriptor: it is shut
    /// down. In signal context nothing is done, since tx's end closes it.
    connection = 5,
};

/// The signal a foreground supervisor takes as its force request.
pub const supervisor_stop_signal = std.posix.SIG.USR1;

/// Who started a child, for `killOwned`: a hooks runtime, or 0 for tx itself.
pub const Owner = u32;

/// Owners fit the list's entries, which keep 28 bits for them.
pub const owner_limit: Owner = 1 << 28;

/// What a start asks of the door besides `std.process.spawn`'s options.
pub const How = struct {
    /// The child is a foreground supervisor (`Stop.supervisor`).
    supervisor: bool = false,
    /// The child is a terminal's launcher (`Stop.terminal`).
    terminal: bool = false,
    owner: Owner = 0,
};

/// A listed child: its entry and the value the entry holds, which `release`
/// frees only while it still holds it.
pub const Slot = struct {
    index: usize,
    value: Word,
};

/// One list entry. wasm32 has no 64-bit atomics and starts no process, so
/// there the word is never packed.
pub const Word = if (@bitSizeOf(usize) >= 64) u64 else usize;

pub const Spawned = struct {
    child: std.process.Child,
    slot: Slot,
};

pub const SpawnError = std.process.SpawnError || error{
    /// Every entry of the list is taken, so the child does not start: tx
    /// starts no child it could not stop.
    TooManyChildren,
};

/// Starts a child, as `std.process.spawn` does with `options`, and lists it
/// until the caller reaps it and calls `release`. From a close's save on,
/// the calling thread holds here until the closer ends tx, and once tx's end
/// began it fails with `error.Canceled` and spawns nothing. A child listed
/// after the save, or once a signal's stop began, is stopped at once; its
/// caller reaps it as any other.
pub fn spawn(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    return if (comptime can_start) spawnListed(io, options, how) else error.OperationUnsupported;
}

/// wasm starts no process, and its word is too short to pack one.
const can_start = builtin.target.os.tag != .wasi and @bitSizeOf(Word) >= 64;

fn spawnListed(io: std.Io, options: std.process.SpawnOptions, how: How) SpawnError!Spawned {
    const leads_group = if (options.pgid) |group| group == 0 else false;
    const stop: Stop = if (how.supervisor) .supervisor else if (how.terminal) .terminal else if (leads_group) .group else .process;
    // A supervisor and a launcher make their own session; a group of their
    // own would not be theirs to lead.
    std.debug.assert(!(how.supervisor or how.terminal) or options.pgid == null);
    std.debug.assert(!(how.supervisor and how.terminal));
    try takeStart();
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=child reason=every list entry is taken", .{});
        return error.TooManyChildren;
    };
    if (builtin.is_test) if (test_after_slot) |hook| hook();
    const child = std.process.spawn(io, options) catch |err| {
        entries[index].store(0, .seq_cst);
        return err;
    };
    const value = pack(child.id.?, stop, how.owner);
    entries[index].store(value, .seq_cst);
    // A close's save, or an ending signal, that came after the slot was taken
    // may have passed this child: the close's pass waits for it, a signal's
    // stop does not.
    if (close_latch.isClosing() or stopBegun()) stopEntry(value);
    return .{ .child = child, .slot = .{ .index = index, .value = value } };
}

/// Takes a start's place in the door's word, in one step with the check
/// that tx's end began (`stopAll`), so a start after it spawns nothing. From
/// a close's save on it holds instead, until the closer ends tx: a start
/// that took its place before the save sees the latch after it and leaves,
/// or the closer's pass sees the start and waits for it to list its child
/// (`HeadlessClose.tla` reserve_then_check, wait_skips_reserved).
fn takeStart() error{Canceled}!void {
    while (true) {
        close_latch.holdWhileClosing("process_start");
        var word = door.load(.seq_cst);
        while (true) {
            if (word & door_stopping != 0) return error.Canceled;
            word = door.cmpxchgWeak(word, word + 1, .seq_cst, .seq_cst) orelse break;
        }
        if (!close_latch.isClosing()) return;
        // The save came between the hold and the place: hold now. Outside
        // tests the hold lasts until tx ends.
        endStart();
    }
}

fn endStart() void {
    _ = door.fetchSub(1, .seq_cst);
}

/// The starts that took their place and have not listed their child yet.
fn startsInFlight() u32 {
    return door.load(.seq_cst) & ~door_stopping;
}

/// Ends a child's listing once its caller reaped it, or is about to, so no
/// stop reaches the id after it is free. A second call does nothing.
pub fn release(slot: Slot) void {
    _ = entries[slot.index].cmpxchgStrong(slot.value, 0, .seq_cst, .seq_cst);
}

/// Why a child that `spawnOutliving` starts must outlive tx.
pub const Outlives = enum {
    /// The shared MCP owner serves every tx on the profile; it stops the
    /// servers only a session held when that session's connection ends.
    mcp_owner,
    /// The MCP stop helper stops the servers that are left once tx is gone.
    mcp_stop_helper,
    /// A closing T3 session settles its thread after the pane that ran it
    /// is gone.
    t3_settle,
};

/// Starts a child that must outlive tx, as `std.process.spawn` does. It
/// holds from a close's save as `spawn` does, and is not listed, so no stop
/// reaches it.
pub fn spawnOutliving(io: std.Io, options: std.process.SpawnOptions, why: Outlives) std.process.SpawnError!std.process.Child {
    try takeStart();
    defer endStart();
    debug_trace.logf("process_group", "start kind=outliving reason={s}", .{@tagName(why)});
    return std.process.spawn(io, options);
}

/// Runs a child as `std.process.run` does with `options`, through `spawn`:
/// same process group, same pipes, same limits. The caller owns the
/// result's `stdout` and `stderr`.
pub fn runChild(gpa: std.mem.Allocator, io: std.Io, options: std.process.RunOptions) (std.process.RunError || error{TooManyChildren})!std.process.RunResult {
    const spawned = try spawn(io, .{
        .exe = options.exe,
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .expand_arg0 = options.expand_arg0,
        .progress_node = options.progress_node,
        .create_no_window = options.create_no_window,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    }, .{});
    var child = spawned.child;
    // Released before the kill below reaps a child left running; a child
    // the wait reaped was released already.
    defer {
        release(spawned.slot);
        child.kill(io);
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    while (multi_reader.fill(options.reserve_amount, options.timeout)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) return error.StreamTooLong;
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) return error.StreamTooLong;
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| return e,
    }
    try multi_reader.checkAnyError();

    const term = try child.wait(io);
    release(spawned.slot);
    const stdout_slice = try multi_reader.toOwnedSlice(0);
    errdefer gpa.free(stdout_slice);
    const stderr_slice = try multi_reader.toOwnedSlice(1);
    errdefer gpa.free(stderr_slice);
    return .{ .stdout = stdout_slice, .stderr = stderr_slice, .term = term };
}

/// Stops every listed child that a signal stops: for a handler that ends tx
/// in signal context, where `stopEvery` cannot wait. A terminal is left to
/// its launcher's watchdog, which kills the shell's group once tx's end
/// closes its pipe, and a connection closes with tx. Async-signal-safe:
/// atomic loads and kill(2).
pub fn killLive() void {
    for (&entries) |*entry| stopEntry(entry.load(.seq_cst));
}

/// Stops the listed children that `owner` started, and no other. Signal-safe
/// as `killLive`.
pub fn killOwned(owner: Owner) void {
    std.debug.assert(owner != 0);
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) == owner) stopEntry(value);
    }
}

/// For a cancel: stops the listed children the turns own, the hooks their
/// runtimes started, and none that belongs to tx itself, such as a terminal
/// or a server, which tx's exit ends by its own stop
/// (`tests/tla/recovery/HeadlessClose.tla` CancelScope). Signal-safe as
/// `killLive`.
pub fn killTurnChildren() void {
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value != 0 and value != reserved and ownerOf(value) != 0) stopEntry(value);
    }
}

/// Whether an entry is free: a hint for a caller that refuses before it
/// prepares a start; `spawn` decides.
pub fn hasRoom() bool {
    for (&entries) |*entry| {
        if (entry.load(.seq_cst) == 0) return true;
    }
    return false;
}

/// Every stop of tx's children before tx gives back its terminal and its
/// signals: a close after its save, the end of the client's input (through
/// the closer), and the window's hang-up while no turn runs. In one pass it
/// closes the door, so no start spawns from here on, a SessionEnd hook of
/// the shutdown that follows included; waits for the starts that took their
/// place to list their child; stops every listed entry by how it stops: the
/// children a signal stops get it, every connection is shut down, and the
/// terminals stop by their own stop; then waits for every child to be
/// released, which its caller does once it reaped it, and for the runs in
/// flight to leave. All the waits share `wait_ms`. Returns how much of what
/// it waits for (`liveCount`) was left at the bound; tx ends anyway
/// (`HeadlessClose.tla` CloseStop, StopsByKind, ChildrenStopped,
/// `ProcessGroup.tla` HangupStop). Not for signal context.
pub fn stopEvery(wait_ms: u32) usize {
    _ = door.fetchOr(door_stopping, .seq_cst);
    var waited_ms: u32 = 0;
    while (startsInFlight() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) pause();
    killLive();
    if (comptime can_start) shutConnections();
    if (terminal_stop.load(.acquire)) |stop| stop();
    while (liveCount() != 0 and waited_ms < wait_ms) : (waited_ms += stop_poll_ms) {
        // Each child's caller releases it, and each run leaves, on its own
        // thread and signals no one, so the pass looks again within its bound.
        pause();
    }
    const left = liveCount();
    debug_trace.logf("process_group", "event=close_children_stopped left={d} waited_ms={d}", .{ left, waited_ms });
    return left;
}

/// The wait a close and an idle hang-up give `stopEvery`: a command's
/// supervisor ends the command's whole tree within it.
pub const stop_every_wait_ms: u32 = 2_000;

/// The terminal client's stop of every terminal tx runs, which `stopEvery`
/// calls. A terminal's launcher is listed as `Stop.terminal`.
pub fn setTerminalStop(stop: *const fn () void) void {
    terminal_stop.store(stop, .release);
}

/// What a stop waits for: the children still listed, a start's slot
/// included, the starts in flight, and the runs in flight, which leave once
/// they killed their group. Connections end with tx and are not waited for.
fn liveCount() usize {
    var count: usize = startsInFlight() + in_flight.load(.seq_cst);
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0 or (value != reserved and stopOf(value) == .connection)) continue;
        count += 1;
    }
    return count;
}

fn pause() void {
    // A plain nanosleep: tx's normal exit stops from atexit, when its
    // `std.Io` may be gone.
    const time: std.c.timespec = .{ .sec = 0, .nsec = stop_poll_ms * std.time.ns_per_ms };
    _ = std.c.nanosleep(&time, null);
}

/// Takes a connection's place before tx connects to the shared MCP owner:
/// it holds from a close's save and is refused once tx's end began, as a
/// child's start is. On success the caller lists the connection
/// (`listConnection`) or gives the place back (`abandonConnection`).
pub fn beginConnection() error{Canceled}!void {
    return takeStart();
}

pub fn abandonConnection() void {
    endStart();
}

/// Lists a connection tx opened to the shared MCP owner until the caller
/// releases it (`releaseConnection`), before it closes the descriptor. One
/// listed after a close's save, or once tx's end began, is shut down at
/// once: the close's pass may have passed it. Null when every entry is
/// taken; the caller then closes the connection.
pub fn listConnection(fd: std.posix.fd_t) ?Slot {
    defer endStart();
    const index = reserve() orelse {
        debug_trace.logf("process_group", "refused kind=connection reason=every list entry is taken", .{});
        return null;
    };
    const value = pack(fd, .connection, 0);
    entries[index].store(value, .seq_cst);
    if (close_latch.isClosing() or stopBegun()) {
        lockConnections();
        defer unlockConnections();
        _ = shutConnection(value);
    }
    return .{ .index = index, .value = value };
}

/// Ends a connection's listing, before its descriptor closes, so no pass
/// shuts down a descriptor that another file took since.
pub fn releaseConnection(slot: Slot) void {
    lockConnections();
    defer unlockConnections();
    release(slot);
}

fn shutConnections() void {
    lockConnections();
    defer unlockConnections();
    var ended: usize = 0;
    for (&entries) |*entry| {
        const value = entry.load(.seq_cst);
        if (value == 0 or value == reserved or stopOf(value) != .connection) continue;
        if (shutConnection(value)) ended += 1;
    }
    debug_trace.logf("process_group", "event=close_connections_ended count={d}", .{ended});
}

fn shutConnection(value: Word) bool {
    return std.c.shutdown(pidOf(value), std.c.SHUT.RDWR) == 0;
}

/// Held while a pass shuts connections down or a caller releases one, so a
/// descriptor is never shut after its owner closed it. Never in signal
/// context, and never with `std.Io`, which atexit may have taken down.
fn lockConnections() void {
    // A failed yield only makes this look again sooner.
    while (connection_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.Thread.yield() catch {};
}

fn unlockConnections() void {
    connection_lock.store(false, .release);
}

/// For code that ends tx because of an ending signal it handles itself, and
/// for tx's normal exit: no run starts any more, every listed child is
/// stopped, and it waits up to `stop_wait_ms` for the runs in flight to
/// leave, which they do once their child is gone (`ProcessGroup.tla`
/// `OwnerStop`, `OwnerEnd`). Not for signal context, since it waits.
pub fn stopAll() void {
    _ = door.fetchOr(door_stopping, .seq_cst);
    killLive();
    var waited_ms: u32 = 0;
    while ((in_flight.load(.seq_cst) != 0 or startsInFlight() != 0) and waited_ms < stop_wait_ms) : (waited_ms += stop_poll_ms) {
        pause();
        // A run that listed its group since the last pass.
        killLive();
    }
}

/// Test-only: lets runs start again after a test that called `stopAll`, so a
/// later test sees the same state whichever tests ran before it.
pub fn resetStopForTest() void {
    if (comptime !builtin.is_test) @compileError("resetStopForTest is test-only");
    _ = door.fetchAnd(~door_stopping, .seq_cst);
}

const stop_wait_ms = 500;
const stop_poll_ms = 5;

/// The ending signals tx passes on to the groups of its runs, as doctor does.
const ending_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
const SigInt = @typeInfo(std.posix.SIG).@"enum".tag_type;

/// The children tx started and has not released: each entry packs a pid, its
/// stop, and its owner in one word, so a signal handler never reads one
/// child's pid with another's stop; 0 is free, and `reserved` holds an entry
/// for a start that has not spawned yet.
var entries: [max_children]std.atomic.Value(Word) = @splat(.init(0));
const max_children = 512;
const reserved: Word = std.math.maxInt(Word);
/// Runs from before their spawn until their group is killed.
var in_flight: std.atomic.Value(u32) = .init(0);
/// The door's word: the starts that took their place and have not listed
/// their child yet, and `door_stopping` once `stopAll` began.
var door: std.atomic.Value(u32) = .init(0);
const door_stopping: u32 = 1 << 31;
var terminal_stop: std.atomic.Value(?*const fn () void) = .init(null);
var connection_lock: std.atomic.Value(bool) = .init(false);
/// The first ending signal the forwarder took, or 0.
var pending: std.atomic.Value(SigInt) = .init(0);
/// Held while a run enters or leaves, so the forwarder goes in when the
/// first run enters and out when the last one leaves.
var forward_mutex: std.Io.Mutex = .init;
/// The signals the forwarder took from their default for the runs in flight.
var taken: [ending_signals.len]bool = @splat(false);
var exit_hook_set = false;

var test_after_listing: if (builtin.is_test) ?*const fn (std.posix.pid_t) void else void =
    if (builtin.is_test) null else {};
/// Runs after a run entered and before it starts its child.
var test_after_enter: if (builtin.is_test) ?*const fn () void else void =
    if (builtin.is_test) null else {};
/// Runs after a start took its slot and before it spawns.
var test_after_slot: if (builtin.is_test) ?*const fn () void else void =
    if (builtin.is_test) null else {};

const forward_handler: ?std.posix.Sigaction.handler_fn = forwardSignal;

/// Built at run time: `sigemptyset` cannot run at comptime. Async-signal-safe.
fn actionOf(handler: ?std.posix.Sigaction.handler_fn) std.posix.Sigaction {
    return .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
}

fn stopBegun() bool {
    return door.load(.seq_cst) & door_stopping != 0 or pending.load(.seq_cst) != 0;
}

/// A run enters before its spawn. The first one in takes each ending signal
/// that is at its default; one ignored or handled elsewhere is left alone
/// (`ProcessGroup.tla` `IgnoredStaysIgnored`). No run starts once tx is
/// ending.
fn enter(io: std.Io) error{Canceled}!void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (stopBegun()) return error.Canceled;
    if (in_flight.load(.seq_cst) == 0) {
        for (ending_signals, &taken) |sig, *took| {
            var current: std.posix.Sigaction = undefined;
            std.posix.sigaction(sig, null, &current);
            took.* = current.handler.handler == std.posix.SIG.DFL;
            const forward = actionOf(forward_handler);
            if (took.*) std.posix.sigaction(sig, &forward, null);
        }
    }
    if (!exit_hook_set) {
        exit_hook_set = true;
        if (atexit(stopAllAtExit) != 0) debug_trace.logf("process_group", "the exit hook could not be set; a run still in flight at exit keeps its group", .{});
    }
    _ = in_flight.fetchAdd(1, .seq_cst);
}

/// A run leaves after its group is killed. The last one out puts back the
/// default of each signal the forwarder took and still holds
/// (`ProcessGroup.tla` `ForeignKept`), then ends tx by the signal the
/// forwarder took, if any (`Ends`).
fn leave(io: std.Io) void {
    forward_mutex.lockUncancelable(io);
    defer forward_mutex.unlock(io);
    if (in_flight.fetchSub(1, .seq_cst) != 1) return;
    for (ending_signals, &taken) |sig, *took| {
        if (!took.*) continue;
        took.* = false;
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        const default = actionOf(std.posix.SIG.DFL);
        if (current.handler.handler == forward_handler) std.posix.sigaction(sig, &default, null);
    }
    const sig = pending.load(.seq_cst);
    if (sig != 0) endBySignal(@fromBackingInt(sig));
}

/// Takes an ending signal at its default while runs are in flight: kills
/// every listed group, and ends tx by the signal unless a run is still in
/// flight; then the last run to leave does, after it killed its group, so a
/// child spawned but not yet listed cannot outlive tx (`ProcessGroup.tla`
/// `NoGroupAfterEnd`). Async-signal-safe: atomics, kill(2), sigaction(2),
/// sigprocmask(2), raise(3), and _exit(2).
fn forwardSignal(sig: std.posix.SIG) callconv(.c) void {
    _ = pending.cmpxchgStrong(0, @backingInt(sig), .seq_cst, .seq_cst);
    killLive();
    if (in_flight.load(.seq_cst) == 0) endBySignal(@fromBackingInt(pending.load(.seq_cst)));
}

/// Ends tx as the signal does at its default.
fn endBySignal(sig: std.posix.SIG) noreturn {
    const default = actionOf(std.posix.SIG.DFL);
    std.posix.sigaction(sig, &default, null);
    var unblock = std.posix.sigemptyset();
    std.posix.sigaddset(&unblock, sig);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &unblock, null);
    _ = std.c.raise(sig);
    // Reached only when the signal could not end tx: end with the status it
    // gives.
    std.c._exit(128 + @as(c_int, @intCast(@backingInt(sig))));
}

fn stopAllAtExit() callconv(.c) void {
    stopAll();
}

extern "c" fn atexit(function: *const fn () callconv(.c) void) c_int;

fn killGroup(pid: std.posix.pid_t) void {
    // No such process: the group is already empty.
    std.posix.kill(-pid, .KILL) catch {};
}

/// The pid, or a connection's descriptor, in the low 32 bits, the stop in
/// the next 3, the owner above.
fn pack(id: std.posix.pid_t, stop: Stop, owner: Owner) Word {
    std.debug.assert((id > 0 or (stop == .connection and id == 0)) and owner < owner_limit);
    return @intCast((@as(u64, owner) << 35) | (@as(u64, @backingInt(stop)) << 32) | @as(u32, @bitCast(id)));
}

fn pidOf(value: Word) std.posix.pid_t {
    return @bitCast(@as(u32, @truncate(value)));
}

fn stopOf(value: Word) Stop {
    return @fromBackingInt(@as(u3, @truncate(@as(u64, value) >> 32)));
}

fn ownerOf(value: Word) Owner {
    return @intCast(@as(u64, value) >> 35);
}

fn reserve() ?usize {
    for (&entries, 0..) |*entry, index| {
        if (entry.cmpxchgStrong(0, reserved, .seq_cst, .seq_cst) == null) return index;
    }
    return null;
}

/// Stops one listed child by its stop. Signal-safe: kill(2) only. A child
/// already gone makes kill fail with no such process, which leaves nothing
/// to do. A group kill reaches only a child that leads its own group, so
/// never tx's own.
fn stopEntry(value: Word) void {
    // With no start, no entry is ever listed.
    if (comptime can_start) stopListed(value);
}

fn stopListed(value: Word) void {
    if (value == 0 or value == reserved) return;
    const pid = pidOf(value);
    switch (stopOf(value)) {
        .group => _ = std.c.kill(-pid, std.c.SIG.KILL),
        .process => _ = std.c.kill(pid, std.c.SIG.KILL),
        .supervisor => _ = std.c.kill(pid, supervisor_stop_signal),
        // Never a signal: the terminal's own stop and tx's end stop these.
        .terminal, .connection => {},
    }
}

/// How many children can be listed at once.
pub const capacity = max_children;

extern "c" fn getpgid(pid: std.posix.pid_t) std.posix.pid_t;
