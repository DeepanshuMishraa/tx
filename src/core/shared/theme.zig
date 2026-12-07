//! Built-in color themes and theme.json parsing.
//!
//! `fx_dark` and `fx_light` retain their historical palette bytes. The ui
//! keeps diff marker accents off until a theme is explicitly selected. Both
//! core presentation and ui rendering resolve their themed values from here.
//! A theme file uses either the native fx slot schema or the VS Code theme
//! schema (`colors` + `tokenColors`), so editor themes like GitHub Dark apply
//! directly. Hex colors resolve to truecolor escapes when the terminal
//! supports them, otherwise they quantize to the xterm-256 palette.
//! `src/core/themes/` finds themes by name and loads them.

const std = @import("std");
const cold_blob = @import("cold_blob.zig");
const debug_trace = @import("debug_trace.zig");

pub const Rgb = struct { r: u8, g: u8, b: u8 };

pub const SyntaxPalette = struct {
    /// `syntax: false` in a native theme turns syntax highlighting off; the
    /// style slots keep their defaults but the highlighter passes text through.
    enabled: bool = true,
    keyword_style: []const u8,
    string_style: []const u8,
    number_style: []const u8,
    comment_style: []const u8,
    /// Command words (the grammar's variable.function).
    function_style: []const u8,
    /// `$VAR`, `${VAR}`, and `~` references.
    variable_style: []const u8,
    /// `&&`, `|`, redirects, glob stars.
    operator_style: []const u8,
    /// Language literals such as `true`, `null`, and `None`. Follows
    /// `number` when a theme sets that slot and not this one.
    constant_style: []const u8,
    /// PascalCase names in code, which most languages use for types.
    /// Empty leaves them plain.
    type_style: []const u8 = "",
    /// Brackets, commas, semicolons, dots, and colons in code. Empty leaves
    /// them plain.
    punctuation_style: []const u8 = "",
    /// Names called in code (`name(`). Set from a theme's `function` slot;
    /// empty, as in the builtins, leaves calls plain.
    code_function_style: []const u8 = "",
};

pub const Theme = struct {
    name: []const u8,
    light: bool,

    divider_style: []const u8,
    hint_style: []const u8,
    statusline_style: []const u8,
    tag_style: []const u8,
    subtitle_style: []const u8,
    system_notice_label_style: []const u8,
    system_notice_text_style: []const u8,
    dim_style: []const u8,
    warning_style: []const u8,
    green_style: []const u8,
    red_style: []const u8,
    diff_added_style: []const u8,
    diff_removed_style: []const u8,
    /// The changed part of a removed or added line paired with its
    /// counterpart. Empty leaves the whole line in its diff color.
    diff_added_word_style: []const u8 = "",
    diff_removed_word_style: []const u8 = "",
    // When selected, the line number and +/- sign carry the diff color:
    // green for additions (#30A46C), red for deletions (#E5484D).
    // Unconfigured builtins keep markers monochrome. Both truecolor and
    // 256-color variants ship in each theme for terminal capability selection.
    diff_added_marker_truecolor: []const u8,
    diff_removed_marker_truecolor: []const u8,
    diff_added_marker_fallback: []const u8,
    diff_removed_marker_fallback: []const u8,
    approval_button_inactive_style: []const u8,
    selected_completion_style: []const u8,
    permission_auto_style: []const u8,
    /// The activity marker while fx works. Follows `permission_auto` when a
    /// theme sets that slot and not this one.
    accent_style: []const u8,
    user_card_marker_style: []const u8,
    user_card_accent_style: []const u8,
    inline_code_open: []const u8,
    task_completed_open: []const u8,
    /// Markdown headings, quote rails, list markers, and rules. Empty keeps
    /// the terminal attributes alone (bold, dim, underline).
    heading_open: []const u8 = "",
    quote_open: []const u8 = "",
    list_marker_open: []const u8 = "",
    rule_open: []const u8 = "",
    tool_stdout_style: []const u8,
    tool_stderr_style: []const u8,
    link_style: []const u8,
    /// Colors that tell agents apart, picked per agent name. Empty leaves
    /// names in the surrounding text color.
    agent_1_style: []const u8 = "",
    agent_2_style: []const u8 = "",
    agent_3_style: []const u8 = "",
    agent_4_style: []const u8 = "",
    agent_5_style: []const u8 = "",
    agent_6_style: []const u8 = "",
    /// The terminal's default text color while the theme is active: reply
    /// text and everything else fx writes without a color. Null leaves the
    /// terminal's own color.
    foreground: ?Rgb = null,
    /// Only the terminal's own colors: its default text color and its 16
    /// palette colors, with bold and reverse, and no fills.
    palette_only: bool = false,
    syntax: SyntaxPalette,
};

pub const fx_dark: Theme = .{
    .name = "fx-dark",
    .light = false,

    .divider_style = "\x1b[38;5;240m",
    .hint_style = "\x1b[38;5;255m",
    .statusline_style = "\x1b[38;5;245m",
    .tag_style = "\x1b[1;38;5;255m",
    .subtitle_style = "\x1b[1;38;5;255m",
    .system_notice_label_style = "\x1b[1;38;5;252m",
    .system_notice_text_style = "\x1b[38;5;250m",
    .dim_style = "\x1b[38;5;245m",
    .warning_style = "\x1b[38;5;252m",
    .green_style = "\x1b[38;5;252m",
    .red_style = "\x1b[38;5;252m",
    .diff_added_style = "\x1b[38;5;252m",
    .diff_removed_style = "\x1b[38;5;252m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;239m\x1b[38;5;255m",
    .selected_completion_style = "\x1b[1;38;5;255m",
    .permission_auto_style = "\x1b[38;5;252m",
    .accent_style = "\x1b[38;5;252m",
    .user_card_marker_style = "\x1b[38;5;255m",
    .user_card_accent_style = "\x1b[38;5;252m",
    .inline_code_open = "\x1b[38;5;255m",
    .task_completed_open = "\x1b[38;5;252m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .link_style = "\x1b[38;5;75m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;252m",
        .string_style = "\x1b[38;5;250m",
        .number_style = "\x1b[38;5;250m",
        .comment_style = "\x1b[38;5;245m",
        .function_style = "\x1b[38;5;252m",
        .variable_style = "\x1b[38;5;252m",
        .operator_style = "\x1b[38;5;252m",
        .constant_style = "\x1b[38;5;250m",
    },
};

