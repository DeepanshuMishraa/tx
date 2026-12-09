// Renders submitted user turns and owns their row collection and wrapping.
const std = @import("std");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const display_width = @import("../../core/shared/display_width.zig");
const io_mod = @import("../../core/shared/io.zig");
const types = @import("../../core/shared/types.zig");
const image_attachments = @import("../../core/images/image_attachments.zig");
const image_preview = @import("../image_preview/image_preview.zig");
const visual_layout = @import("../input/visual_layout.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const vt_emulator = @import("../../core/terminal/engine.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

const shared_theme = @import("../../core/shared/theme.zig");
const ui_render = @import("../render.zig");

const reset_style = "\x1b[0m";
const prompt_text_style = "\x1b[1m";
const erase_cells_format = "\x1b[{d}X";
const default_background_style = "\x1b[49m";
/// The terminal's own text color and background, for text that leaves a
/// fill which set a text color of its own.
const default_colors_style = "\x1b[39;49m";
const user_turn_rail = "┃";
const osc8_prefix = "\x1b]8;;";
const osc8_terminator = "\x1b\\";
const osc8_close = osc8_prefix ++ osc8_terminator;

// The fill behind a sent message's text, for terminals without truecolor.
const dark_fill_fallback = "\x1b[48;5;236m";
const light_fill_fallback = "\x1b[48;5;255m";
// Without the terminal's background color, tx only guesses its side, so the
// gray brings its own text color: the text stays readable when the guess is
// wrong, such as TX_THEME=dark in a light terminal.
const guessed_dark_fill = dark_fill_fallback ++ "\x1b[38;5;255m";
const guessed_light_fill = light_fill_fallback ++ "\x1b[38;5;235m";
// How far the truecolor fill moves from the terminal's own background:
// toward white on a dark background, toward black on a light one.
const dark_tint_percent: u16 = 8;
const light_tint_percent: u16 = 5;
const fill_style_capacity = @max("\x1b[48;2;255;255;255m".len, guessed_dark_fill.len, guessed_light_fill.len);

/// The colors of a sent message's card. The main thread replaces them on a
/// theme or setting change while the Ctrl+O worker builds cards on its own
/// thread, so both go through `styles_mutex`, and each build works from one
/// copy.
const CardStyles = struct {
    marker: []const u8,
    accent: []const u8,
    /// The `message_background` setting. Off draws the card as it was
    /// before the fill: the rail and the text, with no fill bytes at all.
    filled: bool = false,
    /// Whether the fill sets a text color of its own, as a guessed fill does.
    /// Text that leaves the fill must then take the terminal's color back.
    fill_sets_foreground: bool = false,
    /// The theme uses only the terminal's own colors, so it draws no fill.
    palette_only: bool = false,
    /// Changes with every change to these styles, so a cache of drawn
    /// cards can tell that they are stale.
    generation: u32 = 0,
    fill_buf: [fill_style_capacity]u8,
    fill_len: usize,

    fn init(marker: []const u8, accent: []const u8, fill_style: []const u8) CardStyles {
        var styles: CardStyles = .{ .marker = marker, .accent = accent, .fill_buf = undefined, .fill_len = fill_style.len };
        @memcpy(styles.fill_buf[0..fill_style.len], fill_style);
        return styles;
    }

    fn fill(self: *const CardStyles) []const u8 {
        if (!self.filled) return "";
        return self.fill_buf[0..self.fill_len];
    }
};

var styles_mutex: std.Io.Mutex = .init;
var active_styles: CardStyles = .init(
    shared_theme.tx_dark.user_card_marker_style,
    shared_theme.tx_dark.user_card_accent_style,
    dark_fill_fallback,
);

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?Rgb, truecolor: bool) void {
    var fill_buf: [fill_style_capacity]u8 = undefined;
    var styles: CardStyles = .init(
        theme.user_card_marker_style,
        theme.user_card_accent_style,
        cardFillStyle(theme.light, terminal_bg, truecolor, &fill_buf),
    );
    // Only a guessed fill sets a text color; the others leave the text as
    // the terminal draws it.
    styles.fill_sets_foreground = terminal_bg == null;
    styles.palette_only = theme.palette_only;
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    const filled = active_styles.filled;
    const generation = active_styles.generation;
    active_styles = styles;
    active_styles.filled = filled;
    active_styles.generation = generation +% 1;
}

