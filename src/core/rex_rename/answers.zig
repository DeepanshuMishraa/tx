//! Reads the JSON that `rex` prints. Each input is outside bytes: a reader
//! returns null or false for anything it does not expect, and never fails.

const std = @import("std");
const plan = @import("plan.zig");

/// `rex skill status --json` lists a few agents, so its answer is small.
pub const max_status_bytes = 64 * 1024;
/// `rex session inspect --json` describes every window and pane of a session.
pub const max_inspect_bytes = 1024 * 1024;

/// True when `rex skill status --json` says that at least one agent names its
/// session. Rex stores that choice in the files `rex skill setup` installs.
/// `scratch` holds the parse and can be freed after the call.
pub fn sessionNamingOn(scratch: std.mem.Allocator, status_json: []const u8) bool {
    const root = parseObject(scratch, status_json) orelse return false;
    const harnesses = root.get("harnesses") orelse return false;
    if (harnesses != .array) return false;
    for (harnesses.array.items) |harness| {
        if (harness != .object) continue;
        const naming = harness.object.get("session_naming") orelse continue;
        if (naming == .bool and naming.bool) return true;
    }
    return false;
}

/// The session's label in `rex session inspect --json`, copied into `out`.
/// Null when the label is missing, not a string, or longer than Rex allows.
/// `scratch` holds the parse and can be freed after the call.
pub fn sessionLabel(scratch: std.mem.Allocator, inspect_json: []const u8, out: *[plan.max_label_bytes]u8) ?[]const u8 {
    const root = parseObject(scratch, inspect_json) orelse return null;
    const label = root.get("label") orelse return null;
    if (label != .string) return null;
    const text = label.string;
    if (text.len > out.len) return null;
    if (!std.unicode.utf8ValidateSlice(text)) return null;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

/// The top-level object of `bytes`, or null for anything else. `std.json`
/// keeps its own stack, so deep nesting cannot overflow tx's.
fn parseObject(scratch: std.mem.Allocator, bytes: []const u8) ?std.json.ObjectMap {
    const value = std.json.parseFromSliceLeaky(std.json.Value, scratch, bytes, .{}) catch return null;
    return if (value == .object) value.object else null;
}
