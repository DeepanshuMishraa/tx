//! When a running shell command's result asks the model to check the command,
//! and whether a wait ended past the quiet limit after seeing the command
//! under it. A command that prints nothing for the quiet limit may have hung,
//! or may be a server or watcher at rest; tx never stops it and never cuts a
//! requested wait short for quiet, so the wait runs to its ceiling, command
//! exit, or steering yield.
//!
//! Every time is an argument, so tests choose the clock. The module imports
//! only `std`. `tests/tla/managed_execution/QuietWait.tla` models it, and
//! `tests/tla/drivers/managed_execution/` walks it along that model.

const std = @import("std");

/// How long a command may print nothing before its result asks the model to
/// check it.
pub const default_limit_ms: u64 = 2 * std.time.ms_per_min;

/// The shortest limit `TX_TEST_SHELL_QUIET_NOTICE_MS` may set.
pub const min_test_limit_ms: u64 = 100;

/// One wait on a running command, such as an `interact` call.
pub const Wait = struct {
    started_ms: i64,
    /// The wait's ceiling, its `yield_time_ms`.
    ceiling_ms: u64,
    /// The wait has seen the command under the quiet limit (at start or after
    /// new output), so if it ends past the limit that counts as one crossing.
    /// A wait that begins past the limit stays unarmed until new output
    /// brings the command back under it, so a later wait in the same quiet
    /// spell does not cross again.
    armed: bool,
};

pub const End = enum {
    /// The wait ran its whole ceiling.
    ceiling,
};

pub const Poll = struct {
    wait: Wait,
    end: ?End,
    crossed: bool,
};

/// How long the command has printed nothing: from its last output, or from
/// its start when it has printed nothing yet. A clock that moves back reads
/// as no time.
pub fn quietMs(now_ms: i64, last_output_ms: i64) u64 {
    return elapsedMs(last_output_ms, now_ms);
}

/// How long the command has run.
fn runningMs(now_ms: i64, started_ms: i64) u64 {
    return elapsedMs(started_ms, now_ms);
}

/// The result asks the model to check the command.
fn noticeDue(quiet_ms: u64, limit_ms: u64) bool {
    return quiet_ms >= limit_ms;
}

/// Whether a quiet command's process tree showed new CPU or write activity
/// since the previous check.
pub const Activity = struct {
    cpu: bool = false,
    writes: bool = false,
};

/// Short description placed after the quiet duration when the command's
/// process tree is still active; null when no CPU or write growth was seen.
pub fn activityDetail(activity: Activity) ?[]const u8 {
    if (activity.cpu and activity.writes) return "still active (using CPU and writing files)";
    if (activity.cpu) return "still active (using CPU)";
    if (activity.writes) return "still active (writing files)";
    return null;
}

/// What a result for a running command says about its time.
pub const Times = struct {
    running_ms: u64,
    quiet_ms: u64,
    notice: bool,
};

/// The time fields of a result: only a running command has them.
pub fn timesFor(running: bool, now_ms: i64, started_ms: i64, last_output_ms: i64, limit_ms: u64) ?Times {
    if (!running) return null;
    const quiet_ms = quietMs(now_ms, last_output_ms);
    return .{
        .running_ms = runningMs(now_ms, started_ms),
        .quiet_ms = quiet_ms,
        .notice = noticeDue(quiet_ms, limit_ms),
    };
}

pub fn beginWait(now_ms: i64, last_output_ms: i64, ceiling_ms: u64, limit_ms: u64) Wait {
    return .{
        .started_ms = now_ms,
        .ceiling_ms = ceiling_ms,
        .armed = !noticeDue(quietMs(now_ms, last_output_ms), limit_ms),
    };
}

/// Whether a wait ending at `now_ms` counts as a quiet crossing: it saw the
/// command under the limit (`armed`) and the command is at or past the limit.
pub fn crossedAt(wait: Wait, now_ms: i64, last_output_ms: i64, limit_ms: u64) bool {
    return wait.armed and noticeDue(quietMs(now_ms, last_output_ms), limit_ms);
}

/// One look at a running command during a wait: the wait as it now stands,
/// whether it reached its ceiling, and whether that end is a crossing.
pub fn poll(wait: Wait, now_ms: i64, last_output_ms: i64, limit_ms: u64) Poll {
    const due = noticeDue(quietMs(now_ms, last_output_ms), limit_ms);
    var next = wait;
    if (!due) next.armed = true;
    if (elapsedMs(wait.started_ms, now_ms) >= wait.ceiling_ms) {
        return .{
            .wait = next,
            .end = .ceiling,
            .crossed = crossedAt(next, now_ms, last_output_ms, limit_ms),
        };
    }
    return .{ .wait = next, .end = null, .crossed = false };
}

/// The quiet limit: the default, or the value of
/// `TX_TEST_SHELL_QUIET_NOTICE_MS` when it is a whole number of milliseconds
/// from `min_test_limit_ms` to the default.
pub fn limitFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_limit_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_limit_ms;
    if (parsed < min_test_limit_ms or parsed > default_limit_ms) return default_limit_ms;
    return parsed;
}

fn elapsedMs(from_ms: i64, to_ms: i64) u64 {
    if (to_ms <= from_ms) return 0;
    return @intCast(to_ms - from_ms);
}
