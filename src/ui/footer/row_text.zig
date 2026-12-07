const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const ui_render = @import("../render.zig");
const render_request = @import("../render_request.zig");
const render_engine = @import("../render_engine.zig");
const transcript_blocks = render_engine.transcript_blocks;

const Allocator = std.mem.Allocator;

pub const max_top_row_len: usize = 512;

pub fn composeDividerRow(alloc: Allocator, width: u16) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    try row.appendSlice(alloc, ui_render.divider_style);
    var col: u16 = 0;
    while (col < width) : (col += 1) {
        try row.appendSlice(alloc, "\xe2\x94\x80"); // ─ (U+2500)
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// Appends `bytes` cut to `width` columns, each line break drawn as a space.
/// An escape sequence goes with the character after it: when that character
/// does not fit, the sequence stays out with it, unless it only turns styles
/// off. A link that the drawn part leaves open is closed at the cut, so what
/// the caller writes after it stays out of the link.
pub fn appendClipped(alloc: Allocator, out: *std.ArrayList(u8), bytes: []const u8, width: u16) !void {
    const width_usize: usize = width;
    if (width_usize == 0) return;

    var visible: usize = 0;
    var i: usize = 0;
    // The escape sequences after the last drawn character start here.
    var escapes_start: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(bytes, i);
            continue;
        }
        const line_break = bytes[i] == '\n' or bytes[i] == '\r';
        const unit: display_width.DisplayUnit = if (line_break)
            .{ .byte_len = 1, .cell_width = 1 }
        else
            display_width.displayUnitAt(bytes, i);
        if (unit.byte_len == 0) break;
        if (visible + unit.cell_width > width_usize) break;

        try out.appendSlice(alloc, bytes[escapes_start..i]);
        if (line_break) {
            try out.append(alloc, ' ');
        } else {
            try out.appendSlice(alloc, bytes[i .. i + unit.byte_len]);
        }
        visible += unit.cell_width;
        i += unit.byte_len;
        escapes_start = i;
    }
    if (i >= bytes.len) return out.appendSlice(alloc, bytes[escapes_start..]);

    try appendStylesOff(alloc, out, bytes[escapes_start..i]);
    if (transcript_blocks.linkOpenAfter(bytes[0..escapes_start])) try out.appendSlice(alloc, transcript_blocks.link_close);
}

/// Appends the sequences in `escapes` that only turn styles off.
fn appendStylesOff(alloc: Allocator, out: *std.ArrayList(u8), escapes: []const u8) !void {
    var i: usize = 0;
    while (i < escapes.len) {
        const end = @max(display_width.ansiSequenceEnd(escapes, i), i + 1);
        if (onlyTurnsStylesOff(escapes[i..end])) try out.appendSlice(alloc, escapes[i..end]);
        i = end;
    }
}

/// SGR parameters that turn a style off: all of them, then bold and dim,
/// italic, underline, blink, inverse, hidden, strikethrough, the foreground,
/// and the background.
const style_off_parameters = [_][]const u8{ "", "0", "22", "23", "24", "25", "27", "28", "29", "39", "49" };

fn onlyTurnsStylesOff(sequence: []const u8) bool {
    if (sequence.len < 3 or !std.mem.startsWith(u8, sequence, "\x1b[") or sequence[sequence.len - 1] != 'm') return false;
    var parameters = std.mem.splitScalar(u8, sequence[2 .. sequence.len - 1], ';');
    while (parameters.next()) |parameter| {
        for (style_off_parameters) |off| {
            if (std.mem.eql(u8, parameter, off)) break;
        } else return false;
    }
    return true;
}

const EllipsisPlacement = enum {
    trailing,
    middle,
    prefix_biased,
};

pub fn appendSingleLineEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .trailing);
}

pub fn appendSingleLineMiddleEllipsized(alloc: Allocator, out: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    return appendProjectedSingleLine(alloc, out, text, width, .middle);
}

fn appendProjectedSingleLine(
    alloc: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    width: usize,
    placement: EllipsisPlacement,
) !void {
    if (width == 0) return;

    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(alloc);
    for (text) |byte| {
        try normalized.append(alloc, if (byte == '\n' or byte == '\r') ' ' else byte);
    }

    if (display_width.visibleWidth(normalized.items) <= width) {
        try out.appendSlice(alloc, normalized.items);
        return;
    }
    if (width == 1) {
        try out.appendSlice(alloc, "…");
        return;
    }

    const content_width = width - 1;
    switch (placement) {
        .trailing => {
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, content_width));
            try out.appendSlice(alloc, "…");
        },
        .middle => {
            const prefix_width = (content_width + 1) / 2;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
        .prefix_biased => {
            const prefix_width = content_width - content_width / 4;
            const suffix_width = content_width - prefix_width;
            try out.appendSlice(alloc, display_width.prefixByWidth(normalized.items, prefix_width));
            try out.appendSlice(alloc, "…");
            try out.appendSlice(alloc, display_width.suffixByWidth(normalized.items, suffix_width));
        },
    }
}

pub fn appendAbsoluteColumn(alloc: Allocator, out: *std.ArrayList(u8), col: u16) !void {
    var buf: [16]u8 = undefined;
    const seq = try std.mem.print(&buf, "\x1b[{d}G", .{col});
    try out.appendSlice(alloc, seq);
}