pub const fx_light: Theme = .{
    .name = "fx-light",
    .light = true,

    .divider_style = "\x1b[38;5;250m",
    .hint_style = "\x1b[38;5;235m",
    .statusline_style = "\x1b[38;5;241m",
    .tag_style = "\x1b[1;38;5;235m",
    .subtitle_style = "\x1b[1;38;5;235m",
    .system_notice_label_style = "\x1b[1;38;5;238m",
    .system_notice_text_style = "\x1b[38;5;241m",
    .dim_style = "\x1b[38;5;247m",
    .warning_style = "\x1b[38;5;238m",
    .green_style = "\x1b[38;5;238m",
    .red_style = "\x1b[38;5;238m",
    .diff_added_style = "\x1b[38;5;238m",
    .diff_removed_style = "\x1b[38;5;238m",
    .diff_added_marker_truecolor = "\x1b[38;2;48;164;108m",
    .diff_removed_marker_truecolor = "\x1b[38;2;229;72;77m",
    .diff_added_marker_fallback = "\x1b[38;5;71m",
    .diff_removed_marker_fallback = "\x1b[38;5;167m",
    .approval_button_inactive_style = "\x1b[48;5;251m\x1b[38;5;237m",
    .selected_completion_style = "\x1b[1;38;5;235m",
    .permission_auto_style = "\x1b[38;5;238m",
    .accent_style = "\x1b[38;5;238m",
    .user_card_marker_style = "\x1b[38;5;235m",
    .user_card_accent_style = "\x1b[38;5;238m",
    .inline_code_open = "\x1b[38;5;235m",
    .link_style = "\x1b[38;5;25m",
    .task_completed_open = "\x1b[38;5;238m",
    .tool_stdout_style = "\x1b[38;5;245m",
    .tool_stderr_style = "\x1b[38;5;252m",
    .syntax = .{
        .keyword_style = "\x1b[38;5;238m",
        .string_style = "\x1b[38;5;241m",
        .number_style = "\x1b[38;5;241m",
        .comment_style = "\x1b[38;5;243m",
        .function_style = "\x1b[38;5;238m",
        .variable_style = "\x1b[38;5;238m",
        .operator_style = "\x1b[38;5;238m",
        .constant_style = "\x1b[38;5;241m",
    },
};

pub fn builtin(light: bool) Theme {
    return if (light) fx_light else fx_dark;
}

/// The `off` theme: the terminal's own colors, so its color scheme shows
/// through. `light` records the terminal's mode; the colors are the same.
pub fn off(light: bool) Theme {
    var theme = off_palette;
    theme.light = light;
    return theme;
}

/// The SGR parameters each `off` slot draws with: the terminal's default
/// text color (39), its 16 palette colors, bold (1), and reverse (7).
fn offParams(comptime slot: []const u8) []const u8 {
    const table = .{
        .{ "39", .{ "hint_style", "system_notice_text_style", "user_card_marker_style", "operator_style", "punctuation_style", "variable_style" } },
        .{ "1;39", .{ "tag_style", "subtitle_style", "system_notice_label_style", "selected_completion_style", "heading_open" } },
        .{ "90", .{ "divider_style", "statusline_style", "dim_style", "quote_open", "list_marker_open", "rule_open", "tool_stdout_style", "comment_style" } },
        .{ "33", .{ "warning_style", "number_style", "constant_style", "agent_3_style" } },
        .{ "32", .{ "green_style", "diff_added_style", "diff_added_marker_truecolor", "diff_added_marker_fallback", "string_style", "task_completed_open", "agent_2_style" } },
        .{ "31", .{ "red_style", "diff_removed_style", "diff_removed_marker_truecolor", "diff_removed_marker_fallback", "tool_stderr_style", "agent_1_style" } },
        .{ "1;32", .{"diff_added_word_style"} },
        .{ "1;31", .{"diff_removed_word_style"} },
        .{ "36", .{ "permission_auto_style", "accent_style", "user_card_accent_style", "inline_code_open", "type_style", "agent_6_style" } },
        .{ "34", .{ "link_style", "function_style", "code_function_style", "agent_4_style" } },
        .{ "35", .{ "keyword_style", "agent_5_style" } },
        .{ "7", .{"approval_button_inactive_style"} },
    };
    inline for (table) |row| {
        inline for (row[1]) |name| {
            if (comptime std.mem.eql(u8, name, slot)) return row[0];
        }
    }
    @compileError("no off color for theme slot " ++ slot);
}

/// Each slot's escape from `offParams`, with leading zeros on its last
/// parameter for each earlier slot that has the same one. Terminals read
/// `\x1b[090m` as `\x1b[90m`, and the retint can tell every slot apart.
const off_palette: Theme = blk: {
    @setEvalBranchQuota(200_000);
    var theme: Theme = fx_dark;
    theme.name = "off";
    theme.foreground = null;
    theme.palette_only = true;
    var seen: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const slot_names = offSlotNames();
    for (slot_names) |slot| {
        const params = offParams(slot);
        var repeats: usize = 0;
        for (seen[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier, params)) repeats += 1;
        }
        seen[index] = params;
        const last_start = if (std.mem.findScalarLast(u8, params, ';')) |at| at + 1 else 0;
        const escape = "\x1b[" ++ params[0..last_start] ++ zeroRun(repeats) ++ params[last_start..] ++ "m";
        setSlotByName(&theme, slot, escape);
        index += 1;
    }
    break :blk theme;
};

fn zeroRun(comptime count: usize) []const u8 {
    var text: []const u8 = "";
    for (0..count) |_| text = text ++ "0";
    return text;
}

/// Every escape slot's field name, in `style_slot_count` order.
fn offSlotNames() [style_slot_count][]const u8 {
    var names: [style_slot_count][]const u8 = undefined;
    var index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            names[index] = field_name;
            index += 1;
        }
    }
    const syntax_info = @typeInfo(SyntaxPalette).@"struct";
    for (syntax_info.field_names, syntax_info.field_types) |field_name, field_type| {
        if (field_type == []const u8) {
            names[index] = field_name;
            index += 1;
        }
    }
    return names;
}

fn setSlotByName(theme: *Theme, comptime slot: []const u8, escape: []const u8) void {
    if (@hasField(Theme, slot)) {
        @field(theme, slot) = escape;
    } else {
        @field(theme.syntax, slot) = escape;
    }
}

// --- Escape slots ---

/// Number of escape slots in a Theme: every string field but `name`, then the
/// syntax palette's.
pub const style_slot_count: usize = blk: {
    var count: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) count += 1;
    }
    for (@typeInfo(SyntaxPalette).@"struct".field_types) |field_type| {
        if (field_type == []const u8) count += 1;
    }
    break :blk count;
};

/// The escape slot at `index`, in `style_slot_count` order.
pub fn styleSlot(theme: Theme, index: usize) []const u8 {
    var copy = theme;
    return styleSlotPtr(&copy, index).*;
}

