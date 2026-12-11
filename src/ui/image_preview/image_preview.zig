//! Inline images through the kitty graphics protocol's Unicode placeholders.
//! An image on screen is a block of ordinary text cells: each cell is
//! U+10EEEE with two diacritics naming its row and column, and its
//! foreground color names the image. The terminal draws the image over
//! those cells, so it scrolls, wraps into scrollback, and diffs like any
//! other text, and the frame renderer needs no graphics of its own.
//!
//! The image itself reaches the terminal once per size, between frames, as
//! a path the terminal reads (`t=f`), so no image bytes pass through tx's
//! output queue. kitty and Ghostty read PNG only, so other formats keep
//! their text badge.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const image_data = @import("../../core/images/image_data.zig");

/// The box a sent message's image fits in, in cells.
pub const chat_box: Box = .{ .cols = 60, .rows = 24 };
/// The box each pending image fits in above the composer.
pub const composer_box: Box = .{ .cols = 16, .rows = 4 };
/// The columns between two images on a row.
const gap: u16 = 1;

/// The most image sizes one process registers. Later images keep their badge.
const max_entries = 64;
const max_path_bytes = std.Io.Dir.max_path_bytes;
/// Bytes enough for any PNG's width and height (its IHDR chunk).
const header_bytes = 64;

const placeholder = "\u{10EEEE}";

/// The first 30 row and column diacritics of the kitty protocol
/// (gen/rowcolumn-diacritics.txt), in order: the ones inside U+0300 to
/// U+036F, which tx's width tables count as zero-width marks (a test pins
/// it), so a placeholder cell measures one column everywhere. The next one,
/// U+0483, measures a column to tx.
const diacritics = [_]u21{
    0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F,
    0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
    0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369,
    0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F,
};

comptime {
    // Every row has its diacritic; a column past the table has none, and the
    // terminal takes it as one past the cell to its left (`writeRow`).
    std.debug.assert(chat_box.rows <= diacritics.len);
    std.debug.assert(composer_box.cols <= chat_box.cols and composer_box.rows <= chat_box.rows);
}

/// A size in cells.
pub const Box = struct { cols: u16, rows: u16 };

/// One image as the terminal shows it: its terminal ID and the cells it
/// covers.
pub const Preview = struct { id: u32, size: Box };

/// Whether images are drawn. Set once at startup, before any other thread
/// runs, like `vt_emulator.colors_enabled`.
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

/// Turns images on when the terminal draws kitty Unicode placeholders.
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

/// The cells an image of `dims` pixels takes inside `box`, keeping its
/// aspect ratio. A cell is about twice as tall as it is wide.
pub fn fit(dims: image_data.Dimensions, box: Box) Box {
    if (dims.width == 0 or dims.height == 0) return box;
    const w: u64 = dims.width;
    const h: u64 = dims.height;
    // Full width first: rows = cols * h / (2 * w), rounded up.
    const rows_at_full_width = (@as(u64, box.cols) * h + 2 * w - 1) / (2 * w);
    if (rows_at_full_width <= box.rows) {
        return .{ .cols = box.cols, .rows = @intCast(@max(1, rows_at_full_width)) };
    }
    // Too tall: full height, cols = rows * 2 * w / h, rounded up.
    const cols = (@as(u64, box.rows) * 2 * w + h - 1) / h;
    return .{ .cols = @intCast(std.math.clamp(cols, 1, box.cols)), .rows = box.rows };
}

const Entry = struct {
    path: [max_path_bytes]u8,
    path_len: usize,
    box: Box,
    size: Box,
    sent: bool,

    fn pathSlice(self: *const Entry) []const u8 {
        return self.path[0..self.path_len];
    }
};

/// Card builds run on the main thread and on the Ctrl+O worker, and frames
/// drain the registry on the main thread, so every access holds `mutex`.
var mutex: std.Io.Mutex = .init;
var entries: [max_entries]Entry = undefined;
var entry_count: usize = 0;
/// Image IDs are global to the terminal window, so each process starts at
/// its own base: an earlier tx in the same window keeps its images.
var id_base: u32 = 1;

