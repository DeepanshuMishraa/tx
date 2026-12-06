//! T3 run state and usage for the terminal's native turn presentation.
const std = @import("std");
const types = @import("../shared/types.zig");
const token_estimate = @import("../shared/token_estimate.zig");
const Value = std.json.Value;

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

const equal = std.mem.eql;

pub fn activeRun(projection: Value) Value {
    for (array(field(projection, "runs"))) |run| {
        const status = string(field(run, "status"));
        if (running(status)) return run;
    }
    return .null;
}

fn running(status: []const u8) bool {
    return equal(u8, status, "preparing") or equal(u8, status, "starting") or
        equal(u8, status, "running") or equal(u8, status, "waiting");
}

pub const Visibility = enum { transcript, queued, steering, steered, hidden };

pub const Message = struct {
    value: Value,
    run_order: usize,
    visibility: Visibility = .transcript,
};

/// The thread's turn items in the order T3 recorded them. The ordinal holds
/// the run number in its high digits, so it orders runs and items in one key.
pub fn orderedItems(alloc: std.mem.Allocator, projection: Value) ![]Value {
    const source = array(field(projection, "turnItems"));
    const result = try alloc.dupe(Value, source);
    std.mem.sort(Value, result, {}, itemBefore);
    return result;
}

fn itemBefore(_: void, left: Value, right: Value) bool {
    return ordinal(left) < ordinal(right);
}

fn ordinal(item: Value) i64 {
    const value = field(item, "ordinal");
    return if (value == .integer) value.integer else std.math.maxInt(i64);
}

/// A queued prompt can have an earlier creation time than the preceding
/// assistant reply. Use run order for the transcript and message order within a run.
pub fn orderedMessages(alloc: std.mem.Allocator, projection: Value) ![]Message {
    const source = array(field(projection, "messages"));
    const runs = array(field(projection, "runs"));
    var run_order: std.StringHashMapUnmanaged(usize) = .empty;
    defer run_order.deinit(alloc);
    var user_items: std.StringHashMapUnmanaged(Value) = .empty;
    defer user_items.deinit(alloc);
    for (runs, 0..) |run, index| {
        const id = string(field(run, "id"));
        if (id.len != 0) try run_order.put(alloc, id, index);
    }
    for (array(field(projection, "turnItems"))) |item| {
        if (!equal(u8, string(field(item, "type")), "user_message")) continue;
        const id = string(field(item, "messageId"));
        if (id.len != 0) try user_items.put(alloc, id, item);
    }

    const result = try alloc.alloc(Message, source.len);
    var order: usize = 0;
    for (source, result) |message, *view| {
        const user = equal(u8, string(field(message, "role")), "user");
        const item = if (user) user_items.get(string(field(message, "id"))) orelse .null else .null;
        const run = if (run_order.get(string(field(message, "runId"))) orelse run_order.get(string(field(item, "runId")))) |index| blk: {
            order = index + 1;
            break :blk runs[index];
        } else .null;
        view.* = .{ .value = message, .run_order = order };
        if (!user) continue;
        const status = string(field(run, "status"));
        const item_status = string(field(item, "status"));
        const item_intent = string(field(item, "inputIntent"));
        const intent = if (item_intent.len != 0) item_intent else string(field(message, "inputIntent"));
        const steer = equal(u8, intent, "steer") or equal(u8, intent, "promoted_queued_to_steer") or
            string(field(run, "steerWhenReadyRunId")).len != 0;
        if (equal(u8, status, "rolled_back") or (equal(u8, status, "cancelled") and equal(u8, intent, "queued_turn"))) {
            view.visibility = .hidden;
        } else if (equal(u8, status, "queued")) {
            view.visibility = if (steer) .steering else .queued;
        } else if (steer) {
            view.visibility = if (running(status) or equal(u8, item_status, "pending")) .steering else .steered;
        }
    }
    std.mem.sort(Message, result, {}, messageBefore);
    return result;
}

fn messageBefore(_: void, left: Message, right: Message) bool {
    return left.run_order < right.run_order;
}

pub fn outcome(projection: Value, run: Value) ?types.TurnPresentationOutcome {
    const status = string(field(run, "status"));
    if (equal(u8, status, "interrupted") or equal(u8, status, "cancelled")) return .interrupted;
    if (equal(u8, status, "failed")) return .failed;
    if (!equal(u8, status, "completed")) return null;
    const id = string(field(run, "id"));
    if (id.len == 0) return null;
    for (array(field(projection, "messages"))) |message| {
        if (equal(u8, string(field(message, "runId")), id) and isStreaming(message)) return null;
    }
    return .completed;
}