/// Keep field dispatch out of callers' loops so each slot does not expand
/// another copy of their bodies.
noinline fn styleSlotPtr(theme: *Theme, index: usize) *[]const u8 {
    comptime var field_index: usize = 0;
    const theme_info = @typeInfo(Theme).@"struct";
    inline for (theme_info.field_names, theme_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            if (index == field_index) return &@field(theme.*, field_name);
            field_index += 1;
        }
    }
    const syntax_palette_info = @typeInfo(SyntaxPalette).@"struct";
    inline for (syntax_palette_info.field_names, syntax_palette_info.field_types) |field_name, field_type| {
        if (comptime field_type == []const u8) {
            if (index == field_index) return &@field(theme.syntax, field_name);
            field_index += 1;
        }
    }
    unreachable;
}

/// The longest foreground open the transcript can restore after a wrap or a
/// paced block boundary (`SgrState` in `src/ui/assistant/pacer.zig`).
pub const max_restorable_open_bytes: usize = 24;

/// Most leading zeros one padded escape adds: nine distinct forms for a
/// three-value color, two for a palette color.
const max_added_zeros: usize = 2;

/// Gives every escape slot a loaded theme sets its own bytes. Theme files
/// often use one color for several slots, and the transcript keeps text as
/// drawn bytes, so a light/dark flip could not tell which slot drew a color
/// that two slots share, and both would get the first one's new color. A
/// repeated escape gets leading zeros on its last color's values (`;23;68m`
/// becomes `;23;068m`), which terminals read as the same numbers, so it draws
/// the same color. Slots the file leaves to the builtin variant keep its
/// bytes, and an escape whose last parameter is not a color value stays as
/// it is. A repeat past the padding limits keeps the shared escape, so its
/// slot takes the first sharing slot's new color, as before.
fn giveSlotsDistinctEscapes(alloc: std.mem.Allocator, theme: *Theme) ParseError!void {
    const base = builtin(theme.light);
    var originals: [style_slot_count][]const u8 = undefined;
    var inherited: [style_slot_count]bool = undefined;
    for (&originals, &inherited, 0..) |*original, *from_base, index| {
        original.* = styleSlotPtr(theme, index).*;
        from_base.* = std.mem.eql(u8, original.*, styleSlot(base, index));
    }
    for (originals, inherited, 0..) |original, from_base, index| {
        if (original.len == 0 or from_base) continue;
        // Inherited slots all keep the one original form, wherever they are,
        // so sharing it with any of them takes one form; each earlier set slot
        // that shares it takes another.
        var shares_inherited = false;
        var earlier_set: usize = 0;
        for (originals, inherited, 0..) |other, other_from_base, other_index| {
            if (other_index == index or !std.mem.eql(u8, other, original)) continue;
            if (other_from_base) {
                shares_inherited = true;
            } else if (other_index < index) {
                earlier_set += 1;
            }
        }
        const repeats = @intFromBool(shares_inherited) + earlier_set;
        if (repeats == 0) continue;
        if (try zeroPaddedEscape(alloc, original, repeats)) |padded| {
            styleSlotPtr(theme, index).* = padded;
        } else {
            var starts: [3]usize = undefined;
            if (lastColorValueStarts(original, &starts) != null) {
                debug_trace.logf("theme", "theme_slot_escape_shared slot={d} repeat={d} reason=padding_limit", .{ index, repeats });
            }
        }
    }
}

/// `escape` with leading zeros on the values of its last color, as the
/// `repeat`th distinct form. Null when the escape is not one SGR sequence
/// that ends with a color, when the form needs more than `max_added_zeros`
/// zeros, or when it would grow a restorable open past
/// `max_restorable_open_bytes`. Forms are ordered by how many zeros they add.
/// Caller owns the returned slice.
fn zeroPaddedEscape(alloc: std.mem.Allocator, escape: []const u8, repeat: usize) ParseError!?[]u8 {
    var starts: [3]usize = undefined;
    const values = lastColorValueStarts(escape, &starts) orelse return null;
    var zeros: [3]usize = .{ 0, 0, 0 };
    distinctZeroCounts(repeat, zeros[0..values]);
    var added: usize = 0;
    for (zeros[0..values]) |count| added += count;
    if (added > max_added_zeros) return null;
    if (escape.len <= max_restorable_open_bytes and escape.len + added > max_restorable_open_bytes) return null;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var copied: usize = 0;
    for (starts[0..values], zeros[0..values]) |start, count| {
        try out.appendSlice(alloc, escape[copied..start]);
        try out.appendNTimes(alloc, '0', count);
        copied = start;
    }
    try out.appendSlice(alloc, escape[copied..]);
    return try out.toOwnedSlice(alloc);
}

/// Writes into `zeros`, one count per color value (one or three), the
/// `repeat`th (from 1) way to spread leading zeros over them, counting ways
/// with fewer zeros first.
fn distinctZeroCounts(repeat: usize, zeros: []usize) void {
    std.debug.assert(zeros.len == 1 or zeros.len == 3);
    if (zeros.len == 1) {
        zeros[0] = repeat;
        return;
    }
    var seen: usize = 0;
    var total: usize = 1;
    while (true) : (total += 1) {
        // Walk the splits of `total` over the three values in a fixed order.
        var first: usize = 0;
        while (first <= total) : (first += 1) {
            var second: usize = 0;
            while (second <= total - first) : (second += 1) {
                seen += 1;
                if (seen == repeat) {
                    zeros[0] = first;
                    zeros[1] = second;
                    zeros[2] = total - first - second;
                    return;
                }
            }
        }
    }
}

/// Finds where each value of the last color in a single SGR escape starts,
/// as byte offsets into `escape`. Returns how many values the color has (1
/// for `5;n`, 3 for `2;r;g;b`), or null when the escape is not one SGR
/// sequence of digits that ends with a color's values.
fn lastColorValueStarts(escape: []const u8, starts: *[3]usize) ?usize {
    if (escape.len < 4 or !std.mem.startsWith(u8, escape, "\x1b[") or escape[escape.len - 1] != 'm') return null;
    const body_start: usize = 2;
    const body = escape[body_start .. escape.len - 1];
    var owed: usize = 0;
    var expect_mode = false;
    var color_values: usize = 0;
    var ends_with_color = false;
    var part_start: usize = 0;
    var index: usize = 0;
    while (index <= body.len) : (index += 1) {
        if (index < body.len and body[index] != ';') {
            if (!std.ascii.isDigit(body[index])) return null;
            continue;
        }
        const part = body[part_start..index];
        if (part.len == 0) return null;
        if (expect_mode) {
            expect_mode = false;
            owed = if (std.mem.eql(u8, part, "2")) 3 else if (std.mem.eql(u8, part, "5")) 1 else return null;
            color_values = 0;
            ends_with_color = false;
        } else if (owed > 0) {
            starts[color_values] = body_start + part_start;
            color_values += 1;
            owed -= 1;
            ends_with_color = owed == 0;
        } else {
            expect_mode = std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48");
            ends_with_color = false;
        }
        part_start = index + 1;
    }
    if (!ends_with_color) return null;
    return color_values;
}

