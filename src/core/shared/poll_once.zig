//! One `poll` call that hands a signal back to its caller.
//!
//! Zig's `std.posix.poll` calls `poll` again with the same full timeout after
//! each signal, so a stream of signals, such as SIGWINCH from terminal
//! resizes, can hold a wait far past the deadline its loop worked out. A loop
//! that waits against a deadline calls `pollOnce` instead and, on
//! `.interrupted`, works out the time left from its deadline again (R2.3).

const std = @import("std");
const posix = std.posix;

pub const Outcome = enum { ready, timed_out, interrupted };

/// Waits at most `timeout_ms` for an event on `fds`, in one `poll` call. A
/// negative timeout waits not at all, never forever. Errors are the ones
/// `std.posix.poll` returns.
pub fn pollOnce(fds: []posix.pollfd, timeout_ms: i64) posix.PollError!Outcome {
    const fds_count = std.math.cast(posix.nfds_t, fds.len) orelse return error.SystemResources;
    const timeout: i32 = @intCast(std.math.clamp(timeout_ms, 0, std.math.maxInt(i32)));
    const rc = posix.system.poll(fds.ptr, fds_count, timeout);
    return switch (posix.errno(rc)) {
        .SUCCESS => if (rc == 0) .timed_out else .ready,
        .INTR => .interrupted,
        .NOMEM => error.SystemResources,
        else => |err| posix.unexpectedErrno(err),
    };
}
