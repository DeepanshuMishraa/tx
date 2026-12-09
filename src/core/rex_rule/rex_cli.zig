//! The real Rex for the resume rule: runs the `rex` command. Every call has a
//! deadline and a cancel flag. Each child leads its own process group, and every
//! exit path kills that group and reaps the child before the call returns.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const process_group = @import("../shared/process_group.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const apply = @import("apply.zig");
const process_tree = @import("../execution/process_tree.zig");
const records = @import("records.zig");

pub const default_deadline_ms: u64 = 5000;

const trace_scope = "rex_rule";
const poll_step_ms: u64 = 20;
const read_buf_bytes = 4096;
const max_stdout_bytes = records.max_answer_bytes;

pub const Cli = struct {
    rex_path: []const u8,
    block: []const u8,
    deadline_ms: u64 = default_deadline_ms,
    cancel: *std.atomic.Value(bool),

    pub fn rex(self: *Cli) apply.Rex {
        return .{
            .ctx = self,
            .records = recordsFn,
            .check = checkFn,
            .reload = reloadFn,
            .pause = pauseFn,
        };
    }

    fn from(ctx: *anyopaque) *Cli {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordsFn(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "block", "call", "-b", self.block, "program_resume_records" };
        const cap = @min(out.len, max_stdout_bytes);
        return self.capture(&argv, out[0..cap]);
    }

    fn checkFn(ctx: *anyopaque, init_path: []const u8) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "check", init_path };
        return self.exitsOk(&argv);
    }

    fn reloadFn(ctx: *anyopaque) bool {
        const self = from(ctx);
        const argv = [_][]const u8{ self.rex_path, "config", "reload" };
        return self.exitsOk(&argv);
    }

    fn pauseFn(ctx: *anyopaque, ms: u64) bool {
        const self = from(ctx);
        var remaining = ms;
        while (true) {
            if (self.cancel.load(.acquire)) return false;
            if (remaining == 0) return true;
            const step: u64 = @min(remaining, poll_step_ms);
            // Rex reads tx's report on its own schedule and sends no event, so tx waits
            // between asks, in short steps so a cancel at exit stops it at once.
            io_mod.sleep(step * std.time.ns_per_ms);
            remaining -= step;
        }
    }

    fn exitsOk(self: *Cli, argv: []const []const u8) bool {
        var buf: [max_stdout_bytes]u8 = undefined;
        return self.capture(argv, &buf) != null;
    }

    /// Runs `argv` with stdout piped, and returns stdout when the exit code is 0
    /// and stdout fits in `out`. Otherwise returns null. The watcher runs until
    /// the child has exited, so a rex that closes stdout and then hangs is still
    /// stopped. Every path kills the child's process group and reaps the child.
    fn capture(self: *Cli, argv: []const []const u8, out: []u8) ?[]const u8 {
        const io = io_mod.getIo();
        const spawned = process_group.spawn(io, .{
            .argv = argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .{}) catch |err| {
            traceFailure("spawn", err);
            return null;
        };
        var child = spawned.child;
        defer reap(io, &child);
        defer process_group.release(spawned.slot);

        const pid = child.id orelse return null;
        const stdout = child.stdout orelse return null;
        const budget_ms: i64 = std.math.cast(i64, self.deadline_ms) orelse std.math.maxInt(i64);
        var watch: Watch = .{
            .pid = pid,
            .deadline_at_ms = io_mod.awakeMilliTimestamp() +| budget_ms,
            .cancel = self.cancel,
        };
        var watcher = io.concurrent(Watch.run, .{&watch}) catch |err| {
            traceFailure("watch task", err);
            return null;
        };
        const bytes = readBounded(io, stdout, out);
        if (bytes == null) killGroup(pid);
        waitForLeader(pid);
        watch.done.store(true, .release);
        watcher.await(io);

        killGroup(pid);
        const captured = bytes orelse return null;
        const term = child.wait(io) catch |err| {
            traceFailure("wait", err);
            return null;
        };
        return switch (term) {
            .exited => |code| if (code == 0) captured else null,
            .signal, .stopped, .unknown => null,
        };
    }
};

/// Kills the child's process group when the deadline passes or the cancel flag
/// turns true. It runs as its own task until the caller sets `done`, so it also
/// stops a child that closed stdout and then hangs. The caller awaits it before
/// the group is killed again, so no pid is signalled after it was reaped.
const Watch = struct {
    pid: std.process.Child.Id,
    deadline_at_ms: i64,
    cancel: *const std.atomic.Value(bool),
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *Watch) void {
        while (!self.done.load(.acquire)) {
            if (self.cancel.load(.acquire) or io_mod.awakeMilliTimestamp() >= self.deadline_at_ms) {
                killGroup(self.pid);
                return;
            }
            // A blocked read has no deadline of its own, so this watcher checks the clock and
            // the cancel flag every step, like the DeadlineWatch in app_agent_runtime.zig.
            io_mod.sleep(poll_step_ms * std.time.ns_per_ms);
        }
    }
};

/// Waits until the child has exited, without collecting it, so its pid and its
/// process group id stay reserved until `capture` reaps it. When the wait fails,
/// the group is killed instead, so the child cannot outlive the call.
fn waitForLeader(pid: std.process.Child.Id) void {
    if (process_tree.waitUntilExitedUncollected(pid)) |_| {} else |err| {
        traceFailure("wait for the leader", err);
        killGroup(pid);
    }
}

/// Kills every process in the group that the child leads. The child was spawned
/// with `pgid = 0`, so the group id is the child's pid. ESRCH means the group is gone.
fn killGroup(pid: std.process.Child.Id) void {
    std.posix.kill(-pid, std.posix.SIG.KILL) catch |err| switch (err) {
        // macOS returns EPERM for a group whose only member has exited but is not reaped yet.
        error.ProcessNotFound, error.PermissionDenied => {},
        else => traceFailure("kill group", err),
    };
}

/// Ends the call's process group, then reaps the child. A child that was already
/// waited for has no id, so the group is not signalled after its pid is free.
fn reap(io: std.Io, child: *std.process.Child) void {
    if (child.id) |pid| killGroup(pid);
    child.kill(io);
}

/// Reads at most `out.len` bytes. Null when the answer is longer, or on a read error.
fn readBounded(io: std.Io, file: std.Io.File, out: []u8) ?[]const u8 {
    var read_buf: [read_buf_bytes]u8 = undefined;
    var reader = file.readerStreaming(io, &read_buf);
    const got = reader.interface.readSliceShort(out) catch |err| {
        traceFailure("read", err);
        return null;
    };
    if (got < out.len) return out[0..got];
    _ = reader.interface.takeByte() catch |err| switch (err) {
        error.EndOfStream => return out[0..got],
        else => {
            traceFailure("read", err);
            return null;
        },
    };
    debug_trace.logf(trace_scope, "rex output over the cap bytes={d}", .{out.len});
    return null;
}

fn traceFailure(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "rex call failed step={s} error={s}", .{ step, @errorName(err) });
}

const CancelLater = struct {
    cancel: *std.atomic.Value(bool),

    fn run(self: *CancelLater) void {
        // Paces the cancel so it lands while the call waits; the test asserts the return time, not this delay.
        io_mod.sleep(100 * std.time.ns_per_ms);
        self.cancel.store(true, .release);
    }
};