pub const agent_style_count = 6;

/// The color that tells the agent called `name` apart, or "" when the theme
/// leaves agents uncolored. A name keeps its color across turns and
/// sessions, since it hashes to the slot. Slots the theme leaves empty are
/// skipped, so a theme that sets a few colors spreads names over those.
pub fn agentStyle(theme: Theme, name: []const u8) []const u8 {
    const styles = [agent_style_count][]const u8{
        theme.agent_1_style, theme.agent_2_style, theme.agent_3_style,
        theme.agent_4_style, theme.agent_5_style, theme.agent_6_style,
    };
    var set: [agent_style_count][]const u8 = undefined;
    var count: usize = 0;
    for (styles) |style| {
        if (style.len == 0) continue;
        set[count] = style;
        count += 1;
    }
    if (count == 0 or name.len == 0) return "";
    return set[std.hash.Fnv1a_32.hash(name) % count];
}

/// The theme currently applied to the process. Core producers that cannot
/// import ui state read their colors through `current()`; `activate` is called
/// by the ui layer whenever a theme is applied.
var active_theme: Theme = fx_dark;

pub fn current() Theme {
    return active_theme;
}

pub fn activate(theme: Theme) void {
    active_theme = theme;
}

/// A theme the configuration fixes, which terminal light/dark flips leave
/// alone: fx's own light or dark colors, or `off`.
pub const Pin = enum { none, light, dark, off };

/// Where the active theme came from: the configured custom theme file key (so
/// live terminal flips can re-resolve it), and the pin the configuration
/// chose. Recorded once at startup by the app lifecycle, and by `/theme`.
/// The name is copied into bounded internal storage: callers never donate
/// memory, and the bound matches a theme name's (`themes.validThemeName`).
var source_name_buf: [64]u8 = undefined;
var source_name_len: usize = 0;
var source_name_set: bool = false;
var source_pin: Pin = .none;
/// Whether the theme on screen came from the named source, or is fx's own
/// shown in its place because the source did not load for the terminal's
/// mode. Whoever applies the theme records it with `noteSourceShown`.
var source_shown: bool = false;

/// `name` may be `sourceName()` itself, as when a running fx loads the
/// active theme again, so the copy allows the overlap.
pub fn setSource(name: ?[]const u8, pin: Pin) void {
    source_name_set = false;
    source_name_len = 0;
    source_shown = false;
    if (name) |value| {
        if (value.len <= source_name_buf.len) {
            @memmove(source_name_buf[0..value.len], value);
            source_name_len = value.len;
            source_name_set = true;
        } else {
            debug_trace.logf("theme", "theme_source_name_too_long len={d}", .{value.len});
        }
    }
    source_pin = pin;
}

pub fn sourceName() ?[]const u8 {
    if (!source_name_set) return null;
    return source_name_buf[0..source_name_len];
}

pub fn sourcePin() Pin {
    return source_pin;
}

/// Records whether the theme just applied is the named source's own.
pub fn noteSourceShown(shown: bool) void {
    source_shown = shown;
}

/// Whether a named source's theme is on screen. False with no named source,
/// and until the theme applied for the source is recorded.
pub fn sourceShown() bool {
    return source_name_set and source_shown;
}

/// The whole recorded source, kept by value so a switch that fails can put
/// it back with the theme it leaves on screen.
pub const Source = struct {
    name_buf: @TypeOf(source_name_buf) = undefined,
    name_len: usize = 0,
    name_set: bool = false,
    pin: Pin = .none,
    shown: bool = false,
};

pub fn currentSource() Source {
    var saved: Source = .{ .name_len = source_name_len, .name_set = source_name_set, .pin = source_pin, .shown = source_shown };
    @memcpy(saved.name_buf[0..source_name_len], source_name_buf[0..source_name_len]);
    return saved;
}

pub fn restoreSource(saved: Source) void {
    setSource(if (saved.name_set) saved.name_buf[0..saved.name_len] else null, saved.pin);
    source_shown = saved.shown;
}

pub fn variantPinned() bool {
    return source_pin != .none;
}

// --- Hex colors and terminal capability resolution ---

pub const HexColor = struct { rgb: Rgb, alpha: u8 };

/// Parses `#rgb`, `#rrggbb`, and `#rrggbbaa` (the forms VS Code themes use).
pub fn parseHexColor(bytes: []const u8) ?HexColor {
    if (bytes.len < 2 or bytes[0] != '#') return null;
    const hex = bytes[1..];
    const n = std.fmt.charToDigit;
    switch (hex.len) {
        3 => {
            const r = n(hex[0], 16) catch return null;
            const g = n(hex[1], 16) catch return null;
            const b = n(hex[2], 16) catch return null;
            return .{ .rgb = .{ .r = r * 17, .g = g * 17, .b = b * 17 }, .alpha = 0xff };
        },
        6, 8 => {
            var channels: [4]u8 = .{ 0, 0, 0, 0xff };
            const count = hex.len / 2;
            for (0..count) |i| {
                const hi = n(hex[i * 2], 16) catch return null;
                const lo = n(hex[i * 2 + 1], 16) catch return null;
                channels[i] = hi * 16 + lo;
            }
            return .{ .rgb = .{ .r = channels[0], .g = channels[1], .b = channels[2] }, .alpha = channels[3] };
        },
        else => return null,
    }
}

/// Composites a possibly translucent color over a background, the same way an
/// editor renders theme colors with an alpha channel.
pub fn blendOver(fg: Rgb, alpha: u8, bg: Rgb) Rgb {
    if (alpha == 0xff) return fg;
    const a: u32 = alpha;
    const inv: u32 = 0xff - a;
    return .{
        .r = @intCast((@as(u32, fg.r) * a + @as(u32, bg.r) * inv + 127) / 255),
        .g = @intCast((@as(u32, fg.g) * a + @as(u32, bg.g) * inv + 127) / 255),
        .b = @intCast((@as(u32, fg.b) * a + @as(u32, bg.b) * inv + 127) / 255),
    };
}

const cube_levels = [6]u8{ 0, 95, 135, 175, 215, 255 };

fn cubeLevelIndex(v: u8) u8 {
    var best: u8 = 0;
    var best_dist: u32 = std.math.maxInt(u32);
    for (cube_levels, 0..) |level, i| {
        const d = if (level > v) level - v else v - level;
        if (d < best_dist) {
            best_dist = d;
            best = @intCast(i);
        }
    }
    return best;
}

fn colorDistance(r1: u8, g1: u8, b1: u8, r2: u8, g2: u8, b2: u8) u32 {
    const dr = @as(i32, r1) - r2;
    const dg = @as(i32, g1) - g2;
    const db = @as(i32, b1) - b2;
    return @intCast(dr * dr + dg * dg + db * db);
}

