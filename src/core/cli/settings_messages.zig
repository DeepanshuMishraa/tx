//! Messages about settings keys tx doesn't know, shared by `tx doctor` and
//! `tx config`.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const cli_flags = @import("cli_flags.zig");
const settings_keys = @import("../config/settings_keys.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

/// The known key closest to `name` within two edits, if any.
pub fn closest(name: []const u8, known: []const []const u8) ?[]const u8 {
    var nearest: cli_flags.Nearest = .{ .word = name };
    for (known) |candidate| nearest.offer(candidate);
    return nearest.best;
}

/// `unknown setting status_line.contxt in ~/.tx/settings.json (did you mean
/// status_line.context?)`, for a key found in a settings file. Caller owns the
/// result.
pub fn formatUnknownSetting(alloc: Allocator, key: settings_keys.UnknownKey, display_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("unknown setting ");
    try writeDotted(writer, key.parent, key.name);
    try fmt_rt.print(writer, " in {s}", .{display_path});
    try writeWorkspace(writer, key.workspace);
    try writeSuggestion(writer, key.parent, closest(key.name, key.known));
    return out.toOwnedSlice();
}

/// `permission_mode yolo in ~/.tx/settings.json is an older name for
/// full-access; set permission_mode to full-access`. Caller owns the result.
pub fn formatOldYolo(alloc: Allocator, workspace: ?[]const u8, display_path: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try fmt_rt.print(&out.writer, "permission_mode yolo in {s}", .{display_path});
    try writeWorkspace(&out.writer, workspace);
    try out.writer.writeAll(" is an older name for full-access; set permission_mode to full-access");
    return out.toOwnedSlice();
}

/// `unknown setting fast_mdoe (did you mean fast_mode?)`, for a key typed on
/// the command line. Caller owns the result.
pub fn formatUnknownPath(alloc: Allocator, part: settings_keys.UnknownPart) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll("unknown setting ");
    try writeDotted(&out.writer, part.parent, part.name);
    try writeSuggestion(&out.writer, part.parent, closest(part.name, part.known));
    return out.toOwnedSlice();
}

/// Keys and workspace paths come from the command line or a settings file, so
/// they are written terminal-safe.
fn writeDotted(writer: *std.Io.Writer, parent: ?[]const u8, name: []const u8) !void {
    if (parent) |value| try writer.print("{f}.", .{text_utils.terminalSafe(value)});
    try writer.print("{f}", .{text_utils.terminalSafe(name)});
}

fn writeWorkspace(writer: *std.Io.Writer, workspace: ?[]const u8) !void {
    if (workspace) |path| try writer.print(" for workspace {f}", .{text_utils.terminalSafe(path)});
}

fn writeSuggestion(writer: *std.Io.Writer, parent: ?[]const u8, suggestion: ?[]const u8) !void {
    const name = suggestion orelse return;
    try writer.writeAll(" (did you mean ");
    try writeDotted(writer, parent, name);
    try writer.writeAll("?)");
}