pub fn newOutcome(projection: Value, previous: Value, submitted_message: []const u8) ?types.TurnPresentationOutcome {
    const before = array(field(previous, "runs"));
    var runs = std.mem.reverseIterator(array(field(projection, "runs")));
    while (runs.next()) |run| {
        const id = string(field(run, "id"));
        if (id.len == 0) continue;
        const submitted = submitted_message.len != 0 and equal(u8, submitted_message, string(field(run, "userMessageId")));
        if (!submitted and previous == .null) continue;
        const result = outcome(projection, run) orelse continue;
        var older = std.mem.reverseIterator(before);
        while (older.next()) |old| {
            if (!equal(u8, id, string(field(old, "id")))) continue;
            if (outcome(previous, old) == result) break;
            return result;
        } else return result;
    }
    return null;
}

pub fn isStreaming(message: Value) bool {
    const streaming = field(message, "streaming");
    return streaming == .bool and streaming.bool;
}

fn tokenCount(value: Value) ?u64 {
    return switch (value) {
        .integer => std.math.cast(u64, value.integer),
        .number_string => std.fmt.parseUnsigned(u64, value.number_string, 10) catch null,
        else => null,
    };
}

pub fn progress(projection: Value, run: Value) types.TurnTokenProgress {
    var reported_output: ?u64 = null;
    const attempt = string(field(run, "activeAttemptId"));
    if (attempt.len != 0) {
        for (array(field(projection, "providerTurns"))) |turn| {
            if (!equal(u8, string(field(turn, "runAttemptId")), attempt)) continue;
            const totals = field(turn, "turnTokenUsage");
            const latest = field(turn, "tokenUsage");
            const output = tokenCount(field(totals, "outputTokens")) orelse tokenCount(field(latest, "outputTokens")) orelse continue;
            reported_output = (reported_output orelse 0) +| output;
        }
    }

    var input: u64 = 0;
    var output: u64 = 0;
    const run_id = string(field(run, "id"));
    const user_id = string(field(run, "userMessageId"));
    for (array(field(projection, "messages"))) |message| {
        const content = string(field(message, "text"));
        if (user_id.len != 0 and equal(u8, string(field(message, "id")), user_id)) {
            // The native counter estimates the user's prompt. Provider totals
            // include instructions, history, tools, and cached context.
            input = token_estimate.textTokens(content);
        } else if (reported_output == null and run_id.len != 0 and equal(u8, string(field(message, "runId")), run_id) and
            equal(u8, string(field(message, "role")), "assistant"))
        {
            output +|= token_estimate.textTokens(content);
        }
    }
    return .{
        .input_tokens = input,
        .output_tokens = reported_output orelse output,
        .input_exact = false,
        .output_exact = reported_output != null,
    };
}

pub fn startedAt(run: Value) ?i64 {
    return timestamp(field(run, "startedAt")) orelse timestamp(field(run, "requestedAt"));
}

pub fn summary(projection: Value, run: Value) ?types.TurnSummary {
    const ended = timestamp(field(run, "completedAt")) orelse return null;
    const began = startedAt(run) orelse ended;
    return .{
        .started_at_ms = began,
        .completed_at_ms = ended,
        .turn_duration_ms = @intCast(@max(0, ended - began)),
        .token_progress = progress(projection, run),
    };
}

fn timestamp(value: Value) ?i64 {
    const raw = string(value);
    if ((raw.len != 20 and raw.len != 24) or raw[4] != '-' or raw[7] != '-' or
        raw[10] != 'T' or raw[13] != ':' or raw[16] != ':' or raw[raw.len - 1] != 'Z') return null;
    const year = std.fmt.parseUnsigned(u16, raw[0..4], 10) catch return null;
    const month = std.fmt.parseUnsigned(u8, raw[5..7], 10) catch return null;
    const day = std.fmt.parseUnsigned(u8, raw[8..10], 10) catch return null;
    const hours = std.fmt.parseUnsigned(u8, raw[11..13], 10) catch return null;
    const minutes = std.fmt.parseUnsigned(u8, raw[14..16], 10) catch return null;
    const seconds = std.fmt.parseUnsigned(u8, raw[17..19], 10) catch return null;
    if (year < 1970 or month == 0 or month > 12 or day == 0 or hours > 23 or minutes > 59 or seconds > 59) return null;
    const millis = if (raw.len == 24 and raw[19] == '.')
        std.fmt.parseUnsigned(u16, raw[20..23], 10) catch return null
    else if (raw.len == 20)
        0
    else
        return null;

    const epoch = std.time.epoch;
    const month_enum: epoch.Month = @fromBackingInt(@intCast(month));
    if (day > epoch.getDaysInMonth(year, month_enum)) return null;
    var days = daysBeforeYear(year) - daysBeforeYear(1970) + day - 1;
    var m: u8 = 1;
    while (m < month) : (m += 1) days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
    return (((days * 24 + hours) * 60 + minutes) * 60 + seconds) * 1000 + millis;
}

fn daysBeforeYear(year: u16) i64 {
    const y: i64 = @as(i64, year) - 1;
    return 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400);
}