/// Maps an RGB color to the nearest xterm-256 palette index, choosing between
/// the 6x6x6 color cube (16-231) and the grayscale ramp (232-255).
pub fn rgbToAnsi256(r: u8, g: u8, b: u8) u8 {
    const ri = cubeLevelIndex(r);
    const gi = cubeLevelIndex(g);
    const bi = cubeLevelIndex(b);
    const cube_dist = colorDistance(r, g, b, cube_levels[ri], cube_levels[gi], cube_levels[bi]);

    const avg: u32 = (@as(u32, r) + g + b) / 3;
    const gray_idx: u32 = if (avg < 8) 0 else @min((avg - 8) / 10, 23);
    const gray_level: u8 = @intCast(8 + gray_idx * 10);
    const gray_dist = colorDistance(r, g, b, gray_level, gray_level, gray_level);

    if (gray_dist < cube_dist) return @intCast(232 + gray_idx);
    return 16 + 36 * ri + 6 * gi + bi;
}

const SlotSpec = struct {
    fg: ?Rgb = null,
    bg: ?Rgb = null,
    bold: bool = false,
    italic: bool = false,
};

fn writeColorParam(writer: *std.Io.Writer, prefix: []const u8, rgb: Rgb, truecolor: bool) !void {
    if (truecolor) {
        try writer.print("{s};2;{d};{d};{d}", .{ prefix, rgb.r, rgb.g, rgb.b });
    } else {
        try writer.print("{s};5;{d}", .{ prefix, rgbToAnsi256(rgb.r, rgb.g, rgb.b) });
    }
}

/// True when an SGR open sets the given parameter ("1" bold, "3" italic, "48"
/// background), parsed from the parameter list rather than substring matched.
/// An empty parameter, as in `ESC[m`, is "". The arguments of a foreground,
/// background, or underline color are not parameters of their own. Handles
/// slots built from multiple concatenated SGR escapes.
pub fn sgrHasParam(open: []const u8, param: []const u8) bool {
    var rest = open;
    while (std.mem.find(u8, rest, "\x1b[")) |start| {
        const after = rest[start + 2 ..];
        const end = std.mem.findScalar(u8, after, 'm') orelse return false;
        var it = std.mem.splitScalar(u8, after[0..end], ';');
        var skip: usize = 0;
        while (it.next()) |part| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            if (std.mem.eql(u8, part, "38") or std.mem.eql(u8, part, "48") or std.mem.eql(u8, part, "58")) {
                if (std.mem.eql(u8, part, param)) return true;
                // Color introducer: 5;n consumes one parameter, 2;r;g;b three.
                // Skipping keeps RGB triples from reading as bold/italic.
                const mode = it.next() orelse break;
                if (std.mem.eql(u8, mode, "2")) {
                    skip = 3;
                } else if (std.mem.eql(u8, mode, "5")) {
                    skip = 1;
                }
                continue;
            }
            if (std.mem.eql(u8, part, param)) return true;
        }
        rest = after[end + 1 ..];
    }
    return false;
}

/// The closing sequence that fully neutralizes an SGR open: always resets the
/// foreground, and resets background, bold, and italic only when the open set
/// them. Builtin fg-only slots keep their historical one-escape close.
pub fn closingFor(open: []const u8) []const u8 {
    const has_bg = sgrHasParam(open, "48");
    const has_bold = sgrHasParam(open, "1");
    const has_italic = sgrHasParam(open, "3");
    if (has_bg) {
        if (has_bold and has_italic) return "\x1b[39m\x1b[49m\x1b[22m\x1b[23m";
        if (has_bold) return "\x1b[39m\x1b[49m\x1b[22m";
        if (has_italic) return "\x1b[39m\x1b[49m\x1b[23m";
        return "\x1b[39m\x1b[49m";
    }
    if (has_bold and has_italic) return "\x1b[39m\x1b[22m\x1b[23m";
    if (has_bold) return "\x1b[39m\x1b[22m";
    if (has_italic) return "\x1b[39m\x1b[23m";
    return "\x1b[39m";
}

/// Renders a slot style as one SGR escape. Caller owns the returned slice.
fn slotEscapeChecked(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ParseError![]u8 {
    return slotEscape(alloc, spec, truecolor) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Writer.Allocating reports allocation failure as WriteFailed in 0.17.
        error.WriteFailed => error.OutOfMemory,
    };
}

fn slotEscape(alloc: std.mem.Allocator, spec: SlotSpec, truecolor: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("\x1b[");
    // Parameters join with one `;`: an empty one would reset every attribute.
    var separator: []const u8 = "";
    if (spec.bold) {
        try writer.writeAll("1");
        separator = ";";
    }
    if (spec.italic) {
        try writer.print("{s}3", .{separator});
        separator = ";";
    }
    if (spec.fg) |fg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "38", fg, truecolor);
        separator = ";";
    }
    if (spec.bg) |bg| {
        try writer.writeAll(separator);
        try writeColorParam(writer, "48", bg, truecolor);
    }
    try writer.writeByte('m');
    return out.toOwnedSlice();
}

// --- theme.json parsing ---

pub const max_theme_bytes: usize = 1024 * 1024;

pub const ParseError = error{ InvalidTheme, OutOfMemory };
pub const ParseOptions = struct { truecolor: bool = true };

/// Parses a theme.json document, auto-detecting the native fx slot schema and
/// the VS Code theme schema. Slots the file does not mention inherit from the
/// matching builtin variant, so partial themes compose with the fx look.
///
/// The returned Theme borrows from `alloc`; themes are process-lifetime state,
/// so the caller keeps the allocation alive rather than freeing per theme.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8, options: ParseOptions) ParseError!Theme {
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return error.InvalidTheme;
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |object| object,
        else => return error.InvalidTheme,
    };
    var theme = if (looksLikeVsCode(root)) try parseVsCode(alloc, root, options) else try parseNative(alloc, root, options);
    try giveSlotsDistinctEscapes(alloc, &theme);
    return theme;
}

fn looksLikeVsCode(root: std.json.ObjectMap) bool {
    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) return true;
    }
    if (root.get("colors")) |colors| {
        if (colors == .object) {
            var it = colors.object.iterator();
            while (it.next()) |entry| {
                if (std.mem.findScalar(u8, entry.key_ptr.*, '.') != null) return true;
            }
        }
    }
    return false;
}

fn jsonString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

/// Maps JSON slot keys to Theme fields: field names minus a trailing
/// `_style` or `_open` ("divider", "inline_code"). Unknown keys are ignored
/// so newer theme files keep loading on older binaries.
fn assignSlotEscape(theme: *Theme, json_key: []const u8, escape: []const u8) void {
    const info = @typeInfo(Theme).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type == []const u8 and !std.mem.eql(u8, field_name, "name")) {
            const stripped = comptime blk: {
                if (std.mem.endsWith(u8, field_name, "_style")) break :blk field_name[0 .. field_name.len - "_style".len];
                if (std.mem.endsWith(u8, field_name, "_open")) break :blk field_name[0 .. field_name.len - "_open".len];
                break :blk field_name;
            };
            if (std.mem.eql(u8, json_key, stripped)) {
                @field(theme, field_name) = escape;
                return;
            }
        }
    }
}