pub fn setFillEnabled(enabled: bool) void {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    if (active_styles.filled == enabled) return;
    active_styles.filled = enabled;
    active_styles.generation +%= 1;
}

/// Changes whenever the card's styles change.
pub fn stylesGeneration() u32 {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.generation;
}

pub fn fillEnabled() bool {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    return active_styles.filled;
}

/// One copy of the styles for a card build. NO_COLOR draws no fill even
/// with the setting on, so the card's bytes match a card without it.
fn currentStyles() CardStyles {
    styles_mutex.lockUncancelable(io_mod.getIo());
    defer styles_mutex.unlock(io_mod.getIo());
    var styles = active_styles;
    if (!vt_emulator.colors_enabled or styles.palette_only) styles.filled = false;
    return styles;
}

pub fn promptMarkerStyle() []const u8 {
    return currentStyles().marker;
}

/// The escape that fills a sent message's text: the terminal background
/// tinted a little in truecolor, or a fixed gray. With a background color the
/// theme is on its side, since a named theme resolves to the side the
/// terminal reports. Returns a slice of `buf` or of a constant.
fn cardFillStyle(
    light: bool,
    terminal_bg: ?Rgb,
    truecolor: bool,
    buf: *[fill_style_capacity]u8,
) []const u8 {
    const bg = terminal_bg orelse return if (light) guessed_light_fill else guessed_dark_fill;
    const fallback = if (light) light_fill_fallback else dark_fill_fallback;
    if (!truecolor) return fallback;
    const target: u8 = if (light) 0 else 255;
    const percent = if (light) light_tint_percent else dark_tint_percent;
    var writer: std.Io.Writer = .fixed(buf);
    writer.print("\x1b[48;2;{d};{d};{d}m", .{
        tintChannel(bg.r, target, percent),
        tintChannel(bg.g, target, percent),
        tintChannel(bg.b, target, percent),
    }) catch return fallback;
    return writer.buffered();
}

fn tintChannel(value: u8, target: u8, percent: u16) u8 {
    const kept: u16 = 100 - percent;
    return @intCast((@as(u16, value) * kept + @as(u16, target) * percent) / 100);
}

/// The columns a message's text may use: from the column after the rail's
/// space to the screen's last column, or, with the fill, to the column where
/// the fill ends, so that no character lands in the column the fill leaves
/// clear. Zero when the screen is too narrow for a text column.
fn cardTextWidth(cols: u16, filled: bool) usize {
    const last_text_column = if (filled) cols -| fill_edge_columns else cols;
    return if (last_text_column >= text_start_column) last_text_column - text_start_column + 1 else 0;
}

/// The columns the fill leaves on the terminal's background at each side of
/// a row: the rail's on the left, and the same count before the right edge.
const fill_edge_columns: u16 = 1;

/// Ends a card row. With the fill, the blank cells up to the fill's last
/// column take the fill's color by an erase that keeps the cursor still, and
/// text in a column past it takes the terminal's own colors back. The text
/// stays where it wraps.
fn emitRow(writer: *std.Io.Writer, content: []const u8, cols: u16, styles: *const CardStyles) !void {
    if (!styles.filled) {
        try writer.writeAll(content);
    } else {
        const fill_end = cols - fill_edge_columns;
        const width = display_width.visibleWidthIgnoringAnsi(content);
        if (width <= fill_end) {
            try writer.writeAll(content);
            if (width < fill_end) try writer.print(erase_cells_format, .{fill_end - width});
        } else {
            const on_fill = display_width.prefixByWidthIgnoringAnsi(content, fill_end);
            try writer.writeAll(on_fill);
            try writer.writeAll(if (styles.fill_sets_foreground) default_colors_style else default_background_style);
            try writer.writeAll(content[on_fill.len..]);
        }
    }
    try writer.writeAll(reset_style);
    try writer.writeByte('\n');
}

