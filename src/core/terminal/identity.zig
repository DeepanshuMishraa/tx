const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");

/// Stable local profile identity used only inside private terminal authority.
pub fn profileUser(buffer: *[64]u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .linux) {
        return fmt_rt.bufPrint(buffer, "uid-{d}", .{std.c.getuid()}) catch null;
    }
    return null;
}