fn parseSlotSpec(value: std.json.Value) ParseError!SlotSpec {
    return switch (value) {
        .string => |s| blk: {
            const parsed = parseHexColor(s) orelse return error.InvalidTheme;
            if (parsed.alpha != 0xff) return error.InvalidTheme;
            break :blk SlotSpec{ .fg = parsed.rgb };
        },
        .object => |object| blk: {
            var spec: SlotSpec = .{};
            if (object.get("fg")) |fg| {
                const parsed = parseHexColor(jsonString(fg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.fg = parsed.rgb;
            }
            if (object.get("bg")) |bg| {
                const parsed = parseHexColor(jsonString(bg) orelse return error.InvalidTheme) orelse return error.InvalidTheme;
                if (parsed.alpha != 0xff) return error.InvalidTheme;
                spec.bg = parsed.rgb;
            }
            if (object.get("bold")) |bold| {
                if (bold != .bool) return error.InvalidTheme;
                spec.bold = bold.bool;
            }
            if (object.get("italic")) |italic| {
                if (italic != .bool) return error.InvalidTheme;
                spec.italic = italic.bool;
            }
            if (spec.fg == null and spec.bg == null) return error.InvalidTheme;
            break :blk spec;
        },
        else => error.InvalidTheme,
    };
}

fn applySlot(theme: *Theme, alloc: std.mem.Allocator, json_key: []const u8, spec: SlotSpec, options: ParseOptions) ParseError!void {
    if (std.mem.eql(u8, json_key, "foreground")) {
        // The terminal's default color, not an escape fx writes before text,
        // so it takes one color and nothing else.
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        theme.foreground = fg;
        return;
    }
    if (std.mem.eql(u8, json_key, "diff_added_marker") or std.mem.eql(u8, json_key, "diff_removed_marker")) {
        // Markers resolve both capability forms from one color so the
        // terminal picks at render time, matching the builtin contract.
        const fg = spec.fg orelse return error.InvalidTheme;
        if (spec.bg != null or spec.bold or spec.italic) return error.InvalidTheme;
        const truecolor = try slotEscapeChecked(alloc, .{ .fg = fg }, true);
        const fallback = try slotEscapeChecked(alloc, .{ .fg = fg }, false);
        if (json_key[5] == 'a') {
            theme.diff_added_marker_truecolor = truecolor;
            theme.diff_added_marker_fallback = fallback;
        } else {
            theme.diff_removed_marker_truecolor = truecolor;
            theme.diff_removed_marker_fallback = fallback;
        }
        return;
    }
    assignSlotEscape(theme, json_key, try slotEscapeChecked(alloc, spec, options.truecolor));
}

fn parseNative(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light")) {
            light = true;
        } else if (!std.ascii.eqlIgnoreCase(type_string, "dark")) {
            return error.InvalidTheme;
        }
    }
    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        const name = jsonString(name_value) orelse return error.InvalidTheme;
        if (name.len == 0) return error.InvalidTheme;
        theme.name = try alloc.dupe(u8, name);
    }
    if (root.get("colors")) |colors_value| {
        if (colors_value != .object) return error.InvalidTheme;
        var it = colors_value.object.iterator();
        while (it.next()) |entry| {
            const spec = try parseSlotSpec(entry.value_ptr.*);
            try applySlot(&theme, alloc, entry.key_ptr.*, spec, options);
        }
        // Themes written before `accent` colored the activity marker
        // through `permission_auto`; keep that for them.
        if (colors_value.object.get("accent") == null and colors_value.object.get("permission_auto") != null) {
            theme.accent_style = theme.permission_auto_style;
        }
    }
    if (root.get("syntax")) |syntax_value| {
        switch (syntax_value) {
            .object => |syntax_object| try applySyntax(&theme, alloc, syntax_object, options),
            .bool => |enabled| theme.syntax.enabled = enabled,
            else => return error.InvalidTheme,
        }
    }
    return theme;
}

fn applySyntax(theme: *Theme, alloc: std.mem.Allocator, syntax: std.json.ObjectMap, options: ParseOptions) ParseError!void {
    defer followSyntaxSlots(theme, syntax.get("constant") != null);
    var it = syntax.iterator();
    while (it.next()) |entry| {
        const spec = try parseSlotSpec(entry.value_ptr.*);
        const resolved = try slotEscapeChecked(alloc, spec, options.truecolor);
        if (std.mem.eql(u8, entry.key_ptr.*, "keyword")) {
            theme.syntax.keyword_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "string")) {
            theme.syntax.string_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "number")) {
            theme.syntax.number_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "comment")) {
            theme.syntax.comment_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "function")) {
            theme.syntax.function_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "variable")) {
            theme.syntax.variable_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "operator")) {
            theme.syntax.operator_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "constant")) {
            theme.syntax.constant_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "type")) {
            theme.syntax.type_style = resolved;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "punctuation")) {
            theme.syntax.punctuation_style = resolved;
        }
    }
}

/// Slots that older themes colored through another one keep following it:
/// literals took the number color, and a theme's function color now covers
/// calls in code too. The builtins leave calls plain.
fn followSyntaxSlots(theme: *Theme, constant_set: bool) void {
    const base = builtin(theme.light).syntax;
    if (!constant_set and !std.mem.eql(u8, theme.syntax.number_style, base.number_style)) {
        theme.syntax.constant_style = theme.syntax.number_style;
    }
    if (!std.mem.eql(u8, theme.syntax.function_style, base.function_style)) {
        theme.syntax.code_function_style = theme.syntax.function_style;
    }
}

// --- VS Code theme schema ---

const VsCodeSlot = struct {
    key: []const u8,
    sources: []const []const u8,
    bg_sources: []const []const u8 = &.{},
    bold: bool = false,
};

