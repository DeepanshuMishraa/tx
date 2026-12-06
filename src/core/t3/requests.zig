//! Finds the request a T3 run waits on: an approval or questions for the
//! person. T3 keeps the request in `runtimeRequests` and its text in the
//! matching turn item. Pure: no I/O.
const std = @import("std");
const session = @import("session.zig");
const Value = std.json.Value;

pub const Kind = enum { approval, user_input };

pub const Pending = struct {
    id: []const u8,
    kind: Kind,
    /// The `approval_request` or `user_input_request` turn item.
    item: Value,

    pub fn prompt(self: Pending) []const u8 {
        const text = string(field(self.item, "prompt"));
        if (text.len != 0) return text;
        const title = string(field(self.item, "title"));
        return if (title.len != 0) title else "The agent is asking for approval.";
    }

    pub fn reason(self: Pending) []const u8 {
        return string(field(self.item, "reason"));
    }

    pub fn questions(self: Pending) []const Value {
        return array(field(self.item, "questions"));
    }
};

pub const Choice = struct { decision: session.ApprovalDecision, label: []const u8 };

const default_choices = [_]Choice{
    .{ .decision = .accept, .label = "Approve" },
    .{ .decision = .acceptForSession, .label = "Approve for this session" },
    .{ .decision = .decline, .label = "Decline" },
};

/// The decisions this approval offers, in T3's order.
pub fn choices(request: Pending, out: []Choice) []const Choice {
    var count: usize = 0;
    for (array(field(request.item, "options"))) |option| {
        if (count == out.len) break;
        const decision = std.meta.stringToEnum(session.ApprovalDecision, string(field(option, "decision"))) orelse continue;
        const label = string(field(option, "label"));
        out[count] = .{ .decision = decision, .label = if (label.len != 0) label else @tagName(decision) };
        count += 1;
    }
    if (count != 0) return out[0..count];
    const n = @min(out.len, default_choices.len);
    @memcpy(out[0..n], default_choices[0..n]);
    return out[0..n];
}

/// The oldest unanswered request, or null when the run waits on nothing.
pub fn pending(projection: Value) ?Pending {
    for (array(field(projection, "runtimeRequests"))) |request| {
        if (!std.mem.eql(u8, string(field(request, "status")), "pending")) continue;
        const id = string(field(request, "id"));
        if (id.len == 0) continue;
        for (array(field(projection, "turnItems"))) |item| {
            if (!std.mem.eql(u8, string(field(item, "requestId")), id)) continue;
            const kind = string(field(item, "type"));
            if (std.mem.eql(u8, kind, "approval_request")) return .{ .id = id, .kind = .approval, .item = item };
            if (std.mem.eql(u8, kind, "user_input_request")) return .{ .id = id, .kind = .user_input, .item = item };
        }
    }
    return null;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

test "the pending request joins its turn item and offers T3's decisions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const projection = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"runtimeRequests":[{"id":"old","status":"resolved"},{"id":"r1","status":"pending","kind":"approval"}],
        \\ "turnItems":[{"type":"approval_request","requestId":"old"},
        \\  {"type":"approval_request","requestId":"r1","prompt":"Run rm -rf build?",
        \\   "options":[{"decision":"accept","label":"Run it"},{"decision":"decline","label":"No"},{"decision":"bogus","label":"x"}]}]}
    , .{});
    const request = pending(projection).?;
    try std.testing.expectEqualStrings("r1", request.id);
    try std.testing.expectEqual(Kind.approval, request.kind);
    try std.testing.expectEqualStrings("Run rm -rf build?", request.prompt());
    var buffer: [8]Choice = undefined;
    const offered = choices(request, &buffer);
    try std.testing.expectEqual(@as(usize, 2), offered.len);
    try std.testing.expectEqualStrings("Run it", offered[0].label);
    try std.testing.expectEqual(session.ApprovalDecision.decline, offered[1].decision);
}

test "no pending request when every request is resolved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const projection = try std.json.parseFromSliceLeaky(Value, arena.allocator(),
        \\{"runtimeRequests":[{"id":"r","status":"resolved"}],"turnItems":[]}
    , .{});
    try std.testing.expect(pending(projection) == null);
}
