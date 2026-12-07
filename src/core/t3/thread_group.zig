//! Groups threads for `/threads` and Rex's "Tx: Threads…": pinned threads,
//! then threads waiting on the person, then working ones, then finished ones
//! nobody settled, then settled ones. Pure: no I/O.
const std = @import("std");
const Value = std.json.Value;

pub const Group = enum {
    /// Pinned in T3; shown here instead of in its other group, unless it
    /// needs input.
    pinned,
    /// Waiting on an approval or an answer to a question.
    needs_input,
    working,
    /// Finished and not settled.
    done,
    settled,

    pub fn title(self: Group) []const u8 {
        return switch (self) {
            .pinned => "Pinned",
            .needs_input => "Needs input",
            .working => "Working",
            .done => "Done",
            .settled => "Settled",
        };
    }
};

/// In display order.
pub const order = [_]Group{ .pinned, .needs_input, .working, .done, .settled };

/// `thread` is a thread from T3's shell snapshot (`pendingRuntimeRequest`)
/// or from `t3 thread show --json` (`pendingRequestCount`).
pub fn of(thread: Value) Group {
    const pending = field(thread, "pendingRuntimeRequest");
    const pending_count = field(thread, "pendingRequestCount");
    // A pinned thread waiting on the person still shows as needing input.
    if (pending == .object or (pending_count == .integer and pending_count.integer > 0)) return .needs_input;
    if (string(field(thread, "pinnedAt")).len != 0) return .pinned;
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
