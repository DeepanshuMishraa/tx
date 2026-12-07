// Host contract:
// - fields: stdout_file, shadow_vt, shadow_vt_alloc, layout,
//   viewport_top_row, installed pre-fx document state
// This module owns the normal frame sink. Exact probes, lifecycle controls,
// titles, crash recovery, and noninteractive output stay with their domain
// owners.

const builtin = @import("builtin");
const std = @import("std");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const io_mod = @import("../../core/shared/io.zig");
const record_tape = @import("../../core/workspace/record_tape.zig");
const types = @import("../../core/shared/types.zig");
const terminal_diff = @import("../render_engine/terminal_diff.zig");
const terminal_hangup = @import("../../core/shared/terminal_hangup.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;

pub fn enableShadowVt(shell: anytype, alloc: Allocator) !void {
    if (shell.shadow_vt != null) return;
    const cols: u16 = if (shell.layout.cols > 0) shell.layout.cols else 80;
    const rows: u16 = if (shell.layout.rows > 0) shell.layout.rows else 24;
    const grid = try alloc.create(vt_emulator.Grid);
    errdefer alloc.destroy(grid);
    grid.* = try vt_emulator.Grid.init(alloc, cols, rows);
    // The render oracle needs committed cells, not deferred sync state.
    grid.defer_sync_updates = false;
    grid.autowrap = false;
    shell.shadow_vt = grid;
    shell.shadow_vt_alloc = alloc;
}

pub fn disableShadowVt(shell: anytype) void {
    if (shell.shadow_vt) |grid| {
        grid.deinit();
        if (shell.shadow_vt_alloc) |alloc| alloc.destroy(grid);
        shell.shadow_vt = null;
        shell.shadow_vt_alloc = null;
    }
}

/// What a queued write is. An event keeps every copy, in order: a cut
/// frame's cleanup, a bell, a lifecycle control, an OSC 7501 or 7577 report.
/// A state report the terminal needs only the newest copy of replaces an
/// older copy that still waits whole (`OwedBytes.append`): OSC 9;4 progress,
/// which a running turn writes again every few seconds
/// (`terminal_progress.keepalive_interval_ms`), and the terminal title, of
/// which the terminal shows only the newest (`tests/tla/flow_ledger/OwedQueue.tla`
/// ProgressBounded, TitleBounded).
pub const OwedKind = enum { event, terminal_progress, terminal_title };

/// The bytes fx owes the terminal, in the order fx wrote them: only what a
/// busy terminal did not take. The one tty writer (`writeFrameBytes`,
/// `writeControlBytes`) sends them from the front before any new byte and
/// writes new bytes straight to the terminal; only their untaken rest is
/// queued. A byte leaves the queue only by being written, so no byte is ever
/// lost or sent out of order, and the queue drains as soon as the terminal
/// takes bytes, with or without a frame (`drainOwedBytes`;
/// `tests/tla/flow_ledger/OwedQueue.tla` OwedInOrder, OwedDrains).
pub const OwedBytes = struct {
    /// The queue holds the untaken rest of at most one write that started on
    /// an empty queue (a cut frame owes its cleanup instead, at most 48
    /// bytes), then what fx wrote while it waited: one progress report and
    /// one title waiting whole (a title is at most about 200 bytes), and
    /// OSC 7501 and 7577 reports, lifecycle controls, and terminal queries
    /// and modes, which fx writes only when what they report changes, not on
    /// a timer. 16 KiB holds the largest status report (4 KiB) several times.
    /// A control write that would not fit is not written at all, so a long
    /// stall never leaves the terminal inside a sequence and never ends fx;
    /// only a cleanup that does not fit ends fx. Frames, the approval screen
    /// included, never wait in the queue.
    pub const capacity = 16 * 1024;
    const max_segments = 64;

    const Segment = struct {
        kind: OwedKind,
        len: usize,
        /// Some of its bytes went out: it must finish before anything else.
        started: bool,
    };

    buf: [capacity]u8 = undefined,
    len: usize = 0,
    segments: [max_segments]Segment = undefined,
    segment_count: usize = 0,
    /// A frame write took some but not all of its bytes, and no cleanup is
    /// owed after them yet (`oweCleanup`).
    frame_cut_open: bool = false,
    /// The last write stopped because the terminal would block.
    would_block: bool = false,

    /// Queues `bytes` after everything owed. A state report first takes the
    /// place of an older copy of its kind that has not started. False when
    /// `bytes` do not fit; the queue is then as it was.
    pub fn append(self: *OwedBytes, kind: OwedKind, bytes: []const u8) bool {
        return self.appendSegment(kind, bytes, false);
    }

    /// Queues the untaken rest of a write whose first bytes went out: it
    /// must finish, so no newer copy takes its place.
    fn appendRest(self: *OwedBytes, kind: OwedKind, rest: []const u8) bool {
        return self.appendSegment(kind, rest, true);
    }

    fn appendSegment(self: *OwedBytes, kind: OwedKind, bytes: []const u8, started: bool) bool {
        if (bytes.len == 0) return true;
        const older = if (kind == .event or started) null else self.waitingCopy(kind);
        const freed = if (older) |index| self.segments[index].len else 0;
        if (bytes.len > capacity - (self.len - freed)) return false;
        if (older == null and self.segment_count == max_segments) return false;
        if (older) |index| self.remove(index);
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
        self.segments[self.segment_count] = .{ .kind = kind, .len = bytes.len, .started = started };
        self.segment_count += 1;
        return true;
    }

    /// Queues the cleanup of a cut frame. A cleanup is owed only when some of
    /// a frame went out since the last one: a frame that took none of its
    /// bytes left the terminal as the queue leaves it.
    pub fn oweCleanup(self: *OwedBytes, bytes: []const u8) bool {
        if (!self.frame_cut_open) return true;
        if (!self.append(.event, bytes)) return false;
        self.frame_cut_open = false;
        return true;
    }

    /// How many copies of `kind` the queue holds.
    pub fn count(self: *const OwedBytes, kind: OwedKind) usize {
        var n: usize = 0;
        for (self.segments[0..self.segment_count]) |segment| {
            if (segment.kind == kind) n += 1;
        }
        return n;
    }

    fn waitingCopy(self: *const OwedBytes, kind: OwedKind) ?usize {
        for (self.segments[0..self.segment_count], 0..) |segment, index| {
            if (segment.kind == kind and !segment.started) return index;
        }
        return null;
    }

    fn remove(self: *OwedBytes, index: usize) void {
        var start: usize = 0;
        for (self.segments[0..index]) |segment| start += segment.len;
        const len = self.segments[index].len;
        @memmove(self.buf[start .. self.len - len], self.buf[start + len .. self.len]);
        self.len -= len;
        @memmove(self.segments[index .. self.segment_count - 1], self.segments[index + 1 .. self.segment_count]);
        self.segment_count -= 1;
    }

    fn pending(self: *const OwedBytes) []const u8 {
        return self.buf[0..self.len];
    }

    fn consume(self: *OwedBytes, written: usize) void {
        @memmove(self.buf[0 .. self.len - written], self.buf[written..self.len]);
        self.len -= written;
        var left = written;
        while (left > 0) {
            const head = &self.segments[0];
            if (left < head.len) {
                head.len -= left;
                head.started = true;
                return;
            }
            left -= head.len;
            @memmove(self.segments[0 .. self.segment_count - 1], self.segments[1..self.segment_count]);
            self.segment_count -= 1;
        }
    }
};

/// Writes a frame's `bytes` to the terminal, after the bytes it still owes
/// (`OwedBytes`). When those cannot all go out, none of `bytes` does. A write
/// that fails because the terminal hung up reports `error.TerminalHungUp`
/// (`terminal_hangup.terminalGone`), so the frame commit can close fx as a
/// hang-up; every other failure reports its own error. A frame the terminal
/// took only part of is the frame commit's to recover (`terminal_diff`
/// recoverPartialFrame), which owes its cleanup here (`oweFrameBytes`).
pub fn writeFrameBytes(shell: anytype, metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    const Shell = @TypeOf(shell.*);
    // One write takes the owed bytes and then `bytes`, in that order, so none
    // of `bytes` goes out while any owed byte has not.
    var accepted_bytes: usize = 0;
    while (true) {
        const owed = owedBytes(shell);
        if (owed.len == 0 and accepted_bytes == bytes.len) break;
        const rest = bytes[accepted_bytes..];
        const test_tty: ?*TestTty = if (comptime builtin.is_test and @hasField(Shell, "test_tty")) shell.test_tty else null;
        const written = (if (test_tty) |tty|
            tty.write(owed, rest)
        else
            shell.stdout_file.writeStreaming(io_mod.getIo(), &.{}, &.{ owed, rest }, 1)) catch |err|
            return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], writeError(shell, err));
        if (written == 0) return notePartialFrame(shell, metrics, bytes[0..accepted_bytes], error.NoProgress);
        const owed_written = @min(written, owed.len);
        if (comptime @hasField(Shell, "terminal_owed")) {
            if (owed_written > 0) {
                record_tape.recordStdout(owed[0..owed_written]);
                metrics.ansi_bytes += owed_written;
                shell.terminal_owed.consume(owed_written);
                if (shell.terminal_owed.len == 0) debug_trace.logf("terminal", "owed bytes drained", .{});
            }
        }
        accepted_bytes += written - owed_written;
    }
    if (comptime @hasField(Shell, "terminal_owed")) {
        shell.terminal_owed.would_block = false;
        if (bytes.len > 0) shell.terminal_owed.frame_cut_open = false;
    }
    return recordCompleteFrame(metrics, bytes);
}

