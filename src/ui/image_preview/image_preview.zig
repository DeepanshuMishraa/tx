//! Inline image thumbnails through the kitty graphics protocol's Unicode
//! placeholders. A thumbnail is a tile of ordinary text cells: each cell is
//! U+10EEEE with two diacritics naming its row and column, and its
//! foreground color names the image. The terminal draws the image over
//! those cells, so a tile scrolls, wraps into scrollback, and diffs like any
//! other text, and the frame renderer needs no graphics of its own.
//!
//! The image itself reaches the terminal once, between frames, as a path the
//! terminal reads (`t=f`), so no image bytes pass through fx's output queue.
//! kitty and Ghostty read PNG only, so other formats keep their text badge.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");

/// A tile's size in cells. Cells are about twice as tall as wide, so the
/// tile is near square; the terminal fits the image inside it and keeps its
/// aspect ratio.
pub const tile_rows: u16 = 4;
pub const tile_cols: u16 = 8;
/// The columns between two tiles on a row.
pub const tile_gap: u16 = 1;

/// The most images one process registers. Later images keep their badge.
const max_images = 64;
const max_path_bytes = std.Io.Dir.max_path_bytes;

const placeholder = "\u{10EEEE}";

/// The first row and column diacritics of the kitty protocol, in order.
/// All of them are zero-width combining marks to fx's width tables (U+0300
/// to U+036F), so a placeholder cell measures one column everywhere.
const diacritics = [_]u21{
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
    0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
};

comptime {
    std.debug.assert(tile_rows <= diacritics.len and tile_cols <= diacritics.len);
}

/// Whether thumbnails are drawn. Set once at startup, before any other
/// thread runs, like `vt_emulator.colors_enabled`.
pub var enabled: bool = false;

pub const Environment = struct {
    term: ?[]const u8 = null,
    term_program: ?[]const u8 = null,
    kitty_window_id: ?[]const u8 = null,
    ghostty_resources_dir: ?[]const u8 = null,
    tmux: ?[]const u8 = null,
    sty: ?[]const u8 = null,
    zellij: ?[]const u8 = null,
};

/// Turns thumbnails on when the terminal draws kitty Unicode placeholders.
/// `colors` is false under NO_COLOR, where cells carry no color and so
/// could not name their image.
pub fn enableForTerminal(colors: bool) void {
    if (comptime builtin.target.cpu.arch.isWasm()) return;
    enabled = colors and supportedFor(.{
        .term = io_mod.getenv("TERM"),
        .term_program = io_mod.getenv("TERM_PROGRAM"),
        .kitty_window_id = io_mod.getenv("KITTY_WINDOW_ID"),
        .ghostty_resources_dir = io_mod.getenv("GHOSTTY_RESOURCES_DIR"),
        .tmux = io_mod.getenv("TMUX"),
        .sty = io_mod.getenv("STY"),
        .zellij = io_mod.getenv("ZELLIJ"),
    });
    if (enabled) id_base = idBase();
}

/// kitty and Ghostty, and terminals built on libghostty, draw Unicode
/// placeholders. Rex runs libghostty in its server and names itself with
/// TERM_PROGRAM=rex and a plain TERM. tmux, screen, and zellij would need
/// each sequence wrapped for passthrough and keep no images in their own
/// scrollback, so they get badges.
pub fn supportedFor(env: Environment) bool {
    if (nonEmpty(env.tmux) or nonEmpty(env.sty) or nonEmpty(env.zellij)) return false;
    if (eql(env.term, "xterm-kitty") or eql(env.term, "xterm-ghostty")) return true;
    for ([_][]const u8{ "kitty", "ghostty", "rex" }) |name| {
        if (eql(env.term_program, name)) return true;
    }
    return nonEmpty(env.kitty_window_id) or nonEmpty(env.ghostty_resources_dir);
}

fn nonEmpty(value: ?[]const u8) bool {
    return if (value) |v| v.len != 0 else false;
}

fn eql(value: ?[]const u8, expected: []const u8) bool {
    return if (value) |v| std.ascii.eqlIgnoreCase(v, expected) else false;
}

