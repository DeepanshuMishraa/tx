//! The cancel marker: one `std.Io` task per process that writes the durable
//! mark of every turn the person cancelled, `turn_cancelling`, and syncs it
//! (D108).
//!
//! The thread that takes a cancel (the ACP reader, the terminal's input, or
//! `fx ask`'s signal handler) only sets the turn's cancel flag and calls
//! `wake`, so no input or render path waits on the disk (`RULES.md` R2.1).
//! The marker then runs the session adapter's scan, which writes each
//! missing mark. A close calls `waitMarked`, which waits for a scan that
//! started after its call to find no mark missing, up to one shared deadline
//! (`tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel).
//!
//! Both waits are a `Signal`, a count that each event raises: the marker's
//! moves with each wake and with the stop, and a close's with each finished
//! scan and with the stop. A wait ends once the count moves past what its
//! waiter saw, or at its time, so neither can spin on an event it already
//! took, and neither can miss the stop.
//!
//! The sessions that watch a cancel own it (`RULES.md` R3.9): it runs from
//! the first `start` while one of them is open, and the end of the last one
//! stops it and awaits it (`release`), so an embedded libfx host that
//! destroys its engine keeps no marker. The closer ends the process with the
//! task running, as it ends every other thread: a scan holds nothing across
//! that end.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// Writes every missing mark it can and returns how many cancelled turns
/// still lack one because another thread holds their session right now. A
/// mark whose write failed counts as done: the scan logs it, and trying
/// again would only spin.
pub const Scan = *const fn () usize;

/// WebAssembly and single-threaded builds have no thread to give it; a close
/// writes their marks on its own thread.
const supported = !builtin.single_threaded and builtin.target.os.tag != .wasi and builtin.target.os.tag != .freestanding;

/// How long the marker waits before it tries again a mark it could not
/// write, such as one whose session another thread holds.
const retry_ms: i64 = 5;
const retry_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(retry_ms), .clock = .awake } };

/// A count that each event raises, for a wait that ends once it moves.
/// Raising it is one atomic add and one futex wake, which `std.Io.Threaded`
/// makes one system call that takes no lock on Linux and macOS, so a signal
/// handler may raise it.
const Signal = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn seen(signal: *const Signal) u32 {
        return signal.count.load(.seq_cst);
    }

    fn raise(signal: *Signal) void {
        _ = signal.count.fetchAdd(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &signal.count.raw, std.math.maxInt(u32));
    }

    /// Returns once the count is no longer `last`, or once `timeout` passed.
    /// It can return early, so the caller looks at its condition again.
    fn wait(signal: *Signal, last: u32, timeout: std.Io.Timeout) void {
        io_mod.getIo().futexWaitTimeout(u32, &signal.count.raw, last, timeout) catch |err| switch (err) {
            // Nothing cancels these waits, and the caller looks again either way.
            error.Canceled => {},
        };
    }
};

/// Raised by each wake and by the stop: the marker's wait.
var wakes: Signal = .{};
/// Raised by each finished scan and by each stop: a close's wait.
var scanned: Signal = .{};
/// Set by a stop: the task ends at its next look.
var stop_asked: std.atomic.Value(bool) = .init(false);
/// Whether a marker runs, and the stops so far, for `waitMarked`, which
/// takes no lock. The count shows a close a stop even when another marker
/// started after it.
var running: std.atomic.Value(bool) = .init(false);
var stops: std.atomic.Value(u32) = .init(0);
/// Scans begun and finished, and the missing marks the newest finished
/// scan left. A wait compares them against the scan count at its call.
var scans_started: std.atomic.Value(u64) = .init(0);
var scans_done: std.atomic.Value(u64) = .init(0);
var missing: std.atomic.Value(usize) = .init(0);

var start_mutex: std.Io.Mutex = .init;
/// The running marker's task, under `start_mutex`.
var marker: ?std.Io.Future(void) = null;
/// The sessions that watch a cancel, under `start_mutex`.
var holders: u32 = 0;

