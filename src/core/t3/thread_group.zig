//! Groups threads the way T3's sidebar does: threads that need the person,
//! then threads that are working, then settled ones. The Rex picker
//! (`rex_workspace/rex_plugin.lua`, `group_of`) applies the same rule.
//! Pure: no I/O.
const std = @import("std");
const Value = std.json.Value;

pub const Group = enum {
    /// Waiting on an approval or a question, or finished and not settled.
    needs_input,
    working,
    settled,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .needs_input => "Needs input",
            .working => "Working",
            .settled => "Settled",
        };
    }
};

/// In display order.
pub const order = [_]Group{ .needs_input, .working, .settled };

pub fn of(thread: Value) Group {
    if (flag(thread, "settled") or string(field(thread, "settledAt")).len != 0) return .settled;
    const status = string(field(thread, "status"));
    const running = std.mem.eql(u8, status, "preparing") or std.mem.eql(u8, status, "starting") or
        std.mem.eql(u8, status, "running");
    if (running or flag(thread, "blockedOnThreadWait")) return .working;
    return .needs_input;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn flag(value: Value, key: []const u8) bool {
    const found = field(value, key);
    return found == .bool and found.bool;
}