/// A terminal for tests that takes only `budget` more bytes, as a busy one
/// does, and then refuses with `error.WouldBlock`. What it takes goes to
/// `file`, so a test reads it as the terminal got it.
pub const TestTty = struct {
    file: std.Io.File,
    budget: usize = std.math.maxInt(usize),
    /// Every write fails with this error, as a terminal that went wrong does.
    fail: ?anyerror = null,

    fn write(self: *TestTty, owed: []const u8, rest: []const u8) !usize {
        if (self.fail) |err| return err;
        if (self.budget == 0) return error.WouldBlock;
        const from_owed = @min(self.budget, owed.len);
        const from_rest = @min(self.budget - from_owed, rest.len);
        try self.file.writeStreamingAll(io_mod.getIo(), owed[0..from_owed]);
        try self.file.writeStreamingAll(io_mod.getIo(), rest[0..from_rest]);
        self.budget -= from_owed + from_rest;
        return from_owed + from_rest;
    }
};

/// What became of a control write (`writeControlBytes`).
pub const ControlWrite = enum {
    /// The terminal took all of it.
    written,
    /// The terminal took part or none of it; the rest goes out, whole and in
    /// order, before any later byte.
    owed,
    /// It does not fit in the queue, so none of it went out; or, for a
    /// sequence longer than the queue, its first bytes went out and CAN ended
    /// it.
    dropped,
};