const Entry = struct {
    path: [max_path_bytes]u8,
    path_len: usize,
    sent: bool,

    fn pathSlice(self: *const Entry) []const u8 {
        return self.path[0..self.path_len];
    }
};

/// Card builds run on the main thread and on the Ctrl+O worker, and frames
/// drain the registry on the main thread, so every access holds `mutex`.
var mutex: std.Io.Mutex = .init;
var entries: [max_images]Entry = undefined;
var entry_count: usize = 0;
/// Image IDs are global to the terminal window, so each process starts at
/// its own base: an earlier fx in the same window keeps its images.
var id_base: u32 = 1;

fn idBase() u32 {
    const seed: u64 = @bitCast(io_mod.milliTimestamp());
    var hash = std.hash.Wyhash.init(seed);
    hash.update(std.mem.asBytes(&seed));
    // The color holds 24 bits of the ID; leave room for every entry.
    const span: u64 = (1 << 24) - max_images - 1;
    return @intCast(hash.final() % span + 1);
}

/// The file whose thumbnail `image` shows, or null when it has none: only a
/// PNG with an absolute path on disk, since the terminal reads the file
/// itself and decodes PNG only.
pub fn previewPath(image: types.ImageAttachment) ?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(image.media_type, "image/png")) return null;
    const path = image_attachments.savedImagePath(image) orelse
        (if (image.inline_data == null) image.path else return null);
    if (path.len == 0 or path.len > max_path_bytes or !std.Io.Dir.path.isAbsolute(path)) return null;
    return path;
}

/// Whether `image` draws as a thumbnail in this terminal.
pub fn shows(image: types.ImageAttachment) bool {
    return enabled and previewPath(image) != null;
}

/// The terminal image ID for `path`, registering it on first use. Null when
/// thumbnails are off or the registry is full.
pub fn imageId(path: []const u8) ?u32 {
    if (!enabled) return null;
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    for (entries[0..entry_count], 0..) |*entry, index| {
        if (std.mem.eql(u8, entry.pathSlice(), path)) return id_base + @as(u32, @intCast(index));
    }
    if (entry_count == max_images or path.len > max_path_bytes) return null;
    const entry = &entries[entry_count];
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    entry.sent = false;
    entry_count += 1;
    return id_base + @as(u32, @intCast(entry_count - 1));
}

/// The longest transmit sequence: the control data and a base64 path.
pub const max_transmit_bytes = 128 + std.base64.standard.Encoder.calcSize(max_path_bytes);

/// Writes the transmit sequence of one image the terminal does not have yet
/// into `buf` and marks it sent, or returns null when every image is sent.
pub fn nextTransmit(buf: *[max_transmit_bytes]u8) ?[]const u8 {
    if (!enabled) return null;
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    for (entries[0..entry_count], 0..) |*entry, index| {
        if (entry.sent) continue;
        entry.sent = true;
        return transmitSequence(buf, id_base + @as(u32, @intCast(index)), entry.pathSlice());
    }
    return null;
}

/// A terminal reset (RIS) deletes every image, so each is sent again.
pub fn forgetSent() void {
    if (!enabled) return;
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    for (entries[0..entry_count]) |*entry| entry.sent = false;
}

/// `a=T` stores the image and makes its virtual placement for Unicode
/// placeholders (`U=1`) in one step; `q=2` keeps the terminal from replying,
/// since fx does not read graphics replies.
fn transmitSequence(buf: *[max_transmit_bytes]u8, id: u32, path: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("\x1b_Ga=T,U=1,q=2,f=100,t=f,i={d},c={d},r={d};", .{ id, tile_cols, tile_rows }) catch unreachable;
    const encoded_len = std.base64.standard.Encoder.calcSize(path.len);
    const dest = writer.writableSlice(encoded_len) catch unreachable;
    _ = std.base64.standard.Encoder.encode(dest, path);
    writer.writeAll("\x1b\\") catch unreachable;
    return writer.buffered();
}

