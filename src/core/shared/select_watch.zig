//! A watch task that lets a `std.Io.Select` race one operation against
//! cancellation and a deadline without cancelling a running task when the
//! operation finishes first.
//!
//! Cancelling a task that is still running makes `std.Io.Threaded` signal the
//! worker thread running it, and the signal can arrive after that thread has
//! moved on to another task and interrupt that task's system call. So the
//! watch never needs a cancel on the operation's normal path: its owner calls
//! `finish`, which stops the watch and takes its result, and the select is
//! left with nothing to cancel.

const std = @import("std");

pub const Outcome = enum { stopped, cancelled, deadline };

const poll_interval: std.Io.Timeout = .{ .duration = .{
    .raw = .fromMilliseconds(5),
    .clock = .awake,
} };

/// A watch over `Condition`, which must declare `fn cancelled(Condition) bool`
/// and `fn expired(Condition, std.Io) bool`. The select running it must have a
/// `watch: std.Io.Cancelable!Outcome` event.
pub fn Watch(comptime Condition: type) type {
    return struct {
        stopped: std.Io.Event = .unset,

        const Self = @This();

        /// The watch task: `select.concurrent(.watch, W.run, .{ &watch, io, condition })`.
        /// Returns `.cancelled` or `.deadline` when the condition fires, and
        /// `.stopped` after `stop` or `finish`. Cancellation is checked first.
        pub fn run(watch: *Self, io: std.Io, condition: Condition) std.Io.Cancelable!Outcome {
            while (true) {
                if (condition.cancelled()) return .cancelled;
                if (condition.expired(io)) return .deadline;
                watch.stopped.waitTimeout(io, poll_interval) catch |err| switch (err) {
                    error.Timeout => continue,
                    error.Canceled => |e| return e,
                };
                return .stopped;
            }
        }

        /// Makes the watch return `.stopped` promptly. Call before cancelling a
        /// select whose operation must be interrupted, so the cancel finds the
        /// watch finished or about to finish.
        pub fn stop(watch: *Self, io: std.Io) void {
            watch.stopped.set(io);
        }

        /// Stops the watch, takes its event, and leaves `select` with nothing to
        /// cancel. Call only when every other event has been taken, so the
        /// watch's event is the one outstanding.
        pub fn finish(watch: *Self, select: anytype) void {
            watch.stop(select.io);
            const event = select.queue.getOneUncancelable(select.io) catch |err| switch (err) {
                // Only Select.cancel and cancelDiscard close the queue, and they
                // leave nothing outstanding.
                error.Closed => return,
            };
            std.debug.assert(event == .watch);
            std.debug.assert(select.cancel() == null);
        }
    };
}

const TestCondition = struct {
    flag: *const std.atomic.Value(bool),
    deadline_ns: ?i96 = null,

    pub fn cancelled(condition: TestCondition) bool {
        return condition.flag.load(.acquire);
    }

    pub fn expired(condition: TestCondition, io: std.Io) bool {
        const deadline = condition.deadline_ns orelse return false;
        return std.Io.Clock.awake.now(io).nanoseconds >= deadline;
    }
};