test "T3 turn summary counts only the user's prompt and uses the current attempt's output usage" {
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"runs":[{"id":"r","userMessageId":"prompt","activeAttemptId":"a","status":"completed","startedAt":"2026-01-31T23:59:59.500Z","completedAt":"2026-02-01T00:00:02.000Z"}],
        \\ "messages":[{"id":"prompt","role":"user","text":"Hello"}],
        \\ "providerTurns":[{"runAttemptId":"old","turnTokenUsage":{"inputTokens":99,"outputTokens":40}},
        \\ {"runAttemptId":"a","turnTokenUsage":{"inputTokens":18638,"outputTokens":11},"tokenUsage":{"inputTokens":18638,"outputTokens":3}}]}
    , .{});
    defer parsed.deinit();
    try std.testing.expect(activeRun(parsed.value) == .null);
    const run = array(field(parsed.value, "runs"))[0];
    const result = summary(parsed.value, run).?;
    try std.testing.expectEqual(@as(u64, 2500), result.turn_duration_ms);
    try std.testing.expectEqual(@as(u64, 2), result.token_progress.input_tokens);
    try std.testing.expectEqual(@as(u64, 11), result.token_progress.output_tokens);
}

test "T3 turn completion fires once and skips settled history on initial attachment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const active = try std.json.parseFromSliceLeaky(Value, alloc,
        \\{"runs":[{"id":"run","userMessageId":"prompt","status":"running"}]}
    , .{});
    const partial = try std.json.parseFromSliceLeaky(Value, alloc,
        \\{"runs":[{"id":"run","userMessageId":"prompt","status":"completed"}],"messages":[{"runId":"run","streaming":true}]}
    , .{});
    const done = try std.json.parseFromSliceLeaky(Value, alloc,
        \\{"runs":[{"id":"run","userMessageId":"prompt","status":"completed"}]}
    , .{});
    try std.testing.expect(newOutcome(partial, active, "") == null);
    try std.testing.expectEqual(.completed, newOutcome(done, partial, "").?);
    try std.testing.expect(newOutcome(done, done, "") == null);
    try std.testing.expect(newOutcome(done, .null, "") == null);
    try std.testing.expectEqual(.completed, newOutcome(done, .null, "prompt").?);
}

fn fuzzTimestamp(_: void, smith: *std.testing.Smith) !void {
    var buffer: [32]u8 = undefined;
    const raw = buffer[0..@intCast(smith.slice(&buffer))];
    const millis = timestamp(.{ .string = raw }) orelse return;
    try std.testing.expect(millis >= 0 and millis < 253_402_300_800_000);
    var whole_second: [20]u8 = undefined;
    @memcpy(whole_second[0..19], raw[0..19]);
    whole_second[19] = 'Z';
    try std.testing.expectEqual(millis - @mod(millis, 1000), timestamp(.{ .string = &whole_second }).?);
}

test "T3 timestamps preserve their whole second on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzTimestamp, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "2026-01-31T23:59:59.500Z",
        "2024-02-29T12:34:56Z",
        "2025-02-29T12:34:56Z",
    }) ++ @import("fuzz_corpus").t3_timestamp.*) });
}

test "T3 pending follow-ups stay outside the transcript and queued turns follow earlier replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const projection = try std.json.parseFromSliceLeaky(Value, alloc,
        \\{"runs":[{"id":"first","status":"running"},{"id":"second","status":"queued"}],
        \\"messages":[{"id":"first-prompt","role":"user","runId":"first"},
        \\ {"id":"second-prompt","role":"user","runId":"second"},
        \\ {"id":"steer","role":"user","runId":"first"},
        \\ {"id":"first-reply","role":"assistant","runId":"first"}],
        \\"turnItems":[{"type":"user_message","messageId":"steer","runId":"first","inputIntent":"steer","status":"completed"},
        \\ {"type":"user_message","messageId":"second-prompt","runId":"second","inputIntent":"queued_turn","status":"pending"}]}
    , .{});
    const pending = try orderedMessages(alloc, projection);
    try std.testing.expectEqualStrings("first-reply", string(field(pending[2].value, "id")));
    try std.testing.expectEqual(.steering, pending[1].visibility);
    try std.testing.expectEqual(.queued, pending[3].visibility);

    const runs = field(projection, "runs").array.items;
    runs[0].object.getPtr("status").?.* = .{ .string = "completed" };
    runs[1].object.getPtr("status").?.* = .{ .string = "running" };
    const delivered = try orderedMessages(alloc, projection);
    try std.testing.expectEqual(.steered, delivered[1].visibility);
    try std.testing.expectEqual(.transcript, delivered[3].visibility);
    try std.testing.expectEqualStrings("second-prompt", string(field(delivered[3].value, "id")));

    runs[1].object.getPtr("status").?.* = .{ .string = "cancelled" };
    const cancelled = try orderedMessages(alloc, projection);
    try std.testing.expectEqual(.hidden, cancelled[3].visibility);
    try std.testing.expect(activeRun(projection) == .null);
}