/// Starts the marker if it does not run. Safe to call from any thread and
/// any number of times. Returns false when it cannot run; a close then
/// writes the marks on its own thread (`waitMarked`).
pub fn start(scan: Scan) bool {
    if (comptime !supported) return false;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    if (marker != null) return true;
    stop_asked.store(false, .seq_cst);
    // The task scans for each wake after this count, even one that comes
    // before it begins.
    marker = io.concurrent(markerMain, .{ scan, wakes.seen() }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        return false;
    };
    running.store(true, .seq_cst);
    return true;
}

/// A session began to watch a cancel: the marker may run until the last
/// such session ends.
pub fn hold() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    holders += 1;
}

/// A session that watched a cancel ended, out of the registry of open turns
/// first, so no scan reaches it. The end of the last one stops the marker
/// and awaits it.
pub fn release() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    std.debug.assert(holders > 0);
    holders -= 1;
    if (holders == 0) stopLocked(io);
}

/// Under `start_mutex`: ends the marker's task and awaits it, then tells a
/// close that waits for its scans.
fn stopLocked(io: std.Io) void {
    var task = marker orelse return;
    running.store(false, .seq_cst);
    stop_asked.store(true, .seq_cst);
    wakes.raise();
    task.await(io);
    marker = null;
    _ = stops.fetchAdd(1, .seq_cst);
    scanned.raise();
}

/// Asks the marker to scan. Async-signal-safe: it only raises `wakes`.
/// Before `start` no task waits for it; the close's own scan covers that
/// case.
pub fn wake() void {
    if (comptime !supported) return;
    wakes.raise();
}

/// For a close: wakes the marker and waits until a scan that began after
/// this call leaves no mark missing, or until `deadline_ms` on the awake
/// clock. Without a marker, or once the marker stops, `scan` runs on the
/// calling thread. Returns whether every cancelled turn has its mark.
pub fn waitMarked(scan: Scan, deadline_ms: i64) bool {
    if (comptime !supported) return scan() == 0;
    const stops_seen = stops.load(.seq_cst);
    if (!running.load(.seq_cst)) return scan() == 0;
    const wanted = scans_started.load(.seq_cst) + 1;
    wake();
    while (true) {
        const last = scanned.seen();
        if (stops.load(.seq_cst) != stops_seen) return scan() == 0;
        // The marker tries a missing mark again on its own, each retry time.
        if (scans_done.load(.seq_cst) >= wanted and missing.load(.seq_cst) == 0) return true;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return false;
        scanned.wait(last, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

/// The marker's task. Each scan takes every wake before it, from
/// `taken_at_start` on, so a wake gets one scan.
fn markerMain(scan: Scan, taken_at_start: u32) void {
    if (builtin.is_test) _ = markers_running.fetchAdd(1, .seq_cst);
    defer if (builtin.is_test) {
        _ = markers_running.fetchSub(1, .seq_cst);
    };
    var taken = taken_at_start;
    var left: usize = 0;
    while (true) {
        const seen = wakes.seen();
        if (stop_asked.load(.seq_cst)) return;
        if (seen == taken) {
            if (left == 0) {
                wakes.wait(seen, .none);
                continue;
            }
            // A mark another thread's lock kept out is tried again after
            // `retry_ms`, or at once on a wake.
            wakes.wait(seen, retry_wait);
            if (stop_asked.load(.seq_cst)) return;
        }
        taken = wakes.seen();
        _ = scans_started.fetchAdd(1, .seq_cst);
        left = scan();
        missing.store(left, .seq_cst);
        _ = scans_done.fetchAdd(1, .seq_cst);
        scanned.raise();
    }
}

/// Test-only: stops the marker and awaits it, as the last watching
/// session's end does, so the next `start` begins again. It also drops the
/// holds of sessions that a failed test left open, so a later test's last
/// session end still stops the marker and the test runner's end does not
/// wait for it. Call it after the test's own sessions ended.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    stopLocked(io);
    holders = 0;
}

/// Test-only: the marker tasks running now.
var markers_running: std.atomic.Value(u32) = .init(0);

// Tests.

/// The close's thread, whose own scans `CloseScan` counts.
const CloseScan = struct {
    var close_thread: std.atomic.Value(std.Thread.Id) = .init(0);
    var close_calls: std.atomic.Value(usize) = .init(0);

    fn scan() usize {
        if (std.Thread.getCurrentId() == close_thread.load(.seq_cst)) _ = close_calls.fetchAdd(1, .seq_cst);
        return 1;
    }
};