fn isBreakSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn lastSpaceIn(slice: []const u8) ?usize {
    var i: usize = slice.len;
    while (i > 0) {
        i -= 1;
        if (isBreakSpace(slice[i])) return i;
    }
    return null;
}

/// Whether `slice` draws anything but spaces and tabs.
fn hasVisibleText(slice: []const u8) bool {
    var i: usize = 0;
    while (i < slice.len) {
        if (slice[i] == 0x1b) {
            i = display_width.ansiSequenceEnd(slice, i);
            continue;
        }
        if (!isBreakSpace(slice[i])) return true;
        i += 1;
    }
    return false;
}

// Returns display-safe keep and skip boundaries, preferring whitespace. A
// zero `keep_bytes` with a nonzero `skip_bytes` is whitespace at a wrap
// point, which draws no row.
const WrapCut = struct { keep_bytes: usize, skip_bytes: usize };

fn wrapCut(text: []const u8, row_budget: usize) WrapCut {
    if (row_budget == 0) return .{ .keep_bytes = 0, .skip_bytes = 0 };
    const prefix = display_width.prefixByWidthIgnoringAnsi(text, row_budget);
    if (prefix.len == text.len) return .{ .keep_bytes = prefix.len, .skip_bytes = prefix.len };

    // The space right after the row's last column is a break too, so a word
    // that ends in that column stays on the row. A break with only spaces
    // before it, inside a line's indentation, would leave them alone on a
    // row, so the row is cut instead.
    const space = if (isBreakSpace(text[prefix.len])) prefix.len else lastSpaceIn(prefix);
    if (space) |sp| {
        // The row ends at its last word: the spaces before the break stay
        // off it too.
        const kept = std.mem.trimEnd(u8, text[0..sp], " \t");
        if (hasVisibleText(text[0..sp])) return .{ .keep_bytes = kept.len, .skip_bytes = sp + 1 };
    }

    // Force one display unit when no break point fits so the loop advances.
    if (prefix.len == 0) {
        var end: usize = 0;
        while (end < text.len and text[end] == 0x1b) {
            end = display_width.ansiSequenceEnd(text, end);
        }
        const unit = display_width.displayUnitAt(text, end);
        if (unit.byte_len == 0) return .{ .keep_bytes = 0, .skip_bytes = text.len };
        return .{ .keep_bytes = end + unit.byte_len, .skip_bytes = end + unit.byte_len };
    }
    // An indentation wider than the row is a wrap point itself.
    if (!hasVisibleText(prefix)) return .{ .keep_bytes = 0, .skip_bytes = prefix.len };
    return .{ .keep_bytes = prefix.len, .skip_bytes = prefix.len };
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentation(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        null,
    ) catch |err| switch (err) {
        error.InputPending => unreachable,
        else => |other| return other,
    };
}

pub fn buildUserPromptCardWithSkillTokensForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        null,
    );
}

pub fn buildUserPromptCardTailForTerminalPresentationInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    max_rows: usize,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) ![]u8 {
    // The pending-frame path retains only the newest rows that fit its current
    // transcript band; canonical formatting remains shared with ordinary turns.
    return buildUserPromptCardWithSkillTokensAndLinksInterruptible(
        alloc,
        text,
        images,
        cols,
        skill_tokens,
        true,
        checkpoint,
        max_rows,
    );
}

