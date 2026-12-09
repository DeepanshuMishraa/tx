const std = @import("std");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const tool_dispatch = @import("tool_dispatch.zig");

const Allocator = std.mem.Allocator;

/// The notice of a shell run's result JSON, such as the reason line and the
/// host's timeout line, joined by newlines. The shell snapshot warning is left
/// out, since the TUI and `tx ask` already show it through their own notice.
/// The caller owns the text. Null when the result has no such line, or is not
/// a JSON object with a string `notice`.
pub fn visibleNotice(alloc: Allocator, result_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, result_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const notice = switch (object.get("notice") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var any = false;
    var lines = std.mem.splitScalar(u8, notice, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, shell_snapshot.fallback_notice_prefix)) continue;
        if (any) out.writer.writeByte('\n') catch return error.OutOfMemory;
        out.writer.writeAll(line) catch return error.OutOfMemory;
        any = true;
    }
    if (!any) {
        out.deinit();
        return null;
    }
    return try out.toOwnedSlice();
}
