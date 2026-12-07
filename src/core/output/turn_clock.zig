//! The thinking row's clocks. The turn clock counts the turn's own work: it
//! stops while the turn waits, on an approval or a question or on a
//! compaction, and when the wait ends it goes on from the time it showed when
//! the wait began. A compaction shows a clock of its own that starts at zero,
//! whatever started it. Nothing here reads a clock; callers pass the time in.
//!
//! `tests/tla/turn_clock/TurnClock.tla` models these rules, and
//! `tests/tla/drivers/turn_clock/driver.ts` walks this file along the model.
//! The file imports only `std` and `compaction_activity.zig` so the driver's
//! lab can build it alone.
const std = @import("std");
/// Public for the driver's lab, which builds this file as its only module.
pub const compaction_activity = @import("compaction_activity.zig");

/// A clock's two marks, in milliseconds. `StreamState` keeps the turn's.
pub const Marks = struct {
    /// When the clock started, moved forward past every finished wait.
    /// 0 means there is no clock.
    started_ms: i64 = 0,
    /// When the current wait began. 0 means the clock is not waiting.
    waiting_since_ms: i64 = 0,
};

/// The turn waits while an approval or a question is open, or while a
/// compaction runs. A compaction's feedback after it ends does not hold the
/// clock (`tests/tla/turn_clock/TurnClock.tla` CompactionTimeExcluded and
/// RunsWhenNothingWaits).
pub fn waits(prompt_open: bool, activity: compaction_activity.Snapshot) bool {
    if (prompt_open) return true;
    const operation = activity.operation orelse return false;
    return operation.active();
}

/// The marks after the caller checked, at `now_ms`, whether the turn waits.
/// A wait starts only on a running turn. When it ends, the start mark moves
/// forward by the wait, so the clock goes on from where it stopped
/// (`tests/tla/turn_clock/TurnClock.tla` TurnClockCountsWork).
pub fn sync(marks: Marks, running: bool, waiting: bool, now_ms: i64) Marks {
    var next = marks;
    if (waiting) {
        if (running and next.waiting_since_ms == 0) next.waiting_since_ms = now_ms;
        return next;
    }
    if (next.waiting_since_ms == 0) return next;
    const waited = now_ms - next.waiting_since_ms;
    if (waited > 0 and next.started_ms > 0) next.started_ms += waited;
    next.waiting_since_ms = 0;
    return next;
}

/// Milliseconds the clock shows at `now_ms`: frozen at the start of a wait,
/// and never below zero when the wall clock moved back. Null when there is no
/// clock or `now_ms` is before its start.
pub fn elapsedMs(marks: Marks, now_ms: i64) ?i64 {
    if (marks.started_ms <= 0 or now_ms < marks.started_ms) return null;
    const reading = if (marks.waiting_since_ms > 0 and marks.waiting_since_ms < now_ms) marks.waiting_since_ms else now_ms;
    return @max(reading - marks.started_ms, 0);
}

/// Whole seconds the clock shows at `now_ms`, or null as for `elapsedMs`.
pub fn seconds(marks: Marks, now_ms: i64) ?i64 {
    return @divTrunc(elapsedMs(marks, now_ms) orelse return null, std.time.ms_per_s);
}

/// A compaction's own clock. It starts when the compaction begins, whatever
/// started it, and runs through every step
/// (`tests/tla/turn_clock/TurnClock.tla` CompactionCountsFromZero).
pub fn compactionMarks(operation: compaction_activity.Operation) Marks {
    return .{ .started_ms = operation.started_at_ms };
}