fn buildUserPromptCardWithSkillTokensAndLinksInterruptible(
    alloc: std.mem.Allocator,
    text: []const u8,
    images: []const types.ImageAttachment,
    cols: u16,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    linked_images: bool,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
) ![]u8 {
    var styles = currentStyles();
    // The fill leaves one clear column on each side of the text, so it needs
    // a screen wide enough for a text column between them. A narrower screen
    // draws the card without it, exactly as it draws with the setting off.
    if (cardTextWidth(cols, true) == 0) styles.filled = false;
    const window = cardTextWidth(cols, styles.filled);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    if (window == 0) {
        try build_checkpoint.consume(checkpoint, text.len +| images.len);
        return out.toOwnedSlice();
    }
    if (text.len == 0 and images.len == 0) {
        return out.toOwnedSlice();
    }

    // A prompt can carry another agent's words, such as a parent's task for
    // a subagent, so its own control bytes show as escapes instead of
    // reaching the terminal.
    const safe = try terminalSafePrompt(alloc, text, skill_tokens);
    defer safe.deinit(alloc);
    const token_text = if (safe.tokens.len > 0)
        try renderSkillTokensForCard(alloc, safe.text, safe.tokens, &styles)
    else
        safe.text;
    defer if (safe.tokens.len > 0) alloc.free(token_text);

    var expanded_buf: std.Io.Writer.Allocating = .init(alloc);
    defer expanded_buf.deinit();
    if (images.len > 0) {
        _ = if (linked_images)
            try image_attachments.expandPlaceholdersWithLinkedBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            )
        else
            try image_attachments.expandPlaceholdersWithBadges(
                alloc,
                &expanded_buf.writer,
                token_text,
                images,
                null,
            );
    } else {
        try expanded_buf.writer.writeAll(token_text);
    }
    const display_text = expanded_buf.written();

    var rows: std.ArrayList([]const u8) = .empty;
    defer {
        for (rows.items) |r| alloc.free(r);
        rows.deinit(alloc);
    }

    var row_buf: std.Io.Writer.Allocating = .init(alloc);
    defer row_buf.deinit();

    try collectLogicalLinesWithFirstPrefix(
        alloc,
        &rows,
        &row_buf,
        display_text,
        cols,
        window,
        &styles,
        checkpoint,
        max_rows,
    );
    try appendThumbnailRows(alloc, &rows, &row_buf, images, window, &styles, max_rows);

    for (rows.items) |content| {
        try emitRow(&out.writer, content, cols, &styles);
    }

    return out.toOwnedSlice();
}

/// A prompt's text ready to draw, with its skill tokens moved to match.
const SafePrompt = struct {
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
    owned: bool = false,

    fn deinit(self: SafePrompt, alloc: std.mem.Allocator) void {
        if (!self.owned) return;
        alloc.free(self.text);
        alloc.free(self.tokens);
    }
};

/// `text` with every control byte but line breaks and tabs shown as its
/// escape, by `text_utils.appendTerminalSafeText`, and each of `tokens`
/// moved onto the same characters. Borrows both when nothing needs escaping.
fn terminalSafePrompt(
    alloc: std.mem.Allocator,
    text: []const u8,
    tokens: []const visual_layout.SkillTokenSpan,
) !SafePrompt {
    if (text_utils.isTerminalSafeText(text)) return .{ .text = text, .tokens = tokens };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    const moved = try alloc.alloc(visual_layout.SkillTokenSpan, tokens.len);
    errdefer alloc.free(moved);
    var pos: usize = 0;
    for (tokens, moved) |token, *slot| {
        slot.* = token;
        // renderSkillTokensForCard skips a span out of order or out of
        // range; an empty span keeps it skipped.
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) {
            slot.raw_start = 0;
            slot.raw_end = 0;
            continue;
        }
        try text_utils.appendTerminalSafeText(alloc, &out, text[pos..token.raw_start]);
        slot.raw_start = out.items.len;
        try text_utils.appendTerminalSafeText(alloc, &out, text[token.raw_start..token.raw_end]);
        slot.raw_end = out.items.len;
        pos = token.raw_end;
    }
    try text_utils.appendTerminalSafeText(alloc, &out, text[pos..]);
    return .{ .text = try out.toOwnedSlice(alloc), .tokens = moved, .owned = true };
}

fn renderSkillTokensForCard(
    alloc: std.mem.Allocator,
    text: []const u8,
    skill_tokens: []const visual_layout.SkillTokenSpan,
    styles: *const CardStyles,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    var pos: usize = 0;
    for (skill_tokens) |token| {
        if (token.raw_start < pos or token.raw_end > text.len or token.raw_start >= token.raw_end) continue;
        if (token.name.len == 0) continue;

        try out.writer.writeAll(text[pos..token.raw_start]);
        try out.writer.writeAll(ui_render.skillStyle());
        try out.writer.writeAll(token.name);
        try out.writer.writeAll(reset_style);
        try out.writer.writeAll(styles.fill());
        try out.writer.writeAll(prompt_text_style);
        pos = token.raw_end;
    }
    try out.writer.writeAll(text[pos..]);
    return try out.toOwnedSlice();
}