/// Maps editor workbench colors onto fx chrome slots. Unmapped slots inherit
/// the builtin variant, which keeps fx's neutral layout under editor themes.
const vscode_slot_map = [_]VsCodeSlot{
    .{ .key = "divider", .sources = &.{ "editorLineNumber.foreground", "panel.border" } },
    .{ .key = "hint", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "statusline", .sources = &.{ "statusBar.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tag", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "subtitle", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_label", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "system_notice_text", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "dim", .sources = &.{ "editorLineNumber.foreground", "editor.foreground", "foreground" } },
    // No foreground fallbacks: a link that matches body text stops reading as a link.
    .{ .key = "link", .sources = &.{"textLink.foreground"} },
    .{ .key = "warning", .sources = &.{ "editorWarning.foreground", "terminal.ansiYellow" } },
    .{ .key = "green", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "red", .sources = &.{"terminal.ansiRed"} },
    .{ .key = "diff_added", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "diff_added_marker", .sources = &.{ "editorGutter.addedBackground", "terminal.ansiGreen" } },
    .{ .key = "diff_removed_marker", .sources = &.{ "editorGutter.deletedBackground", "terminal.ansiRed" } },
    .{ .key = "approval_button_inactive", .sources = &.{ "editor.foreground", "foreground" }, .bg_sources = &.{"editor.lineHighlightBackground"} },
    .{ .key = "selected_completion", .sources = &.{ "editor.foreground", "foreground" }, .bold = true },
    .{ .key = "permission_auto", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_marker", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "user_card_accent", .sources = &.{ "editor.foreground", "foreground" } },
    .{ .key = "inline_code", .sources = &.{ "terminal.ansiCyan", "editor.foreground", "foreground" } },
    .{ .key = "task_completed", .sources = &.{ "terminal.ansiGreen", "editor.foreground", "foreground" } },
    .{ .key = "tool_stdout", .sources = &.{ "terminal.foreground", "editor.foreground", "foreground" } },
    .{ .key = "tool_stderr", .sources = &.{ "editorWarning.foreground", "terminal.foreground", "editor.foreground" } },
    .{ .key = "accent", .sources = &.{ "focusBorder", "button.background" } },
    .{ .key = "diff_added_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.insertedTextBackground", "diffEditor.insertedLineBackground" } },
    .{ .key = "diff_removed_word", .sources = &.{}, .bg_sources = &.{ "diffEditor.removedTextBackground", "diffEditor.removedLineBackground" } },
    .{ .key = "agent_1", .sources = &.{"terminal.ansiBlue"} },
    .{ .key = "agent_2", .sources = &.{"terminal.ansiMagenta"} },
    .{ .key = "agent_3", .sources = &.{"terminal.ansiCyan"} },
    .{ .key = "agent_4", .sources = &.{"terminal.ansiYellow"} },
    .{ .key = "agent_5", .sources = &.{"terminal.ansiGreen"} },
    .{ .key = "agent_6", .sources = &.{"terminal.ansiRed"} },
};

/// Markdown slots read from the editor's markup scopes.
const vscode_markdown_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "heading", .scope = "markup.heading" },
    .{ .slot = "quote", .scope = "markup.quote" },
    .{ .slot = "list_marker", .scope = "punctuation.definition.list" },
};

const vscode_syntax_scopes = [_]struct { slot: []const u8, scope: []const u8 }{
    .{ .slot = "keyword", .scope = "keyword" },
    .{ .slot = "string", .scope = "string" },
    .{ .slot = "number", .scope = "constant.numeric" },
    .{ .slot = "comment", .scope = "comment" },
    .{ .slot = "function", .scope = "entity.name.function" },
    .{ .slot = "variable", .scope = "variable" },
    .{ .slot = "operator", .scope = "keyword.operator" },
    .{ .slot = "constant", .scope = "constant.language" },
    .{ .slot = "type", .scope = "entity.name.type" },
    .{ .slot = "punctuation", .scope = "punctuation" },
};

fn vscodeColor(colors: ?std.json.ObjectMap, sources: []const []const u8, bg: Rgb) ?Rgb {
    const map = colors orelse return null;
    for (sources) |key| {
        if (map.get(key)) |value| {
            if (jsonString(value)) |s| {
                if (parseHexColor(s)) |parsed| return blendOver(parsed.rgb, parsed.alpha, bg);
            }
        }
    }
    return null;
}

const ScopeMatch = struct { rgb: Rgb, bold: bool, italic: bool };

/// Finds the best TextMate scope match for one of fx's syntax slots. Exact
/// scope beats a dotted prefix match; on a tie the later entry wins, matching
/// VS Code's override order. Compound (space-separated) selectors are skipped.
fn tokenColorMatch(token_colors: []const std.json.Value, want: []const u8, bg: Rgb) ?ScopeMatch {
    var best_score: u8 = 0;
    var best: ?ScopeMatch = null;
    for (token_colors) |entry| {
        if (entry != .object) continue;
        const settings = switch (entry.object.get("settings") orelse continue) {
            .object => |object| object,
            else => continue,
        };
        const foreground = blk: {
            const value = settings.get("foreground") orelse break :blk null;
            const s = jsonString(value) orelse break :blk null;
            const parsed = parseHexColor(s) orelse break :blk null;
            break :blk blendOver(parsed.rgb, parsed.alpha, bg);
        } orelse continue;

        var score: u8 = 0;
        switch (entry.object.get("scope") orelse continue) {
            .string => |s| score = scopeAlternativesScore(s, want),
            .array => |items| {
                for (items.items) |item| {
                    const s = jsonString(item) orelse continue;
                    score = @max(score, scopeAlternativesScore(s, want));
                }
            },
            else => continue,
        }
        if (score == 0 or score < best_score) continue;

        var bold = false;
        var italic = false;
        if (settings.get("fontStyle")) |font_style| {
            if (jsonString(font_style)) |s| {
                bold = std.mem.find(u8, s, "bold") != null;
                italic = std.mem.find(u8, s, "italic") != null;
            }
        }
        best_score = score;
        best = .{ .rgb = foreground, .bold = bold, .italic = italic };
    }
    return best;
}

fn scopeAlternativesScore(scopes: []const u8, want: []const u8) u8 {
    var best: u8 = 0;
    var it = std.mem.splitScalar(u8, scopes, ',');
    while (it.next()) |part| {
        const alt = std.mem.trim(u8, part, " \t");
        if (std.mem.findScalar(u8, alt, ' ') != null) continue;
        if (std.mem.eql(u8, alt, want)) {
            best = @max(best, 2);
        } else if (std.mem.startsWith(u8, alt, want) and alt.len > want.len and alt[want.len] == '.') {
            best = @max(best, 1);
        }
    }
    return best;
}

