const std = @import("std");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

const poll_interval_ms = 10;

/// Waits until `child` exits or `deadline` passes. On timeout it returns
/// `error.Timeout` and leaves the child running: the caller stops it with
/// `killAndReap`.
pub fn waitWithDeadline(
    child: *std.process.Child,
    deadline: std.Io.Clock.Timestamp,
) !std.process.Child.Term {
    const io = io_mod.getIo();
    while (true) {
        if (try reapExited(child)) |term| return term;

        const now = std.Io.Clock.Timestamp.now(io, .awake);
        if (!std.Io.Clock.Timestamp.compare(now, .lt, deadline)) return error.Timeout;
        // std has no timed wait for a child, and every caller caps the wait at a few seconds.
        try std.Io.sleep(io, .fromMilliseconds(poll_interval_ms), .awake);
    }
}

/// Kills a child that is still running and reaps it, so no owned process
/// outlives the caller. `Child.kill` sends SIGTERM and then waits without a
/// bound, so a child that ignores SIGTERM would block forever. SIGKILL cannot
/// be ignored, so the blocking wait below returns.
pub fn killAndReap(child: *std.process.Child, label: []const u8) void {
    const pid = child.id orelse return;
    std.posix.kill(pid, std.posix.SIG.KILL) catch |err| switch (err) {
        // ESRCH: no such process, so nothing is left to kill and waitpid returns at once.
        error.ProcessNotFound => {},
        // Any other failure could leave the wait blocked forever, so the child is not waited for.
        else => {
            debug_trace.logf("process", "{s} child kill failed pid={d} err={s}", .{ label, pid, @errorName(err) });
            return;
        },
    };
    reapBlocking(pid);
    child.id = null;
}

/// Waits without a bound until `pid` is reaped, and asks again while the
/// wait is interrupted. Only for a child that is sure to end, such as one
/// sent SIGKILL.
pub fn reapBlocking(pid: std.posix.pid_t) void {
    var system: BlockingWaitpid = .{};
    reapBlockingWith(pid, &system);
}

/// `waiter.waitpid(pid, status)` makes one blocking call. Tests pass a fake
/// waiter.
fn reapBlockingWith(pid: std.posix.pid_t, waiter: anytype) void {
    while (true) {
        var status: c_int = undefined;
        const reply = waiter.waitpid(pid, &status);
        if (reply.waited == -1 and reply.err == .INTR) continue;
        return;
    }
}

const BlockingWaitpid = struct {
    fn waitpid(_: *BlockingWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        const waited = std.c.waitpid(pid, status, 0);
        return .{ .waited = waited, .err = std.posix.errno(waited) };
    }
};

const WaitStep = enum { retry, still_running, exited, failed };

/// Decides what one non-blocking waitpid call means. `waited` is its return
/// value and `err` its errno, which is SUCCESS unless `waited` is -1.
fn classifyWaitpid(pid: std.posix.pid_t, waited: std.posix.pid_t, err: std.posix.E) WaitStep {
    if (waited == pid) return .exited;
    if (waited == 0) return .still_running;
    if (waited == -1 and err == .INTR) return .retry;
    return .failed;
}

/// One waitpid call and the errno it set. `err` is read right after the call.
pub const WaitpidResult = struct {
    waited: std.posix.pid_t,
    err: std.posix.E,
};

/// The waiter that makes the real non-blocking waitpid call.
pub const SystemWaitpid = struct {
    pub fn waitpid(_: *SystemWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        const waited = std.c.waitpid(pid, status, std.c.W.NOHANG);
        return .{ .waited = waited, .err = std.posix.errno(waited) };
    }
};

fn reapExited(child: *std.process.Child) !?std.process.Child.Term {
    var system: SystemWaitpid = .{};
    return reapExitedWith(child, &system);
}

pub const PollResult = enum { still_running, exited, failed };

/// Asks without blocking whether `pid` has exited, and asks again while the
/// call is interrupted. On `.exited` the child is reaped and `status` holds
/// how it ended. `waiter.waitpid(pid, status)` makes one call; tests pass a
/// fake waiter.
pub fn pollExit(pid: std.posix.pid_t, status: *c_int, waiter: anytype) PollResult {
    while (true) {
        const reply = waiter.waitpid(pid, status);
        switch (classifyWaitpid(pid, reply.waited, reply.err)) {
            .retry => continue,
            .still_running => return .still_running,
            .exited => return .exited,
            .failed => return .failed,
        }
    }
}

fn reapExitedWith(child: *std.process.Child, waiter: anytype) !?std.process.Child.Term {
    const pid = child.id orelse return error.WaitFailed;
    var status: c_int = undefined;
    switch (pollExit(pid, &status, waiter)) {
        .still_running => return null,
        .failed => return error.WaitFailed,
        .exited => {
            child.id = null;
            return termFromStatus(status);
        },
    }
}

fn termFromStatus(status: c_int) std.process.Child.Term {
    const raw_status: u32 = @bitCast(status);
    return if (std.c.W.IFEXITED(raw_status))
        .{ .exited = std.c.W.EXITSTATUS(raw_status) }
    else if (std.c.W.IFSIGNALED(raw_status))
        .{ .signal = std.c.W.TERMSIG(raw_status) }
    else if (std.c.W.IFSTOPPED(raw_status))
        .{ .stopped = std.c.W.STOPSIG(raw_status) }
    else
        .{ .unknown = raw_status };
}

/// Replays a fixed list of waitpid replies. Past the end it reports ECHILD,
/// which reapExitedWith treats as a failure, so a loop that asks too often fails.
const FakeWaitpid = struct {
    replies: []const WaitpidResult,
    exit_status: c_int = 0,
    calls: usize = 0,

    fn waitpid(self: *FakeWaitpid, pid: std.posix.pid_t, status: *c_int) WaitpidResult {
        _ = pid;
        self.calls += 1;
        if (self.calls > self.replies.len) return .{ .waited = -1, .err = .CHILD };
        status.* = self.exit_status;
        return self.replies[self.calls - 1];
    }
};