// Dupes `content` into the row list.
fn appendRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
) !void {
    const dup = try alloc.dupe(u8, content);
    errdefer alloc.free(dup);
    try rows.append(alloc, dup);
}

fn appendVisibleRow(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    content: []const u8,
    max_rows: ?usize,
) !void {
    if (max_rows) |limit| {
        if (limit == 0) return;
        if (rows.items.len == limit) {
            alloc.free(rows.orderedRemove(0));
        }
    }
    try appendRow(alloc, rows, content);
}

// The rail keeps the terminal's own background; the fill starts at the
// column right after it.
fn writeRowPrefix(writer: *std.Io.Writer, styles: *const CardStyles) !void {
    try writer.writeAll(styles.marker);
    try writer.writeAll(user_turn_rail);
    try writer.writeAll(reset_style);
    try writer.writeAll(styles.fill());
    try writer.writeByte(' ');
    try writer.writeAll(prompt_text_style);
}

/// Draws each image that has a preview under the message's text, one under
/// another, as large as `image_preview.chat_box` and `window` allow.
fn appendThumbnailRows(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    row_buf: *std.Io.Writer.Allocating,
    images: []const types.ImageAttachment,
    window: usize,
    styles: *const CardStyles,
    max_rows: ?usize,
) !void {
    const box: image_preview.Box = .{
        .cols = @intCast(@min(window, image_preview.chat_box.cols)),
        .rows = image_preview.chat_box.rows,
    };
    for (images) |image| {
        const shown = image_preview.preview(image, box) orelse continue;
        // A blank rail row parts the image from the text or image above it.
        row_buf.clearRetainingCapacity();
        try writeRowPrefix(&row_buf.writer, styles);
        try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
        var row: u16 = 0;
        while (row < shown.size.rows) : (row += 1) {
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            try image_preview.writeRow(&row_buf.writer, shown, row);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
        }
    }
}

/// The column where a card row's text starts, after the rail and its space.
const text_start_column: u16 = 3;

/// One card row of a line that has tabs, with each tab as the spaces a
/// terminal skips to its next tab stop. A terminal leaves the cells a tab
/// skips unpainted, so a raw tab leaves a gap in the fill, and `emitRow`
/// could not count its width.
const TabExpandedRow = struct {
    text: std.ArrayList(u8) = .empty,
    /// For each byte of `text`, how many bytes of the line it ends.
    line_ends: std.ArrayList(usize) = .empty,
    /// How many bytes of the line `text` covers.
    line_bytes: usize = 0,

    fn deinit(self: *TabExpandedRow, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
        self.line_ends.deinit(alloc);
    }

    /// Expands the start of `line` up to one display unit past `window`
    /// columns, so `wrapCut` sees where the row must break. A tab at a full
    /// row is one space past it, the row's wrap point. Returns the text; it
    /// lives until the next call.
    fn expand(self: *TabExpandedRow, alloc: std.mem.Allocator, line: []const u8, window: usize, cols: u16) ![]const u8 {
        self.text.clearRetainingCapacity();
        self.line_ends.clearRetainingCapacity();
        var width: usize = 0;
        var index: usize = 0;
        while (index < line.len and width <= window) {
            if (line[index] == 0x1b) {
                const end = display_width.ansiSequenceEnd(line, index);
                try self.append(alloc, line[index..end], end);
                index = end;
                continue;
            }
            if (line[index] == '\t') {
                if (width >= window) {
                    // The row is full, so the tab is whitespace at the wrap
                    // point. It stays one space past the row, so `wrapCut`
                    // breaks there as it breaks at a space: after text the
                    // tab ends the row, and after only indentation no row is
                    // drawn. The next row starts with the text after it.
                    try self.append(alloc, " ", index + 1);
                    self.line_bytes = index + 1;
                    return self.text.items;
                }
                // `width < window` keeps the column inside the screen.
                const column: u16 = @intCast(text_start_column + width);
                // A tab that starts in the last column the row can fill
                // covers no column of this row, since the tab stops stop at
                // the right margin. It stays one space, so the row still
                // breaks at the tab as it does without the fill.
                const advance = @max(1, display_width.nextTabStopColumn(column, cols) - column);
                for (0..advance) |_| try self.append(alloc, " ", index + 1);
                width += advance;
                index += 1;
                continue;
            }
            const unit = display_width.displayUnitAt(line, index);
            try self.append(alloc, line[index .. index + unit.byte_len], index + unit.byte_len);
            width += unit.cell_width;
            index += unit.byte_len;
        }
        self.line_bytes = index;
        return self.text.items;
    }

    fn append(self: *TabExpandedRow, alloc: std.mem.Allocator, bytes: []const u8, line_end: usize) !void {
        try self.text.appendSlice(alloc, bytes);
        try self.line_ends.appendNTimes(alloc, line_end, bytes.len);
    }

    /// How many bytes of the line the first `text_bytes` bytes of `text`
    /// cover. A cut inside a tab's spaces takes the whole tab.
    fn lineBytesFor(self: *const TabExpandedRow, text_bytes: usize) usize {
        if (text_bytes == self.text.items.len) return self.line_bytes;
        if (text_bytes == 0) return 0;
        return self.line_ends.items[text_bytes - 1];
    }
};

