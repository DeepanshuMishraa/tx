//! The gray metadata lines of the Ctrl+O full transcript: when something
//! happened, and for a model call what it cost and the id its provider gave
//! it. Pure formatting; the screen places the lines.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const local_time = @import("../shared/local_time.zig");
const types = @import("../shared/types.zig");

/// The topic of the full-only notice that carries one model call record,
/// live and when a saved session is replayed.
pub const model_call_topic = "model call";

/// `10:42:07`, the local clock time of `timestamp_ms`. Null for timestamps
/// outside the supported range or when `buf` is too small.
pub fn formatClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    return fmt_rt.bufPrint(buf, "{d:0>2}:{d:0>2}:{d:0>2}", .{ reading.hour, reading.minute, reading.second }) catch null;
}

/// `Nov 4 10:42:07`, the local date and clock time of `timestamp_ms`.
pub fn formatDateClock(buf: []u8, timestamp_ms: i64) ?[]const u8 {
    if (timestamp_ms <= 0) return null;
    const reading = local_time.local(timestamp_ms) orelse return null;
    const month = @tagName(reading.month);
    return fmt_rt.bufPrint(buf, "{c}{s} {d} {d:0>2}:{d:0>2}:{d:0>2}", .{
        std.ascii.toUpper(month[0]),
        month[1..],
        reading.day,
        reading.hour,
        reading.minute,
        reading.second,
    }) catch null;
}

/// The time a line shows: its clock, with the date first when its local
/// day isn't that of `previous_ms`, the line before it. With no line before
/// it to go by, the clock alone.
pub fn formatLineTime(buf: []u8, timestamp_ms: i64, previous_ms: ?i64) ?[]const u8 {
    const previous = previous_ms orelse return formatClock(buf, timestamp_ms);
    const day = local_time.local(timestamp_ms) orelse return null;
    const before = local_time.local(previous) orelse return formatClock(buf, timestamp_ms);
    const same_day = day.year == before.year and day.month == before.month and day.day == before.day;
    return if (same_day) formatClock(buf, timestamp_ms) else formatDateClock(buf, timestamp_ms);
}

/// `0.4 s`, `41.8 s`, `2m 44s`, `1h 3m`.
pub fn writeDuration(writer: *std.Io.Writer, elapsed_ms: u64) !void {
    if (elapsed_ms < std.time.ms_per_min) {
        return fmt_rt.print(writer, "{d}.{d} s", .{ elapsed_ms / std.time.ms_per_s, elapsed_ms % std.time.ms_per_s / 100 });
    }
    const seconds = elapsed_ms / std.time.ms_per_s;
    if (seconds < std.time.s_per_hour) return fmt_rt.print(writer, "{d}m {d}s", .{ seconds / 60, seconds % 60 });
    return fmt_rt.print(writer, "{d}h {d}m", .{ seconds / std.time.s_per_hour, seconds % std.time.s_per_hour / 60 });
}

/// `33,542`.
pub fn writeCount(writer: *std.Io.Writer, count: u64) !void {
    var digits: [20]u8 = undefined;
    const text = fmt_rt.bufPrint(&digits, "{d}", .{count}) catch unreachable;
    for (text, 0..) |digit, index| {
        if (index > 0 and (text.len - index) % 3 == 0) try writer.writeByte(',');
        try writer.writeByte(digit);
    }
}

/// What a call line says when the provider sent no id, so a missing one
/// reads as missing rather than left out.
const no_generation_id = "no gen ID returned";

/// The model's name without its provider: `claude-opus-4.8`.
fn bareModel(model: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, model, '/') orelse return model;
    return model[slash + 1 ..];
}

/// The text after a call record's time. A finished call is one line:
/// `claude-opus-4.8 · 2.1 s · in 1,204 · out 188 · gen_01…`, with what the
/// call was for when it wasn't the turn's own, and the try that worked after
/// failed ones. A failed call is two: what failed, with the try fx sends the
/// request again as in the status line's words, then where it went. A call
/// fx sends again on its own names its failure as the status row did,
/// `Gateway error · retrying (try 2)`, and the second line names the
/// failure's kind after the model.
pub fn writeModelCallText(writer: *std.Io.Writer, record: types.ModelCallRecord) !void {
    const model = bareModel(record.model);
    if (record.outcome == .failed) {
        const failure = record.failure orelse "request failed";
        const cause = retryCause(record);
        if (cause) |words| try writer.writeAll(words) else try writeFailureLabel(writer, failure);
        if (record.next_try) |try_number| try fmt_rt.print(writer, " · retrying (try {d})", .{try_number});
        try fmt_rt.print(writer, "\n{s} · {s}", .{ record.provider, model });
        if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
        if (cause != null) {
            try writer.writeAll(" · ");
            try writeFailureLabel(writer, failure);
        }
        // The server's wait, in its own words: only the first line says
        // whether fx sent the request again, and fx waits 30 s at most.
        if (record.retry_after_s) |seconds| try fmt_rt.print(writer, " · server asked to wait {d} s", .{seconds});
        try writer.writeAll(" · ");
        try writer.writeAll(record.generation_id orelse no_generation_id);
        return;
    }
    try writer.writeAll(model);
    if (record.served_by) |served_by| try fmt_rt.print(writer, " via {s}", .{served_by});
    try writer.writeAll(" · ");
    try writeDuration(writer, record.elapsed_ms);
    if (record.input_tokens) |count| {
        try writer.writeAll(" · in ");
        try writeCount(writer, count);
    }
    if (record.output_tokens) |count| {
        try writer.writeAll(" · out ");
        try writeCount(writer, count);
    }
    if (record.recovered_on_try) |try_number| try fmt_rt.print(writer, " · recovered on try {d}", .{try_number});
    try fmt_rt.print(writer, " · {s}", .{record.generation_id orelse no_generation_id});
    if (record.outcome == .cancelled) try writer.writeAll(" · cancelled");
    if (record.purpose != .turn) try fmt_rt.print(writer, " ({s})", .{purposeLabel(record.purpose)});
}