fn parseVsCode(alloc: std.mem.Allocator, root: std.json.ObjectMap, options: ParseOptions) ParseError!Theme {
    const colors: ?std.json.ObjectMap = switch (root.get("colors") orelse .null) {
        .object => |object| object,
        else => null,
    };

    const declared_bg = vscodeColor(colors, &.{"editor.background"}, .{ .r = 0, .g = 0, .b = 0 });
    var light = false;
    if (root.get("type")) |type_value| {
        const type_string = jsonString(type_value) orelse return error.InvalidTheme;
        if (std.ascii.eqlIgnoreCase(type_string, "light") or std.ascii.eqlIgnoreCase(type_string, "hc-light")) {
            light = true;
        } else if (std.ascii.eqlIgnoreCase(type_string, "dark") or std.ascii.eqlIgnoreCase(type_string, "hc")) {
            light = false;
        } else {
            return error.InvalidTheme;
        }
    } else if (declared_bg) |bg| {
        const luminance = (@as(u32, bg.r) * 299 + @as(u32, bg.g) * 587 + @as(u32, bg.b) * 114) / 1000;
        light = luminance >= 128;
    }

    // Alpha-bearing workbench colors composite over the editor background,
    // matching how the editor itself renders them.
    const blend_bg = declared_bg orelse if (light) Rgb{ .r = 0xff, .g = 0xff, .b = 0xff } else Rgb{ .r = 0, .g = 0, .b = 0 };

    var theme = builtin(light);
    if (root.get("name")) |name_value| {
        if (jsonString(name_value)) |name| {
            if (name.len > 0) theme.name = try alloc.dupe(u8, name);
        }
    }

    for (vscode_slot_map) |mapping| {
        const fg = vscodeColor(colors, mapping.sources, blend_bg);
        const bg = vscodeColor(colors, mapping.bg_sources, blend_bg);
        if (fg == null and bg == null) continue;
        const spec: SlotSpec = .{ .fg = fg, .bg = bg, .bold = mapping.bold };
        try applySlot(&theme, alloc, mapping.key, spec, options);
    }

    if (root.get("tokenColors")) |token_colors| {
        if (token_colors == .array) {
            inline for (vscode_syntax_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    const resolved = try slotEscapeChecked(alloc, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options.truecolor);
                    @field(theme.syntax, target.slot ++ "_style") = resolved;
                }
            }
            inline for (vscode_markdown_scopes) |target| {
                if (tokenColorMatch(token_colors.array.items, target.scope, blend_bg)) |match| {
                    try applySlot(&theme, alloc, target.slot, .{ .fg = match.rgb, .bold = match.bold, .italic = match.italic }, options);
                }
            }
            followSyntaxSlots(&theme, !std.mem.eql(u8, theme.syntax.constant_style, builtin(light).syntax.constant_style));
        }
    }
    // As in native themes, the activity marker keeps the permission_auto
    // color it had before `accent` existed when the editor names no accent.
    const base = builtin(light);
    if (std.mem.eql(u8, theme.accent_style, base.accent_style) and
        !std.mem.eql(u8, theme.permission_auto_style, base.permission_auto_style))
    {
        theme.accent_style = theme.permission_auto_style;
    }
    return theme;
}

// --- Named themes that ship with fx ---

/// A named theme compiled into fx, with a dark and a light variant, so it
/// follows the terminal's mode the way fx's own theme does. It loads like a
/// theme file otherwise, and a file with the same name under ~/.fx/themes
/// takes its place. WebAssembly hosts, which have no theme files, get these
/// too.
pub const NamedTheme = struct {
    name: []const u8,
    description: []const u8,
    index: u8,

    pub fn bytes(self: NamedTheme, light: bool) []const u8 {
        const slot: usize = @as(usize, self.index) * 2 + @intFromBool(light);
        return cold_blob.themes.slice(slot);
    }
};

fn shipped(comptime name: []const u8, comptime description: []const u8) NamedTheme {
    return .{
        .name = name,
        .description = description,
        .index = cold_blob.themeIndex(name),
    };
}

pub const named_themes = [_]NamedTheme{
    shipped("geist", "grays and teal, only colors from the Geist palette"),
    shipped("breadbin", "light blue and lavender, like an 8-bit home computer"),
    shipped("dotmatrix", "olive greens, like a handheld game screen"),
    shipped("beige", "cream, brown, and olive, like a beige PC"),
};

pub fn namedTheme(name: []const u8) ?NamedTheme {
    for (named_themes) |theme| {
        if (std.mem.eql(u8, theme.name, name)) return theme;
    }
    return null;
}

/// The themes a session switched to, each kept once until the session ends.
/// Drawn rows, hidden agents' screens, and paced text can still hold the
/// escapes of a theme that is no longer active, so none is freed early;
/// switching back to a theme already kept allocates nothing.
pub const AppliedThemes = struct {
    arena: ?std.heap.ArenaAllocator = null,
    kept: std.ArrayList(Theme) = .empty,

    pub fn deinit(self: *AppliedThemes) void {
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    /// The kept copy of `theme`, made the first time it is seen, in memory
    /// from `gpa`, which every call passes. `theme` may point into memory the
    /// caller frees next.
    pub fn keep(self: *AppliedThemes, gpa: std.mem.Allocator, theme: Theme) !Theme {
        for (self.kept.items) |kept| {
            if (deepEql(Theme, kept, theme)) return kept;
        }
        if (self.arena == null) self.arena = std.heap.ArenaAllocator.init(gpa);
        const alloc = self.arena.?.allocator();
        const copy = try deepCopy(Theme, alloc, theme);
        try self.kept.append(alloc, copy);
        return copy;
    }

    /// Whether `theme` draws with the text of a kept copy, as a theme that
    /// `keep` returned does, so freeing the store would leave it pointing at
    /// freed memory.
    pub fn holds(self: *const AppliedThemes, theme: Theme) bool {
        for (self.kept.items) |kept| {
            if (sharesText(Theme, kept, theme)) return true;
        }
        return false;
    }
};

/// Whether any text field of `a` and `b` points at the same bytes.
fn sharesText(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return a.len > 0 and b.len > 0 and a.ptr == b.ptr;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (sharesText(@FieldType(T, name), @field(a, name), @field(b, name))) return true;
            }
            return false;
        },
        else => {
            comptime assertPlainData(T);
            return false;
        },
    }
}

/// A copy of `value` whose text lives in `alloc`. Every field is copied,
/// so a field added to `Theme` is copied too.
fn deepCopy(comptime T: type, alloc: std.mem.Allocator, value: T) !T {
    if (T == []const u8) return alloc.dupe(u8, value);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var copy: T = value;
            inline for (info.field_names) |name| {
                @field(copy, name) = try deepCopy(@FieldType(T, name), alloc, @field(value, name));
            }
            return copy;
        },
        .optional, .bool, .int, .@"enum" => {
            comptime assertPlainData(T);
            return value;
        },
        else => @compileError("deepCopy cannot copy " ++ @typeName(T)),
    }
}

fn deepEql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!deepEql(@FieldType(T, name), @field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        else => {
            comptime assertPlainData(T);
            return std.meta.eql(a, b);
        },
    }
}

/// Fails the build for a type that could hold a pointer, which a byte copy
/// or a byte compare would get wrong.
fn assertPlainData(comptime T: type) void {
    switch (@typeInfo(T)) {
        .bool, .int, .@"enum" => {},
        .optional => |info| assertPlainData(info.child),
        .@"struct" => |info| inline for (info.field_names) |name| assertPlainData(@FieldType(T, name)),
        else => @compileError(@typeName(T) ++ " is not plain data"),
    }
}