fn idBase() u32 {
    const seed: u64 = @bitCast(io_mod.milliTimestamp());
    var hash = std.hash.Wyhash.init(seed);
    hash.update(std.mem.asBytes(&seed));
    // The color holds 24 bits of the ID; leave room for every entry.
    const span: u64 = (1 << 24) - max_entries - 1;
    return @intCast(hash.final() % span + 1);
}

/// The file whose image `image` shows, or null when it has none: only a PNG
/// with an absolute path on disk, since the terminal reads the file itself
/// and decodes PNG only. The session's own copy comes first: a pasted
/// image's source may be a temporary file that goes away.
pub fn previewPath(image: types.ImageAttachment) ?[]const u8 {
    if (!std.ascii.eqlIgnoreCase(image.media_type, "image/png")) return null;
    const path = image.blob_path orelse image.snapshot_path orelse image.path;
    if (path.len == 0 or path.len > max_path_bytes or !std.Io.Dir.path.isAbsolute(path)) return null;
    return path;
}

/// Whether `image` draws as an image in this terminal.
pub fn shows(image: types.ImageAttachment) bool {
    return enabled and previewPath(image) != null;
}

/// How `image` shows inside `box`, registering it on first use. Null when
/// images are off, the image has no preview, its size cannot be read, or
/// the registry is full. The first use of each path and box reads the
/// file's header once.
pub fn preview(image: types.ImageAttachment, box: Box) ?Preview {
    if (!enabled) return null;
    const path = previewPath(image) orelse return null;
    if (box.cols == 0 or box.rows == 0) return null;
    mutex.lockUncancelable(io_mod.getIo());
    defer mutex.unlock(io_mod.getIo());
    for (entries[0..entry_count], 0..) |*entry, index| {
        if (std.meta.eql(entry.box, box) and std.mem.eql(u8, entry.pathSlice(), path)) {
            return .{ .id = id_base + @as(u32, @intCast(index)), .size = entry.size };
        }
    }
    if (entry_count == max_entries) return null;
    var header: [header_bytes]u8 = undefined;
    const bytes = image_attachments.readImageHeaderBytes(path, &header) catch return null;
    const dims = image_data.imageDimensions(bytes) orelse return null;
    const entry = &entries[entry_count];
    @memcpy(entry.path[0..path.len], path);
    entry.path_len = path.len;
    entry.box = box;
    entry.size = fit(dims, box);
    entry.sent = false;
    entry_count += 1;
    return .{ .id = id_base + @as(u32, @intCast(entry_count - 1)), .size = entry.size };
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
        return transmitSequence(buf, id_base + @as(u32, @intCast(index)), entry.size, entry.pathSlice());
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
/// since tx does not read graphics replies.
fn transmitSequence(buf: *[max_transmit_bytes]u8, id: u32, size: Box, path: []const u8) []const u8 {
    var writer: std.Io.Writer = .fixed(buf);
    // `buf` holds the longest control data and path, which `preview` caps.
    writer.print("\x1b_Ga=T,U=1,q=2,f=100,t=f,i={d},c={d},r={d};", .{ id, size.cols, size.rows }) catch unreachable;
    const dest = writer.writableSlice(std.base64.standard.Encoder.calcSize(path.len)) catch unreachable;
    _ = std.base64.standard.Encoder.encode(dest, path);
    writer.writeAll("\x1b\\") catch unreachable;
    return writer.buffered();
}

/// Writes row `row` of `image`: its placeholder cells in its color, then
/// the terminal's text color again. A row past the image's last one is
/// spaces, so images of different heights side by side keep their columns.
pub fn writeRow(writer: *std.Io.Writer, image: Preview, row: u16) std.Io.Writer.Error!void {
    if (row >= image.size.rows) return writer.splatByteAll(' ', image.size.cols);
    const id = image.id;
    try writer.print("\x1b[38;2;{d};{d};{d}m", .{ (id >> 16) & 0xff, (id >> 8) & 0xff, id & 0xff });
    var col: u16 = 0;
    while (col < image.size.cols) : (col += 1) {
        try writer.writeAll(placeholder);
        try writeDiacritic(writer, row);
        // kitty's protocol gives a cell with no column diacritic the column
        // after its left neighbor's.
        if (col < diacritics.len) try writeDiacritic(writer, col);
    }
    try writer.writeAll("\x1b[39m");
}

fn writeDiacritic(writer: *std.Io.Writer, index: u16) std.Io.Writer.Error!void {
    var bytes: [4]u8 = undefined;
    // Every diacritic is a valid scalar value. A row index stays inside the
    // table (the comptime check on the boxes) and `writeRow` checks a column.
    const len = std.unicode.utf8Encode(diacritics[index], &bytes) catch unreachable;
    try writer.writeAll(bytes[0..len]);
}

/// Writes row `row` of each image in `images`, `gap` spaces apart.
fn writeRowOfImages(writer: *std.Io.Writer, images: []const Preview, row: u16) std.Io.Writer.Error!void {
    for (images, 0..) |image, index| {
        if (index > 0) try writer.splatByteAll(' ', gap);
        try writeRow(writer, image, row);
    }
}

pub const ComposerPreviews = struct {
    const max_previews = 16;
    const row_gap: u16 = 1;
    const Strip = struct { end: usize, top: u16, height: u16 };

    previews: [max_previews]Preview = undefined,
    strips: [max_previews]Strip = undefined,
    count: usize = 0,
    strip_count: usize = 0,
    strip_width: u16 = 0,
    rows: u16 = 0,

    pub fn measure(images: []const types.ImageAttachment, space: Box) ComposerPreviews {
        var layout: ComposerPreviews = .{};
        if (!enabled or space.cols == 0 or space.rows == 0) return layout;
        for (images) |image| {
            if (layout.count == max_previews) break;
            const shown = preview(image, composer_box) orelse continue;
            if (shown.size.cols > space.cols) continue;
            if (!layout.append(shown, space)) break;
        }
        return layout;
    }

    /// Places a thumbnail in the current strip or starts the next one.
    pub fn append(self: *ComposerPreviews, shown: Preview, space: Box) bool {
        if (self.count == max_previews or shown.size.cols > space.cols) return false;
        const next_width = @as(u32, self.strip_width) + gap + shown.size.cols;
        const wrap = self.strip_count > 0 and next_width > space.cols;
        if (self.strip_count == 0 or wrap) {
            const top = @as(u32, self.rows) + if (wrap) row_gap else 0;
            if (top + shown.size.rows > space.rows) return false;
            self.strips[self.strip_count] = .{ .end = self.count, .top = @intCast(top), .height = 0 };
            self.strip_count += 1;
            self.strip_width = shown.size.cols;
        } else {
            const strip = self.strips[self.strip_count - 1];
            if (@as(u32, strip.top) + shown.size.rows > space.rows) return false;
            self.strip_width = @intCast(next_width);
        }

        self.previews[self.count] = shown;
        self.count += 1;
        const strip = &self.strips[self.strip_count - 1];
        strip.end = self.count;
        strip.height = @max(strip.height, shown.size.rows);
        self.rows = strip.top + strip.height;
        return true;
    }

    pub fn writeRow(self: *const ComposerPreviews, writer: *std.Io.Writer, row: u16) std.Io.Writer.Error!void {
        var start: usize = 0;
        for (self.strips[0..self.strip_count]) |strip| {
            if (row < strip.top) return;
            if (row - strip.top < strip.height) {
                return writeRowOfImages(writer, self.previews[start..strip.end], row - strip.top);
            }
            start = strip.end;
        }
    }
};

test "supportedFor names kitty, Ghostty, and libghostty terminals outside multiplexers" {
    try std.testing.expect(supportedFor(.{ .term = "xterm-kitty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-ghostty" }));
    try std.testing.expect(supportedFor(.{ .term_program = "ghostty" }));
    try std.testing.expect(supportedFor(.{ .term = "xterm-256color", .term_program = "rex" }));
    try std.testing.expect(supportedFor(.{ .ghostty_resources_dir = "/Applications/Ghostty.app/Contents/Resources/ghostty" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-256color", .term_program = "Apple_Terminal" }));
    try std.testing.expect(!supportedFor(.{ .term = "xterm-ghostty", .tmux = "/tmp/tmux-501/default,1,0" }));
}

test "every diacritic is a zero-width mark, so a placeholder cell is one column" {
    const display_width = @import("../../core/shared/display_width.zig");
    var buf: [8]u8 = undefined;
    for (diacritics) |codepoint| {
        var bytes: [4]u8 = undefined;
        const len = try std.unicode.utf8Encode(codepoint, &bytes);
        const cell = try std.fmt.bufPrint(&buf, "{s}{s}", .{ placeholder, bytes[0..len] });
        try std.testing.expectEqual(@as(usize, 1), display_width.visibleWidthIgnoringAnsi(cell));
    }
}

test "fit keeps the aspect ratio inside the box" {
    // A 16:9 screenshot fills the width: 60 cols, 60 * 9 / 32 rounded up.
    try std.testing.expectEqual(Box{ .cols = 60, .rows = 17 }, fit(.{ .width = 1600, .height = 900 }, chat_box));
    // A tall phone shot fills the height instead.
    try std.testing.expectEqual(Box{ .cols = 23, .rows = 24 }, fit(.{ .width = 1170, .height = 2532 }, chat_box));
    try std.testing.expectEqual(Box{ .cols = 16, .rows = 4 }, fit(.{ .width = 1000, .height = 500 }, composer_box));
}

test "a row is one-column placeholder cells in the image color" {
    const display_width = @import("../../core/shared/display_width.zig");
    var buf: [2048]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    const image: Preview = .{ .id = 0x01_02_03, .size = .{ .cols = 10, .rows = 3 } };
    try writeRow(&writer, image, 2);
    const bytes = writer.buffered();
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x1b[38;2;1;2;3m"));
    try std.testing.expectEqual(@as(usize, 10), display_width.visibleWidthIgnoringAnsi(bytes));
    // The first cell is row 2 (U+030E), column 0 (U+0305).
    try std.testing.expect(std.mem.startsWith(u8, bytes["\x1b[38;2;1;2;3m".len..], placeholder ++ "\u{030E}\u{0305}"));
    // A row below the image is blank cells of its width.
    writer = .fixed(&buf);
    try writeRow(&writer, image, 3);
    try std.testing.expectEqualStrings("          ", writer.buffered());
}

test "the transmit sequence names the file and the image's size" {
    var buf: [max_transmit_bytes]u8 = undefined;
    const bytes = transmitSequence(&buf, 42, .{ .cols = 60, .rows = 17 }, "/tmp/a.png");
    try std.testing.expectEqualStrings("\x1b_Ga=T,U=1,q=2,f=100,t=f,i=42,c=60,r=17;L3RtcC9hLnBuZw==\x1b\\", bytes);
}

test "previewPath takes absolute PNG files, the session's copy first" {
    var png_path = "/tmp/a.png".*;
    var snapshot = "/tmp/tx-image-snapshots/image-1.bin".*;
    var png_type = "image/png".*;
    var jpeg_type = "image/jpeg".*;
    var relative = "a.png".*;
    var pasted = [_]u8{1};
    try std.testing.expectEqualStrings("/tmp/a.png", previewPath(.{ .path = &png_path, .media_type = &png_type }) orelse return error.NoPreview);
    // A pasted image holds its bytes inline and keeps a snapshot on disk.
    try std.testing.expectEqualStrings(&snapshot, previewPath(.{ .path = &png_path, .media_type = &png_type, .snapshot_path = &snapshot, .inline_data = &pasted }) orelse return error.NoPreview);
    try std.testing.expect(previewPath(.{ .path = &png_path, .media_type = &jpeg_type }) == null);
    try std.testing.expect(previewPath(.{ .path = &relative, .media_type = &png_type }) == null);
}