/// Pads `out` with spaces until its visible width reaches `target_col`.
/// No-op when the row is already at or past the column.
/// Appends untrusted text as one line: control bytes escaped, whitespace
/// flattened, and the end ellipsized to `width` columns.
pub fn appendTerminalSafeSingleLine(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendSingleLineEllipsized(alloc, row, encoded.bytes, width);
}

/// `appendClipped` for untrusted text: control bytes escaped and whitespace
/// flattened, as `appendTerminalSafeSingleLine` draws it, and the end cut at
/// `width` columns with no ellipsis.
pub fn appendTerminalSafeClipped(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: u16) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendClipped(alloc, row, encoded.bytes, width);
}

/// `appendTerminalSafeSingleLine` that cuts the middle, for ids whose start
/// and end both matter.
pub fn appendTerminalSafeSingleLineMiddleEllipsized(alloc: Allocator, row: *std.ArrayList(u8), text: []const u8, width: usize) !void {
    var encoded = try text_utils.encodeTerminalSafeInline(alloc, text, safe_single_line_bytes);
    defer encoded.deinit(alloc);
    try appendSingleLineMiddleEllipsized(alloc, row, encoded.bytes, width);
}

const safe_single_line_bytes = 4096;
/// Text longer than this is wider than any row, so only its start is measured.
const max_measured_bytes = 1024;
/// Room to flatten and escape `max_measured_bytes`, which can grow four times.
const measure_buffer_bytes = 12 * 1024;

/// Cells `appendTerminalSafeSingleLine` takes for `text` when it has room, so
/// a column sized with it fits what is drawn: line breaks and tabs become one
/// space, and control bytes become visible escapes.
pub fn terminalSafeSingleLineWidth(text: []const u8) usize {
    var buffer: [measure_buffer_bytes]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const measured = measuredPrefix(text);
    // The buffer holds every measured prefix, so this never runs; a wide
    // guess only makes the column give up its room to the others.
    const encoded = text_utils.encodeTerminalSafeInline(fixed.allocator(), measured, safe_single_line_bytes) catch
        return max_measured_bytes;
    return display_width.visibleWidth(encoded.bytes);
}

/// The start of `text` that flattens to about `max_measured_bytes`. A run of
/// whitespace flattens to one space, and leading whitespace to none, so a
/// long run cannot hide the text after it.
fn measuredPrefix(text: []const u8) []const u8 {
    var kept: usize = 0;
    var after_space = true;
    for (text, 0..) |byte, index| {
        if (std.ascii.isWhitespace(byte)) {
            if (!after_space) kept += 1;
            after_space = true;
            continue;
        }
        after_space = false;
        kept += 1;
        if (kept >= max_measured_bytes) return text[0 .. index + 1];
    }
    return text;
}

/// A dim label, then its value from `value_col`; both untrusted text.
pub fn composeFactRow(alloc: Allocator, label: []const u8, value: []const u8, width: u16, value_col: usize, value_style: []const u8) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, ui_render.dim_style);
    if (width > 4) try row.appendSlice(alloc, "  ");
    const col = @min(value_col, width);
    try appendTerminalSafeSingleLine(alloc, &row, label, col -| 2);
    try appendSpacesToColumn(alloc, &row, col);
    try row.appendSlice(alloc, ui_render.reset_style);
    try row.appendSlice(alloc, value_style);
    try appendTerminalSafeSingleLine(alloc, &row, value, @as(usize, width) -| col);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// One styled line of untrusted text, indented.
pub fn composeTextRow(alloc: Allocator, text: []const u8, width: u16, style: []const u8, indent: usize) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    errdefer row.deinit(alloc);
    try row.appendSlice(alloc, style);
    if (indent > 0) try row.appendNTimes(alloc, ' ', @min(indent, width));
    try appendTerminalSafeSingleLine(alloc, &row, text, @as(usize, width) -| indent);
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The marker and the space after it.
pub const loading_marker_width: usize = 2;

/// Puts fx's working marker in a row that shows something loading, such as a
/// server that connects: the `•` of `• Thinking`, blinking with it at
/// animation phase `phase`. Its off half is blank, so the text after it stays
/// still. Returns the columns it took, 0 when `room` is too narrow for it.
/// A frame that shows it must keep animation frames coming, through
/// `ComposedFooterFrame.loading_marker_visible`.
pub fn appendLoadingMarker(alloc: Allocator, row: *std.ArrayList(u8), phase: i16, room: usize) !usize {
    if (room < loading_marker_width) return 0;
    if (render_request.markerBlinkVisible(phase)) {
        try row.appendSlice(alloc, ui_render.permission_auto_style);
        try row.appendSlice(alloc, "•");
        try row.appendSlice(alloc, ui_render.reset_style);
        try row.append(alloc, ' ');
    } else {
        try row.appendSlice(alloc, "  ");
    }
    return loading_marker_width;
}

pub fn appendSpacesToColumn(alloc: Allocator, out: *std.ArrayList(u8), target_col: usize) !void {
    const current = display_width.visibleWidthIgnoringAnsi(out.items);
    if (current >= target_col) return;
    try out.appendNTimes(alloc, ' ', target_col - current);
}