/// Writes a whole control sequence to the terminal, after the bytes it still
/// owes: straight to the terminal when nothing is owed, and only the rest a
/// busy terminal did not take is queued, so the sequence always reaches the
/// terminal whole and in order and never leaves it inside an OSC that would
/// swallow the next frame. A hang-up or a write error other than a terminal
/// that would block is returned, and nothing of the sequence is queued then.
pub fn writeControlBytes(shell: anytype, metrics: *Metrics, kind: OwedKind, bytes: []const u8) anyerror!ControlWrite {
    // A control write is no frame: it neither opens nor closes a frame cut.
    const cut_open = shell.terminal_owed.frame_cut_open;
    defer shell.terminal_owed.frame_cut_open = cut_open;
    const accepted = switch (writeFrameBytes(shell, metrics, bytes)) {
        .complete => return .written,
        .partial => |partial| if (partial.err != error.WouldBlock) return partial.err else partial.accepted_bytes,
    };
    if (accepted > 0) {
        // The terminal is inside the sequence now: its rest goes first. It
        // fits, since the queue was empty for its first bytes to go out; a
        // sequence longer than the queue gets CAN, which ends it.
        if (shell.terminal_owed.appendRest(kind, bytes[accepted..])) return .owed;
        if (shell.terminal_owed.appendRest(.event, "\x18")) return .dropped;
        return error.TerminalSyncRecoveryFailed;
    }
    return if (shell.terminal_owed.append(kind, bytes)) .owed else .dropped;
}