/// Writes row `row` of the tile for image `id`: `tile_cols` placeholder
/// cells in the image's color, then the terminal's text color again.
pub fn writeTileRow(writer: *std.Io.Writer, id: u32, row: u16) std.Io.Writer.Error!void {
    try writer.print("\x1b[38;2;{d};{d};{d}m", .{ (id >> 16) & 0xff, (id >> 8) & 0xff, id & 0xff });
    var col: u16 = 0;
    while (col < tile_cols) : (col += 1) {
        try writer.writeAll(placeholder);
        try writeDiacritic(writer, row);
        try writeDiacritic(writer, col);
    }
    try writer.writeAll("\x1b[39m");
}

fn writeDiacritic(writer: *std.Io.Writer, index: u16) std.Io.Writer.Error!void {
    var bytes: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(diacritics[index], &bytes) catch unreachable;
    try writer.writeAll(bytes[0..len]);
}

/// How many tiles fit on one row of `width` columns.
pub fn tilesPerRow(width: usize) usize {
    if (width < tile_cols) return 0;
    return (width + tile_gap) / (tile_cols + tile_gap);
}

/// The IDs of the images in `images` that show a thumbnail, at most
/// `out.len` of them, in order.
pub fn collectIds(images: []const types.ImageAttachment, out: []u32) []const u32 {
    if (!enabled) return out[0..0];
    var count: usize = 0;
    for (images) |image| {
        if (count == out.len) break;
        const path = previewPath(image) orelse continue;
        out[count] = imageId(path) orelse continue;
        count += 1;
    }
    return out[0..count];
}

/// Writes one row of tiles: row `row` of each image in `ids`, separated by
/// `tile_gap` spaces.
pub fn writeTilesRow(writer: *std.Io.Writer, ids: []const u32, row: u16) std.Io.Writer.Error!void {
    for (ids, 0..) |id, index| {
        if (index > 0) try writer.splatByteAll(' ', tile_gap);
        try writeTileRow(writer, id, row);
    }
}

test "supportedFor names kitty, Ghostty, and libghostty terminals outside multiplexers" {
    try std.testing.expect(supportedFor(.{ .term = "xterm-kitty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty" }));
    try std.testing.expect(supportedFor(.{ .term_program = "ghostty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "rex" }));
    try std.testing.expect(supportedFor(.{ .ghostty_resources_dir = "/Applications/Ghostty.app/Contents/Resources/ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "Apple_Terminal" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .tmux = "/tmp/tmux-501/default,1,0" }));
}

test "a tile row is tile_cols one-column placeholder cells in the image color" {
    const display_width = @import("../../core/shared/display_width.zig");
    var buf: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try writeTileRow(&writer, 0x01_02_03, 2);
    const bytes = writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x1b[38;2;1;2;3m"));
    try std.testing.expectEqual(@as(usize, tile_cols), display_width.visibleWidthIgnoringAnsi(bytes));
    // The first cell is row 2 (U+030E), column 0 (U+0305).
    try std.testing.expect(std.mem.startsWith(u8, bytes["\x1b[38;2;1;2;3m".len..], placeholder ++ "\u{030E}\u{0305}"));
}

test "the transmit sequence names the file and the tile size" {
    var buf: [max_transmit_bytes]u8 = undefined;
    const bytes = transmitSequence(&buf, 42, "/tmp/a.png");
    try std.testing.expectEqualStrings("\x1b_Ga=T,U=1,q=2,f=100,t=f,i=42,c=8,r=4;L3RtcC9hLnBuZw==\x1b\\", bytes);
}

test "previewPath takes absolute PNG files only" {
    var png_path = "/tmp/a.png".*;
    var png_type = "image/png".*;
    var jpeg_type = "image/jpeg".*;
    var relative = "a.png".*;
    try std.testing.expectEqualStrings("/tmp/a.png", previewPath(.{ .path = &png_path, .media_type = &png_type }).?);
    try std.testing.expect(previewPath(.{ .path = &png_path, .media_type = &jpeg_type }) == null);
    try std.testing.expect(previewPath(.{ .path = &relative, .media_type = &png_type }) == null);
}