/// The status row's words a failed call fx sends again on its own shows in
/// place of its failure: only beside `next_try`, and only text a call
/// record may show (`types.validModelCallText`), so no escape reaches the
/// screen whoever wrote the record.
fn retryCause(record: types.ModelCallRecord) ?[]const u8 {
    if (record.next_try == null) return null;
    const cause = record.retry_cause orelse return null;
    return if (types.validModelCallText(cause)) cause else null;
}

/// How Ctrl+O shows a call record live and in a replay. A failed call that
/// fx sends again on its own is a warning; only a failure it does not send
/// again is an error.
pub fn modelCallTone(record: types.ModelCallRecord) types.NoticeTone {
    if (record.outcome != .failed) return .neutral;
    return if (record.next_try != null) .warning else .@"error";
}

fn purposeLabel(purpose: types.ModelCallPurpose) []const u8 {
    return switch (purpose) {
        .turn => "turn",
        .compaction => "compaction",
    };
}

/// A step's call records, split where Ctrl+O shows them.
pub const StepCalls = struct {
    /// Before the step's text: failed attempts, and calls made for the step
    /// ahead of the one that wrote it, such as a compaction.
    before: []const types.ModelCallRecord = &.{},
    /// After the step's text: the call that wrote it.
    after: []const types.ModelCallRecord = &.{},
    /// Every record of the step: `before`, then `after`.
    all: []const types.ModelCallRecord = &.{},
};

/// The records of step `step` from a turn's records in step order, split at
/// the step's text: the call that wrote it and every call after it show
/// under it, as they did live (`tests/tla/full_detail/FullDetailOrder.tla`
/// ReplayMatchesSaved).
pub fn stepModelCalls(records: []const types.ModelCallRecord, step: usize) StepCalls {
    var start: usize = 0;
    while (start < records.len and records[start].after_tool_step_count < step) start += 1;
    var end = start;
    while (end < records.len and records[end].after_tool_step_count == step) end += 1;
    const own = records[start..end];
    const writer = textWriter(own) orelse return .{ .before = own, .all = own };
    return .{ .before = own[0..writer], .after = own[writer..], .all = own };
}

/// The call whose text a step kept: the last one that showed text, since an
/// attempt's text gives way only to the text of a later one
/// (`StreamChunkContext.interruption_source_or`). With none, the last call,
/// unless it failed and so wrote nothing. A failed call that showed text,
/// such as a blocked reply, shows under its text like any other.
fn textWriter(own: []const types.ModelCallRecord) ?usize {
    var index = own.len;
    while (index > 0) {
        index -= 1;
        if (own[index].showed_text) return index;
    }
    if (own.len == 0 or own[own.len - 1].outcome == .failed) return null;
    return own.len - 1;
}

/// The try a saved failed turn call's request was sent again as: the next
/// turn call of its step says so when fx made it on its own
/// (`resent_as_try`). Null when the user sent it again, when nothing did, and
/// for every other record.
pub fn savedNextTry(records: []const types.ModelCallRecord, index: usize) ?u32 {
    const later = nextTurnCall(records, index) orelse return null;
    return later.resent_as_try;
}

/// The status row's words for the failure of a saved failed turn call that
/// fx sent again on its own, from the same later call as `savedNextTry`
/// (`resent_cause`). Null wherever `savedNextTry` is, and when that call
/// names none, as an older fx's does.
pub fn savedRetryCause(records: []const types.ModelCallRecord, index: usize) ?[]const u8 {
    const later = nextTurnCall(records, index) orelse return null;
    if (later.resent_as_try == null) return null;
    return later.resent_cause;
}

/// The turn call after a failed turn call, in the same step.
fn nextTurnCall(records: []const types.ModelCallRecord, index: usize) ?types.ModelCallRecord {
    const record = records[index];
    if (record.outcome != .failed or record.purpose != .turn) return null;
    for (records[index + 1 ..]) |later| {
        if (later.after_tool_step_count != record.after_tool_step_count) return null;
        if (later.purpose == .turn) return later;
    }
    return null;
}

/// A failure kind's name as words: `rate_limited` reads `rate limited`.
fn writeFailureLabel(writer: *std.Io.Writer, kind: []const u8) !void {
    for (kind) |byte| try writer.writeByte(if (byte == '_') ' ' else byte);
}