/// Writes what the terminal is owed, if it takes bytes now: no frame is
/// needed for owed bytes to go out (`tests/tla/flow_ledger/OwedQueue.tla`
/// OwedDrains). A hang-up or another write error stays for the next write to
/// report.
pub fn drainOwedBytes(shell: anytype, metrics: *Metrics) void {
    if (shell.terminal_owed.len == 0 or !terminalTakesBytes(shell)) return;
    switch (writeFrameBytes(shell, metrics, "")) {
        .complete => {},
        .partial => |partial| if (partial.err != error.WouldBlock) debug_trace.logf(
            "terminal",
            "owed bytes drain failed owed={d} err={s}",
            .{ shell.terminal_owed.len, @errorName(partial.err) },
        ),
    }
}

/// The terminal to watch for room while a busy one holds back owed bytes,
/// so the loop wakes to drain them; null otherwise, so an idle loop never
/// polls a terminal that is always writable.
pub fn owedOutputHandle(shell: anytype) ?std.posix.fd_t {
    if (shell.terminal_owed.len == 0 or !shell.terminal_owed.would_block) return null;
    return shell.stdout_file.handle;
}

/// Records the part of a frame the terminal took, and whether it stopped
/// because the terminal would block (`terminalTakesBytes`).
fn notePartialFrame(shell: anytype, metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    if (comptime @hasField(@TypeOf(shell.*), "terminal_owed")) {
        shell.terminal_owed.would_block = err == error.WouldBlock;
        // Some of a frame went out: it needs its cleanup.
        if (accepted.len > 0) shell.terminal_owed.frame_cut_open = true;
    }
    return recordPartialFrame(metrics, accepted, err);
}

fn owedBytes(shell: anytype) []const u8 {
    if (comptime !@hasField(@TypeOf(shell.*), "terminal_owed")) return "";
    return shell.terminal_owed.pending();
}

/// True unless the last write stopped because the terminal would block and
/// a poll that does not wait shows it still would. A terminal that hung up
/// counts as ready, so the next write ends fx as a hang-up does.
pub fn terminalTakesBytes(shell: anytype) bool {
    if (!shell.terminal_owed.would_block) return true;
    if (comptime builtin.target.os.tag == .wasi) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = shell.stdout_file.handle, .events = std.posix.POLL.OUT, .revents = 0 }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready == 0) return false;
    shell.terminal_owed.would_block = false;
    return true;
}

fn writeError(shell: anytype, err: anyerror) anyerror {
    return if (terminal_hangup.terminalGone(shell.stdout_file.handle, err)) error.TerminalHungUp else err;
}

/// Owes a cut frame's cleanup to the terminal after what it still owes
/// (`OwedBytes.oweCleanup`), for a frame sink's `owe_bytes`.
pub fn oweFrameBytes(shell: anytype, bytes: []const u8) bool {
    return shell.terminal_owed.oweCleanup(bytes);
}

fn recordPartialFrame(metrics: *Metrics, accepted: []const u8, err: anyerror) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(accepted);
    metrics.ansi_bytes += accepted.len;
    return .{ .partial = .{
        .accepted_bytes = accepted.len,
        .err = err,
    } };
}

fn recordCompleteFrame(metrics: *Metrics, bytes: []const u8) terminal_diff.FrameSinkWriteResult {
    record_tape.recordStdout(bytes);
    metrics.ansi_bytes += bytes.len;
    return .complete;
}

pub fn frameSinkFrom(
    ctx: *anyopaque,
    write_frame: *const fn (*anyopaque, *Metrics, []const u8) terminal_diff.FrameSinkWriteResult,
    owe_bytes: *const fn (*anyopaque, []const u8) bool,
) terminal_diff.FrameSink {
    return .{ .ctx = ctx, .write_frame = write_frame, .owe_bytes = owe_bytes };
}
