//! A wait on a condition until a state holds, whose limit counts from the
//! call. A condition is broadcast for every change its owner makes, so a wait
//! for one state also wakes for changes that leave that state as it was. A
//! duration passed to each of those waits starts again at each wake, and a
//! wait that unrelated changes keep waking never runs out. `waitUntil` turns
//! the limit into a deadline once, before its first wait.

const std = @import("std");
const builtin = @import("builtin");

/// Test builds only: called with the condition, under its mutex, just before
/// each wait, so a test's waker can broadcast while the wait waits. A test
/// that sets it puts back null before it returns.
pub var test_before_wait: if (builtin.is_test) std.atomic.Value(?*const fn (*std.Io.Condition) void) else void = if (builtin.is_test) .init(null) else {};

/// Waits on `condition`, with `mutex` held, until `ready.done()` is true or
/// `limit` passes. Returns true when the state holds at the call or after a
/// wake, and false once the limit passes. `ready` is a value with a `done`
/// method that reads the state under `mutex`. The limit counts from this
/// call, not from each wake. At the limit it does not look again: every
/// change of the state comes with a broadcast, so a change without one is a
/// bug of the condition's owner, and a test then shows it. `error.Canceled`
/// when the task that waits is cancelled.
pub fn waitUntil(io: std.Io, condition: *std.Io.Condition, mutex: *std.Io.Mutex, limit: std.Io.Timeout, ready: anytype) std.Io.Cancelable!bool {
    const deadline = limit.toDeadline(io);
    while (!ready.done()) {
        if (comptime builtin.is_test) if (test_before_wait.load(.acquire)) |hook| hook(condition);
        condition.waitTimeout(io, mutex, deadline) catch |err| switch (err) {
            error.Timeout => return false,
            error.Canceled => |e| return e,
        };
    }
    return true;
}

const Flag = struct {
    value: *const bool,
    pub fn done(self: Flag) bool {
        return self.value.*;
    }
};