fn hyperlinkStateAfter(fragment: []const u8, initial: ?[]const u8) ?[]const u8 {
    var active = initial;
    var offset: usize = 0;
    while (std.mem.findPos(u8, fragment, offset, osc8_prefix)) |start| {
        const target_start = start + osc8_prefix.len;
        const target_end = std.mem.findPos(
            u8,
            fragment,
            target_start,
            osc8_terminator,
        ) orelse break;
        const sequence_end = target_end + osc8_terminator.len;
        active = if (target_end == target_start)
            null
        else
            fragment[start..sequence_end];
        offset = sequence_end;
    }
    return active;
}

// Wraps `text` onto rows and repeats the rail so adjacent rows stay connected.
fn collectLogicalLinesWithFirstPrefix(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList([]const u8),
    row_buf: *std.Io.Writer.Allocating,
    text: []const u8,
    cols: u16,
    window: usize,
    styles: *const CardStyles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
    max_rows: ?usize,
) !void {
    var tabs: TabExpandedRow = .{};
    defer tabs.deinit(alloc);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        try build_checkpoint.tick(checkpoint);
        var active_hyperlink: ?[]const u8 = null;
        var remaining = line;
        var line_rows: usize = 0;
        // Without the fill a raw tab draws as it always did.
        const line_has_tab = styles.filled and std.mem.findScalar(u8, line, '\t') != null;
        while (true) {
            // A row after a wrap starts at its first character, never at the
            // spaces of the wrap point.
            if (remaining.len < line.len) remaining = display_width.trimBreakWhitespace(remaining);
            if (remaining.len == 0) break;
            const row_text = if (line_has_tab) try tabs.expand(alloc, remaining, window, cols) else remaining;
            const c = wrapCut(row_text, window);
            const used = if (line_has_tab) tabs.lineBytesFor(c.skip_bytes) else c.skip_bytes;
            try build_checkpoint.consume(checkpoint, @max(c.keep_bytes, used));
            if (c.keep_bytes == 0) {
                remaining = remaining[used..];
                continue;
            }
            const fragment = row_text[0..c.keep_bytes];
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            if (active_hyperlink) |opener| try row_buf.writer.writeAll(opener);
            try row_buf.writer.writeAll(fragment);
            active_hyperlink = hyperlinkStateAfter(fragment, active_hyperlink);
            if (active_hyperlink != null) try row_buf.writer.writeAll(osc8_close);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
            line_rows += 1;
            remaining = remaining[used..];
        }
        // An empty line, or one of only spaces wider than the row, still
        // draws its rail.
        if (line_rows == 0) {
            row_buf.clearRetainingCapacity();
            try writeRowPrefix(&row_buf.writer, styles);
            try appendVisibleRow(alloc, rows, row_buf.written(), max_rows);
        }
    }
}
