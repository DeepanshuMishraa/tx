//! Reads only the profile's top-level `shortcuts` object, for the turn-end
//! reload. It opens the profile through the same store the settings load uses,
//! and never reads the rest of the configuration. `stampOf` is one stat, so a
//! turn that left the profile alone costs no read.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const settings_store = @import("settings_store.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const builtin_commands = @import("../../builtins/commands.zig");

/// The identity of the profile's settings file. Atomic saves replace the
/// inode; an in-place edit changes the size or the times.
pub const Stamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    mtime: std.Io.Timestamp,
    ctime: std.Io.Timestamp,
};

/// Why a readable profile gave no valid map. The chord and the reason are copied
/// out of the parsed JSON and sanitized to printable ASCII, so they are safe to show.
pub const Invalid = struct {
    chord_bytes: [shortcut_rules.max_key_bytes]u8 = undefined,
    chord_len: u8 = 0,
    reason_bytes: [shortcut_rules.max_reason_bytes]u8 = undefined,
    reason_len: u16 = 0,

    /// The failing chord as written in the profile; empty when none is known.
    pub fn chord(self: *const Invalid) []const u8 {
        return self.chord_bytes[0..self.chord_len];
    }

    /// Why the chord is rejected, in words; empty when the parser gave no reason.
    pub fn reason(self: *const Invalid) []const u8 {
        return self.reason_bytes[0..self.reason_len];
    }
};

pub const Load = union(enum) {
    /// The profile sets no `shortcuts` key, or has no settings file.
    absent,
    /// `out` was updated in place with the profile's valid shortcut map.
    loaded,
    /// The file exists but cannot give a valid map: `out` is unchanged.
    invalid: Invalid,
};

/// The profile's problem, copied out of the parsed JSON so it outlives the parse.
pub fn invalidFor(problem: shortcut_rules.Problem) Invalid {
    var invalid: Invalid = .{};
    invalid.chord_len = @intCast(copyPrintable(&invalid.chord_bytes, problem.chord));
    var reason_buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    const why = shortcut_rules.problemReason(problem, &reason_buffer) orelse "";
    invalid.reason_len = @intCast(copyPrintable(&invalid.reason_bytes, why));
    return invalid;
}

/// Copies as much of `text` as fits, each byte printable ASCII or `?`.
fn copyPrintable(dest: []u8, text: []const u8) usize {
    const len = @min(text.len, dest.len);
    for (text[0..len], 0..) |byte, index| {
        dest[index] = if (byte >= 0x20 and byte < 0x7f) byte else '?';
    }
    return len;
}

/// The stamp of the settings file, or null when the profile has none. An error
/// means the profile could not be inspected, so the caller keeps its last map.
pub fn stampOf(alloc: std.mem.Allocator, home_dir: []const u8) !?Stamp {
    var store = try settings_store.Store.initFromHome(alloc, home_dir, .read_only);
    defer store.deinit(alloc);
    const home = store.durable_home orelse return null;
    const stat = home.dir.statFile(io_mod.getIo(), "settings.json", .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime, .ctime = stat.ctime };
}

/// Parses only the `shortcuts` key into `out` in place. An I/O error is
/// returned; a readable file whose content is malformed, oversized, or not a
/// valid map returns `.invalid` and leaves `out` unchanged.
pub fn readInto(alloc: std.mem.Allocator, home_dir: []const u8, out: *shortcut_rules.Map) !Load {
    var store = try settings_store.Store.initFromHome(alloc, home_dir, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .absent => return .absent,
        .invalid, .oversized => return .{ .invalid = .{} },
        .valid => |text| text,
    };
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return .{ .invalid = .{} };
    defer parsed.deinit();
    if (parsed.value != .object) return .{ .invalid = .{} };
    const value = parsed.value.object.get("shortcuts") orelse return .absent;
    var problem: shortcut_rules.Problem = .{};
    shortcut_rules.parseJsonObjectCheckedInto(value, &problem, builtin_commands.shortcutMayBind, out) catch return .{ .invalid = invalidFor(problem) };
    return .loaded;
}
