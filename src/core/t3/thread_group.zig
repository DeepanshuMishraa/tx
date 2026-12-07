//! Groups threads for `/threads` and Rex's "Tx: Threads…": threads waiting
//! on the person, then working ones, then finished ones nobody settled, then
//! settled ones. The Rex picker (`rex_workspace/rex_plugin.lua`, `group_of`)
//! applies the same rule. Pure: no I/O.
const std = @import("std");
const Value = std.json.Value;

pub const Group = enum {
    /// Waiting on an approval or an answer to a question.
    needs_input,
    working,
    /// Finished and not settled.
    done,
    settled,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .needs_input => "Needs input",
            .working => "Working",
            .done => "Done",
            .settled => "Settled",
        };
    }
};

/// In display order.
pub const order = [_]Group{ .needs_input, .working, .done, .settled };

/// `thread` is a thread from T3's shell snapshot (`pendingRuntimeRequest`)
/// or from `t3 thread show --json` (`pendingRequestCount`).
pub fn of(thread: Value) Group {
    const pending = field(thread, "pendingRuntimeRequest");
    const pending_count = field(thread, "pendingRequestCount");
    if (pending == .object or (pending_count == .integer and pending_count.integer > 0)) return .needs_input;
    // `settledOverride` wins over the settled fields, as T3's sidebar has it.
    const override = string(field(thread, "settledOverride"));
    const settled = std.mem.eql(u8, override, "settled") or
        (!std.mem.eql(u8, override, "active") and (flag(thread, "settled") or string(field(thread, "settledAt")).len != 0));
    if (settled) return .settled;
    const status = string(field(thread, "status"));
    for ([_][]const u8{ "queued", "preparing", "starting", "running", "waiting" }) |busy| {
        if (std.mem.eql(u8, status, busy)) return .working;
    }
    if (flag(thread, "blockedOnThreadWait")) return .working;
    return .done;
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
