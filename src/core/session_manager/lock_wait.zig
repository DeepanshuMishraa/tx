//! How long a contender for a held flock keeps trying: until its budget has
//! passed on the monotonic clock, however long each sleep between tries
//! really lasted (D38). A loaded machine or a background process can stretch
//! every short sleep many times over, so counting sleeps would stretch the
//! wait as much. Pure (`RULES.md` R1.5): the caller reads the clock, tries
//! the lock, and sleeps.

const std = @import("std");

/// What a contender does after a failed try.
const Step = union(enum) {
    /// Sleep this many milliseconds, then try again.
    sleep_ms: u64,
    /// The budget is spent: the lock is busy.
    give_up,
};

pub const Wait = struct {
    /// How long the whole wait may last; 0 tries once.
    budget_ms: u64,
    /// How long one sleep between tries asks for. Must not be 0.
    retry_ms: u64,
};

/// The step after a failed try made `elapsed_ms` after the first one, with
/// `sleeps` sleeps done before it.
pub fn afterFailedTry(wait: Wait, elapsed_ms: u64, sleeps: u64) Step {
    std.debug.assert(wait.retry_ms > 0);
    if (elapsed_ms >= wait.budget_ms) return .give_up;
    // A clock that stopped never reaches the budget, so the wait also ends
    // after as many sleeps as fit in it when each lasts exactly `retry_ms`.
    if (sleeps *| wait.retry_ms >= wait.budget_ms) return .give_up;
    return .{ .sleep_ms = @min(wait.retry_ms, wait.budget_ms - elapsed_ms) };
}

/// Whole milliseconds from `started` to `now`; 0 when `now` reads earlier.
pub fn elapsedMs(started: std.Io.Timestamp, now: std.Io.Timestamp) u64 {
    const nanoseconds = started.durationTo(now).nanoseconds;
    if (nanoseconds <= 0) return 0;
    return std.math.cast(u64, @divTrunc(nanoseconds, std.time.ns_per_ms)) orelse std.math.maxInt(u64);
}
