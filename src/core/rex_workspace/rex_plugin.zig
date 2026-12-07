//! `tx rex install`: writes Tx's Rex plugin (`rex_plugin.lua`, the
//! "Tx: Threads…" picker) into Rex's config folder and loads it from Rex's
//! init.lua through a block Tx manages. `tx rex uninstall` removes the block.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const t3_preference = @import("../t3/preference.zig");

pub const source = @embedFile("rex_plugin.lua");

const begin_marker = "-- >>> tx >>>";
const end_marker = "-- <<< tx <<<";

/// Where Rex reads its config, as `rex config --help` describes it.
pub const Paths = struct {
    init_file: []const u8,
    plugin_file: []const u8,

    /// REX_CONFIG, else $XDG_CONFIG_HOME/rex/init.lua, else
    /// ~/.config/rex/init.lua. Strings belong to `alloc`.
    pub fn resolve(alloc: std.mem.Allocator, rex_config: ?[]const u8, xdg_config_home: ?[]const u8, home: ?[]const u8) !Paths {
        const init_file = if (nonEmpty(rex_config)) |path|
            try alloc.dupe(u8, path)
        else if (nonEmpty(xdg_config_home)) |dir|
            try std.fs.path.join(alloc, &.{ dir, "rex", "init.lua" })
        else if (nonEmpty(home)) |dir|
            try std.fs.path.join(alloc, &.{ dir, ".config", "rex", "init.lua" })
        else
            return error.RexConfigFolderUnknown;
        const folder = std.fs.path.dirname(init_file) orelse ".";
        return .{
            .init_file = init_file,
            .plugin_file = try std.fs.path.join(alloc, &.{ folder, "plugins", "tx", "init.lua" }),
        };
    }
};

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

/// The block that loads the plugin. `last_project_file` is where Tx saves
/// the project it last ran in. Owned by `alloc`.
pub fn managedBlock(alloc: std.mem.Allocator, plugin_file: []const u8, tx_path: []const u8, last_project_file: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll(begin_marker ++ "\n-- Managed by `tx rex install`; `tx rex uninstall` removes it.\n");
    try w.writeAll("dofile(");
    try writeLuaString(w, plugin_file);
    try w.writeAll(").setup({ tx = ");
    try writeLuaString(w, tx_path);
    try w.writeAll(", last_project = ");
    try writeLuaString(w, last_project_file);
    try w.writeAll(" })\n" ++ end_marker ++ "\n");
    return out.toOwnedSlice();
}

fn writeLuaString(w: *std.Io.Writer, text: []const u8) !void {
    try w.writeByte('"');
    for (text) |byte| switch (byte) {
        '"', '\\' => try w.print("\\{c}", .{byte}),
        '\n' => try w.writeAll("\\n"),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
}

/// `init_text` with Tx's block replaced by `block`, or added at the end; a
/// null `block` removes it. Text outside the block is kept as it was.
/// Owned by `alloc`.
pub fn withBlock(alloc: std.mem.Allocator, init_text: []const u8, block: ?[]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const w = &out.writer;
    if (std.mem.indexOf(u8, init_text, begin_marker)) |start| {
        const end_at = std.mem.indexOfPos(u8, init_text, start, end_marker) orelse return error.RexInitBlockUnterminated;
        var after = end_at + end_marker.len;
        if (after < init_text.len and init_text[after] == '\n') after += 1;
        try w.writeAll(init_text[0..start]);
        if (block) |text| try w.writeAll(text);
        try w.writeAll(init_text[after..]);
    } else {
        try w.writeAll(init_text);
        if (block) |text| {
            if (init_text.len != 0 and init_text[init_text.len - 1] != '\n') try w.writeByte('\n');
            if (init_text.len != 0) try w.writeByte('\n');
            try w.writeAll(text);
        }
    }
    return out.toOwnedSlice();
}

pub const Action = enum { install, uninstall };

/// Installs or removes the plugin and prints what it did. `tx_path` is the
/// binary the plugin starts for a thread.
pub fn run(alloc: std.mem.Allocator, action: Action, tx_path: []const u8) !void {
    const io = io_mod.getIo();
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = try Paths.resolve(arena, io_mod.getenv("REX_CONFIG"), io_mod.getenv("XDG_CONFIG_HOME"), io_mod.getenv("HOME"));
    const cwd = std.Io.Dir.cwd();

    const current = cwd.readFileAlloc(io, paths.init_file, arena, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const block: ?[]const u8 = switch (action) {
        .install => try managedBlock(arena, paths.plugin_file, tx_path, try t3_preference.lastProjectPath(arena)),
        .uninstall => null,
    };
    const updated = try withBlock(arena, current, block);

    if (action == .install) {
        if (std.fs.path.dirname(paths.plugin_file)) |folder| try cwd.createDirPath(io, folder);
        try cwd.writeFile(io, .{ .sub_path = paths.plugin_file, .data = source });
    }
    if (!std.mem.eql(u8, current, updated)) {
        if (std.fs.path.dirname(paths.init_file)) |folder| try cwd.createDirPath(io, folder);
        try cwd.writeFile(io, .{ .sub_path = paths.init_file, .data = updated });
    }

    const message = switch (action) {
        .install => try std.fmt.allocPrint(arena,
            \\Installed Tx's Rex plugin.
            \\  plugin: {s}
            \\  loaded from: {s}
            \\Run `rex config reload`, then open "Tx: Threads…" from Rex's command palette.
            \\
        , .{ paths.plugin_file, paths.init_file }),
        .uninstall => try std.fmt.allocPrint(arena,
            \\Removed Tx's block from {s}. Run `rex config reload`.
            \\
        , .{paths.init_file}),
    };
    try std.Io.File.stdout().writeStreamingAll(io, message);
}
