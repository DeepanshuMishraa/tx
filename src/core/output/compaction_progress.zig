//! The number on the compaction row, such as the 23 in
//! `• Compacting 23% (53s)`.
//!
//! The notes' own count (`src/core/compactor/progress.zig`) can move only
//! while the model writes them, and a model reads and reasons first: a large
//! conversation can take minutes before its first line. So each summary
//! request first earns a share of the room left on the row for the time it
//! waits, and its notes then fill what remains. The share grows with the wait
//! and stays under half of that room, so the row moves while the model reads
//! without claiming notes that were not written.
//!
//! This module reads no clock and allocates nothing. Every time is handed in.
//! Only time that passed forward counts as waiting, in steps of at most
//! `longest_step_ms`, so a system clock set back takes nothing from the
//! number, and a clock set forward, or a sleep, adds nothing to it. The
//! number is read from the state alone.
//! `tests/tla/compaction_progress/CompactionProgress.tla` models it, and
//! `tests/tla/drivers/compaction_progress/driver.ts` walks it along the
//! model.

const std = @import("std");

/// The highest count of notes the row takes before tx saves them, since 100%
/// shows only while tx saves the summary. The limit is defined here alone:
/// the compactor reports the plain share of the notes, up to 100.
pub const all_notes: u8 = 99;
/// Where the row's number stops before tx saves, in hundredths of a percent.
const top_hundredths: u64 = @as(u64, all_notes) * 100;
/// A wait's share of the room left, in ten-thousandths, approaches this.
const wait_share: u64 = 5_000;
const share_scale: u64 = 10_000;
/// The wait that earns half of `wait_share`.
const wait_half_ms: u64 = 60_000;
/// A longer wait earns no more, which keeps the wait in a `u32`.
const longest_wait_ms: u64 = 24 * std.time.ms_per_hour;
/// The longest step between two times the row is handed that counts as
/// waiting. The UI's tick hands in the time far more often than this, so a
/// longer step is a sleep or a system clock set forward, and it earns
/// nothing.
const longest_step_ms: u64 = 60 * std.time.ms_per_s;

pub const Progress = struct {
    /// What the row showed when the request in flight was sent, in
    /// hundredths of a percent.
    floor: u16 = 0,
    /// The notes' count when that request was sent.
    base: u8 = 0,
    /// The notes' count now, from 0 to 99.
    notes: u8 = 0,
    /// A request is in flight and none of its notes have arrived.
    waiting: bool = false,
    /// How long that request has waited for its first notes, as far as the
    /// row saw time pass.
    waited_ms: u32 = 0,
    /// The time the row was handed last; 0 before the first.
    seen_ms: i64 = 0,

    /// The row is handed the time. Only time that passed forward since the
    /// time before counts as waiting, and only in a step of at most
    /// `longest_step_ms`. So a system clock set back takes nothing from the
    /// number (CountNeverFalls), a clock set forward or a sleep adds nothing
    /// to it (JumpEarnsNothing), and the wait goes on from the new time.
    pub fn observed(self: *Progress, now_ms: i64) void {
        if (self.waiting and now_ms > self.seen_ms) {
            const passed: u64 = @intCast(now_ms -| self.seen_ms);
            if (passed <= longest_step_ms) {
                self.waited_ms = @intCast(@min(self.waited_ms + passed, longest_wait_ms));
            }
        }
        self.seen_ms = now_ms;
    }

    /// A summary request is about to be sent. The row goes on from the
    /// number it shows now (AskKeepsTheCount).
    pub fn asked(self: *Progress, now_ms: i64) void {
        self.observed(now_ms);
        self.floor = self.value();
        self.base = self.notes;
        self.waited_ms = 0;
        self.waiting = true;
    }

    /// The notes' count rose to `percent`. Only a higher count replaces a
    /// lower one, and the request's wait stops earning
    /// (OnlyNotesMoveAfterNotes). Returns whether anything changed.
    pub fn written(self: *Progress, percent: u8, now_ms: i64) bool {
        const count = @min(percent, all_notes);
        if (count <= self.notes) return false;
        self.observed(now_ms);
        self.notes = count;
        self.waiting = false;
        return true;
    }

    /// The row's number, from 0 to 99.
    pub fn shown(self: Progress) u8 {
        return @intCast(self.value() / 100);
    }

    /// The number in hundredths of a percent. One division, so that with no
    /// wait it is exactly the notes' count (ExactWithoutWaiting).
    fn value(self: Progress) u16 {
        const floor: u64 = self.floor;
        const room = top_hundredths - floor;
        const head = self.waitShare();
        const span: u64 = all_notes - self.base;
        if (span == 0) return @intCast(floor + room * head / share_scale);
        const fresh: u64 = self.notes - self.base;
        return @intCast(floor + room * (head * span + (share_scale - head) * fresh) / (share_scale * span));
    }

    /// The share of the room left that the request in flight has earned by
    /// waiting. It stays under `wait_share` (WaitIsBounded).
    fn waitShare(self: Progress) u64 {
        const waited: u64 = self.waited_ms;
        return wait_share * waited / (waited + wait_half_ms);
    }
};
