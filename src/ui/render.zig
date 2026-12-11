const std = @import("std");
const build_options = @import("build_options");
const display_width = @import("../core/shared/display_width.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const types = @import("../core/shared/types.zig");
const usage_limits = @import("../core/t3/usage_limits.zig");
const assistant_presentation = @import("../core/agent/assistant_presentation.zig");
const theme_detection = @import("terminal/theme_detection.zig");
const theme_protocol = @import("terminal/theme_protocol.zig");
const shared_theme = @import("../core/shared/theme.zig");
const output_contracts = @import("../core/output/output_contracts.zig");
const update_target = @import("../core/upgrade/update_target.zig");

pub const TerminalRgb = user_message_card.Rgb;
pub const reset_style = "\x1b[0m";
pub const bold_style = "\x1b[1m";
pub const ask_activity_label = "⏺ Asking";

const user_message_card = @import("assistant/user_message_card.zig");

pub const welcome_message_reserved_rows: u16 = 2;

pub var is_light: bool = false;
pub var divider_style: []const u8 = shared_theme.tx_dark.divider_style;
pub var hint_style: []const u8 = shared_theme.tx_dark.hint_style;
pub var statusline_style: []const u8 = shared_theme.tx_dark.statusline_style;
pub var tag_style: []const u8 = shared_theme.tx_dark.tag_style;
pub var subtitle_style: []const u8 = shared_theme.tx_dark.subtitle_style;
pub var system_notice_label_style: []const u8 = shared_theme.tx_dark.system_notice_label_style;
pub var system_notice_text_style: []const u8 = shared_theme.tx_dark.system_notice_text_style;
pub var dim_style: []const u8 = shared_theme.tx_dark.dim_style;
pub var warning_style: []const u8 = shared_theme.tx_dark.warning_style;
pub var green_style: []const u8 = shared_theme.tx_dark.green_style;
pub var red_style: []const u8 = shared_theme.tx_dark.red_style;
/// A failed tool call's ✗ and the words that say it failed: the red of a
/// named theme that sets its own, and the diff red under tx's themes.
pub var failure_style: []const u8 = shared_theme.tx_dark.dim_style;
pub var diff_added_style: []const u8 = shared_theme.tx_dark.diff_added_style;
pub var diff_removed_style: []const u8 = shared_theme.tx_dark.diff_removed_style;
pub var diff_added_marker_style: []const u8 = "";
/// The theme's green and red whether or not a theme is pinned, for diffs that
/// are always colored, such as T3 edits shown with `i`.
pub var diff_added_color_style: []const u8 = shared_theme.tx_dark.diff_added_marker_truecolor;
pub var diff_removed_color_style: []const u8 = shared_theme.tx_dark.diff_removed_marker_truecolor;
pub var diff_removed_marker_style: []const u8 = "";
pub var approval_button_inactive_style: []const u8 = shared_theme.tx_dark.approval_button_inactive_style;
pub var selected_completion_style: []const u8 = shared_theme.tx_dark.selected_completion_style;
// Statusbar permissions "auto": a step brighter than the statusline gray.
pub var permission_auto_style: []const u8 = shared_theme.tx_dark.permission_auto_style;
pub var accent_style: []const u8 = shared_theme.tx_dark.accent_style;
pub var diff_added_word_style: []const u8 = shared_theme.tx_dark.diff_added_word_style;
pub var diff_removed_word_style: []const u8 = shared_theme.tx_dark.diff_removed_word_style;
var active_terminal_background: ?TerminalRgb = null;

var truecolor_enabled: bool = true;

pub fn setTruecolorSupport(enabled: bool) void {
    truecolor_enabled = enabled;
}

/// A light|dark pin locks the variant. Startup records the pin that TX_THEME
/// or the settings "theme" key chose, and `/theme` replaces it, so the record
/// decides, not TX_THEME. Custom themes keep the live monitor so terminal
/// mode flips re-resolve the theme pair without a restart.
pub fn themeInputLocked() bool {
    return shared_theme.variantPinned();
}

pub fn truecolorIsEnabled() bool {
    return truecolor_enabled;
}

/// The failure style under `theme`: its own red when it is a named theme
/// that sets one, and the diff red otherwise, since tx's themes have no red.
fn failureStyle(theme: shared_theme.Theme, named: bool) []const u8 {
    const base = shared_theme.builtin(theme.light);
    if (named and !std.mem.eql(u8, theme.red_style, base.red_style)) return theme.red_style;
    if (theme.palette_only) return "\x1b[31m";
    return if (truecolor_enabled) theme.diff_removed_marker_truecolor else theme.diff_removed_marker_fallback;
}

/// A skill's purple: the composer's skill chip, a prompt's skill token, and
/// the "Invoked skill" line above a prompt that runs one.
pub fn skillStyle() []const u8 {
    if (shared_theme.current().palette_only) return "\x1b[1;35m";
    return "\x1b[1;38;5;141m";
}

/// The marker color of a tool row: one hue per kind of call, and the failure
/// red for a call that failed.
pub fn toolKindStyle(kind: ?types.ToolActivityKind, failed: bool) []const u8 {
    if (failed) return failure_style;
    const k = kind orelse return "";
    if (shared_theme.current().palette_only) return switch (k) {
        .read, .list, .open => "\x1b[34m",
        .edit, .write => "\x1b[32m",
        .command => "\x1b[35m",
        .subagent => "\x1b[36m",
        .ask => "\x1b[33m",
        .mcp => "\x1b[33m",
    };
    return switch (k) {
        .read => "\x1b[38;5;75m",
        .list => "\x1b[38;5;110m",
        .open => "\x1b[38;5;117m",
        .edit => "\x1b[38;5;114m",
        .write => "\x1b[38;5;78m",
        .command => "\x1b[38;5;176m",
        .subagent => "\x1b[38;5;80m",
        .ask => "\x1b[38;5;221m",
        .mcp => "\x1b[38;5;215m",
    };
}

pub fn initTheme(light: bool, terminal_bg: ?TerminalRgb) void {
    applyTheme(shared_theme.builtin(light), terminal_bg);
}

pub fn applyTheme(theme: shared_theme.Theme, terminal_bg: ?TerminalRgb) void {
    shared_theme.activate(theme);
    is_light = theme.light;
    active_terminal_background = terminal_bg;
    assistant_presentation.applyTheme(theme);
    divider_style = theme.divider_style;
    hint_style = theme.hint_style;
    statusline_style = theme.statusline_style;
    tag_style = theme.tag_style;
    subtitle_style = theme.subtitle_style;
    system_notice_label_style = theme.system_notice_label_style;
    system_notice_text_style = theme.system_notice_text_style;
    dim_style = theme.dim_style;
    warning_style = theme.warning_style;
    green_style = theme.green_style;
    red_style = theme.red_style;
    failure_style = failureStyle(theme, shared_theme.sourceName() != null);
    diff_added_style = theme.diff_added_style;
    diff_removed_style = theme.diff_removed_style;
    approval_button_inactive_style = theme.approval_button_inactive_style;
    selected_completion_style = theme.selected_completion_style;
    permission_auto_style = theme.permission_auto_style;
    accent_style = theme.accent_style;
    diff_added_word_style = theme.diff_added_word_style;
    diff_removed_word_style = theme.diff_removed_word_style;

    // Terminal-following defaults keep diff markers monochrome. An explicit
    // light/dark pin or named theme enables its green/red marker colors.
    diff_added_color_style = if (truecolor_enabled) theme.diff_added_marker_truecolor else theme.diff_added_marker_fallback;
    diff_removed_color_style = if (truecolor_enabled) theme.diff_removed_marker_truecolor else theme.diff_removed_marker_fallback;
    const theme_selected = shared_theme.variantPinned() or shared_theme.sourceName() != null;
    if (!theme_selected) {
        diff_added_marker_style = "";
        diff_removed_marker_style = "";
    } else if (truecolor_enabled) {
        diff_added_marker_style = theme.diff_added_marker_truecolor;
        diff_removed_marker_style = theme.diff_removed_marker_truecolor;
    } else {
        diff_added_marker_style = theme.diff_added_marker_fallback;
        diff_removed_marker_style = theme.diff_removed_marker_fallback;
    }

    user_message_card.applyTheme(theme, terminal_bg, truecolor_enabled);
}

/// The background color the active theme was applied with.
pub fn activeTerminalBackground() ?TerminalRgb {
    return active_terminal_background;
}

/// The `message_background` setting: whether sent and queued messages draw
/// on a fill. Off draws them with the rail only.
pub fn setMessageBackground(enabled: bool) void {
    user_message_card.setFillEnabled(enabled);
}

pub fn messageBackgroundEnabled() bool {
    return user_message_card.fillEnabled();
}

/// The terminal's own light or dark mode, last detected at startup or told
/// by a terminal theme notification. Null when tx never detected it, as
/// when it started with the theme pinned to light or dark. The applied
/// theme's mode can differ from it, so `/theme` reads this, not `is_light`.
var terminal_light: ?bool = null;

pub fn noteTerminalMode(light: bool) void {
    terminal_light = light;
}

/// The terminal's mode for resolving a theme: the last one tx detected, or
/// the applied theme's when tx never detected one, as when it started
/// pinned.
pub fn themeModeLight() bool {
    return terminal_light orelse is_light;
}

pub fn themeNeedsUpdate(light: bool, terminal_bg: ?TerminalRgb) bool {
    if (light != is_light) return true;
    const background = terminal_bg orelse return false;
    const current = active_terminal_background orelse return true;
    return current.r != background.r or current.g != background.g or current.b != background.b;
}

// Explicit theme overrides skip OSC 11, leaving `rgb` null for fallback shading.
pub const explicitThemeOverride = theme_detection.explicitThemeOverride;
pub const detectTheme = theme_detection.detectTheme;
pub const parseOsc11Response = theme_protocol.parseOsc11Response;
pub const truecolorSupportedForValues = theme_protocol.truecolorSupportedForValues;

const build_channel = update_target.Channel.parse(build_options.update_channel) orelse .stable;
const welcome_build_label_bytes: usize = 96;
/// Dev builds ship on every merged PR, so the version alone cannot identify the
/// binary: the header carries the commit and a brighter `[dev]` tag.
fn writeBuildLabel(
    out: []u8,
    channel: update_target.Channel,
    version_text: []const u8,
    revision: []const u8,
) ![]const u8 {
    if (channel != .dev) return std.mem.print(out, "v{s}", .{version_text});
    if (update_target.displayRevision(revision)) |display| {
        return std.mem.print(out, "v{s}-{s} {s}[dev]{s}", .{
            version_text,
            display,
            hint_style,
            dim_style,
        });
    }
    return std.mem.print(out, "v{s} {s}[dev]{s}", .{ version_text, hint_style, dim_style });
}

pub const AskHeader = struct {
    model: []const u8 = "",
    effort: []const u8 = "",
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
};

/// Caller owns the returned slice.
pub fn askHeaderMessage(alloc: std.mem.Allocator, header: AskHeader) ![]u8 {
    var label_buf: [output_contracts.plain_build_label_bytes]u8 = undefined;
    const build_label = try output_contracts.writePlainBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // The mark keeps the terminal's own foreground in every theme, as in
    // `welcomeMessage`.
    try out.writer.print(
        "{s}Tx{s} {s}{s}{s}{s}",
        .{ bold_style, reset_style, hint_style, build_label, reset_style, dim_style },
    );
    if (header.model.len > 0) {
        try out.writer.print(" · {f}", .{text_utils.terminalSafe(header.model)});
        if (header.effort.len > 0) {
            try out.writer.print(" · {f}", .{text_utils.terminalSafe(header.effort)});
        }
        if (header.ultrafast_mode) {
            try out.writer.writeAll(" · ultrafast");
        } else if (header.fast_mode) {
            try out.writer.writeAll(" · fast");
        }
    }
    try out.writer.writeAll(" · tx ask --help" ++ reset_style ++ "\n\n");
    return out.toOwnedSlice();
}

pub fn welcomeMessage(alloc: std.mem.Allocator) ![]u8 {
    var label_buf: [welcome_build_label_bytes]u8 = undefined;
    const build_label = try writeBuildLabel(
        &label_buf,
        build_channel,
        build_options.app_version,
        build_options.git_commit,
    );
    // The mark keeps the terminal's own foreground in every theme.
    return alloc.print(
        "{s}Tx{s}{s} {s} · Run /help for commands" ++ reset_style ++ "\n\n",
        .{ bold_style, reset_style, dim_style, build_label },
    );
}

pub const StatuslineItems = struct {
    ultrafast_indicator_active: bool = false,
    workspace_label: []const u8 = "",
    git_branch: ?[]const u8 = null,
    context_used: u64 = 0,
    context_total: ?u32 = null,
    session_title: ?[]const u8 = null,
    /// The main agent's running monitors, shown as "1 monitor" or "2 monitors".
    monitor_count: usize = 0,
    /// The selected provider's limits, shown after the thinking level while
    /// `/widget` is on. Labels belong to the T3 catalog.
    usage_meter: usage_limits.Windows = .{},
    /// The T3 permission mode, shown before the meters while `/widget` is on.
    mode_badge: ?ModeBadge = null,
};

pub const ModeBadge = struct {
    label: []const u8,
    /// How much runs without asking: green, amber, or red for never asking.
    risk: enum { asks, partly, never_asks },

    fn style(self: ModeBadge) []const u8 {
        return switch (self.risk) {
            .asks => usageStyle(100),
            .partly => usageStyle(20),
            .never_asks => usageStyle(0),
        };
    }
};

const meter_cells = 6;
const panel_cells = 24;

/// Green while plenty is left, amber under 30%, red under 10%.
fn usageStyle(remaining: u8) []const u8 {
    if (remaining < 10) return if (truecolor_enabled) "\x1b[38;2;229;72;77m" else "\x1b[38;5;167m";
    if (remaining < 30) return if (truecolor_enabled) "\x1b[38;2;245;165;36m" else "\x1b[38;5;214m";
    return if (truecolor_enabled) "\x1b[38;2;48;164;108m" else "\x1b[38;5;35m";
}

/// A bar of `cells` cells filled for the share left, then `resume_style`.
fn writeUsageBar(writer: *std.Io.Writer, remaining: u8, cells: usize, resume_style: []const u8) !void {
    const filled = (@as(usize, remaining) * cells + 50) / 100;
    try writer.writeAll(usageStyle(remaining));
    for (0..filled) |_| try writer.writeAll("━");
    try writer.writeAll(dim_style);
    for (filled..cells) |_| try writer.writeAll("━");
    try writer.writeAll(resume_style);
}

/// One footer meter, such as "5h ━━━━━━ 96%": the share left.
fn usageMeterSegment(window: usage_limits.Window, out: []u8) []const u8 {
    var writer: std.Io.Writer = .fixed(out);
    var label_buf: [32]u8 = undefined;
    var safe_label_buf: [64]u8 = undefined;
    const label = text_utils.writeTerminalSafePrefix(&safe_label_buf, window.shortLabel(&label_buf));
    const remaining = window.remainingPercent();
    writer.print("{s} ", .{label}) catch return "";
    writeUsageBar(&writer, remaining, meter_cells, statusline_style) catch return "";
    writer.print(" {s}{d}%{s}", .{ usageStyle(remaining), remaining, statusline_style }) catch return "";
    return writer.buffered();
}

/// `/usage`: the limits T3 reports for `provider` (its name and plan) as one
/// bar per window, with what is left and when it resets.
pub fn formatUsagePanel(
    alloc: std.mem.Allocator,
    provider: []const u8,
    plan: []const u8,
    report: ?usage_limits.Report,
    now_ms: i64,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    var safe_buf: [256]u8 = undefined;
    try writer.print("{s}{s}{s}", .{ bold_style, text_utils.writeTerminalSafePrefix(&safe_buf, provider), reset_style });
    if (plan.len != 0) try writer.print("{s} · {s}{s}", .{ dim_style, text_utils.writeTerminalSafePrefix(&safe_buf, plan), reset_style });
    try writer.writeAll("\n");
    const shown = report orelse {
        try writer.print("{s}T3 reports no usage limits for this provider.{s}\n\n", .{ dim_style, reset_style });
        return out.toOwnedSlice();
    };
    switch (shown.limits) {
        .unavailable => |message| try writer.print("{s}{s}{s}\n", .{ dim_style, text_utils.writeTerminalSafePrefix(&safe_buf, message), reset_style }),
        .windows => |*windows| {
            var label_width: usize = 0;
            for (windows.slice()) |window| label_width = @max(label_width, display_width.visibleWidth(window.label));
            for (windows.slice()) |window| {
                const label = text_utils.writeTerminalSafePrefix(&safe_buf, if (window.label.len != 0) window.label else @tagName(window.kind));
                try writer.writeAll("  ");
                try writer.writeAll(label);
                for (display_width.visibleWidth(label)..label_width + 2) |_| try writer.writeAll(" ");
                const remaining = window.remainingPercent();
                try writeUsageBar(writer, remaining, panel_cells, reset_style);
                try writer.print("  {s}{d:>3}% left{s}", .{ usageStyle(remaining), remaining, reset_style });
                if (window.resets_at_ms) |at| {
                    var duration_buf: [32]u8 = undefined;
                    try writer.print("{s}  resets in {s}{s}", .{ dim_style, usage_limits.formatDuration(&duration_buf, now_ms, at), reset_style });
                }
                try writer.writeAll("\n");
            }
        },
    }
    if (shown.checked_at_ms) |checked| {
        var duration_buf: [32]u8 = undefined;
        if (now_ms - checked < std.time.ms_per_min) {
            try writer.print("{s}  checked just now{s}\n", .{ dim_style, reset_style });
        } else {
            try writer.print("{s}  checked {s} ago{s}\n", .{ dim_style, usage_limits.formatDuration(&duration_buf, checked, now_ms), reset_style });
        }
    }
    try writer.writeAll("\n");
    return out.toOwnedSlice();
}

/// Cell budget for the session title segment. The title is capped at 8 words
/// upstream, so this only bounds pathological single-word titles.
const max_session_title_cells: usize = 32;

/// A model id as the status line names it: without its provider, and
/// a Claude model as "opus 4-7". May use `out`.
pub fn compactModelLabel(model: []const u8, out: []u8) []const u8 {
    var start: usize = 0;
    for (model, 0..) |byte, i| {
        if (byte == '/') start = i + 1;
    }
    const bare = model[start..];

    const claude_prefix = "claude-";
    if (!std.mem.startsWith(u8, bare, claude_prefix)) return bare;
    const claude_name = bare[claude_prefix.len..];

    inline for (&.{
        .{ "opus-", "opus " },
        .{ "sonnet-", "sonnet " },
        .{ "haiku-", "haiku " },
    }) |mapping| {
        const prefix = mapping[0];
        const label = mapping[1];
        if (std.mem.startsWith(u8, claude_name, prefix)) {
            return std.mem.print(out, "{s}{s}", .{ label, claude_name[prefix.len..] }) catch bare;
        }
    }

    return claude_name;
}

/// `compactModelLabel` as the status line draws it: a catalog's model id is
/// outside text, so its escapes show as text (R4.6). Uses `compact_buf` and
/// `out`.
fn statusModelLabel(model: []const u8, compact_buf: []u8, out: []u8) []const u8 {
    return text_utils.writeTerminalSafePrefix(out, compactModelLabel(model, compact_buf));
}

fn permissionModeStatusLabel(mode: types.PermissionMode, out: []u8) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => std.mem.print(out, "{s}auto{s}", .{ permission_auto_style, statusline_style }) catch "auto",
        .yolo => std.mem.print(out, "{s}full access{s}", .{ permission_auto_style, statusline_style }) catch "full access",
    };
}

fn appendStatusSegment(out: []u8, end: *usize, segment: []const u8) void {
    if (segment.len == 0) return;
    const sep = " · ";
    const sep_len = if (end.* > 0) sep.len else 0;
    if (end.* + sep_len + segment.len > out.len) return;

    if (sep_len > 0) {
        @memcpy(out[end.* .. end.* + sep.len], sep);
        end.* += sep.len;
    }
    @memcpy(out[end.* .. end.* + segment.len], segment);
    end.* += segment.len;
}

const statusline_separator = " · ";

fn leadingPermissionModeFits(
    limit: usize,
    permission_label: []const u8,
    model_label: []const u8,
) bool {
    if (limit == 0) return false;
    return display_width.visibleWidthIgnoringAnsi(permission_label) +
        display_width.visibleWidth(statusline_separator) +
        display_width.visibleWidth(model_label) <= limit;
}

const ClippedSegment = struct {
    bytes: []const u8,
    marker_before: bool = false,
    marker_after: bool = false,
};

fn clippedWorkspaceSuffix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_before = max_width == 1 };
    return .{
        .bytes = text_utils.suffixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_before = true,
    };
}

fn clippedBranchPrefix(encoded: []const u8, max_width: usize) ClippedSegment {
    if (display_width.visibleWidth(encoded) <= max_width) return .{ .bytes = encoded };
    if (max_width <= 1) return .{ .bytes = "", .marker_after = max_width == 1 };
    return .{
        .bytes = text_utils.prefixTerminalSafeByWidth(encoded, max_width - 1),
        .marker_after = true,
    };
}

fn appendIdentityBytes(out: []u8, end: *usize, bytes: []const u8) bool {
    if (end.* + bytes.len > out.len) return false;
    @memcpy(out[end.* .. end.* + bytes.len], bytes);
    end.* += bytes.len;
    return true;
}

fn appendClippedIdentityPart(
    out: []u8,
    end: *usize,
    clipped: ClippedSegment,
) bool {
    if (clipped.marker_before and !appendIdentityBytes(out, end, "…")) return false;
    if (!appendIdentityBytes(out, end, clipped.bytes)) return false;
    if (clipped.marker_after and !appendIdentityBytes(out, end, "…")) return false;
    return true;
}

fn composeWorkspaceIdentity(
    statusline: StatuslineItems,
    max_width: usize,
    out: []u8,
) ?[]const u8 {
    if (statusline.workspace_label.len == 0 or max_width == 0) return null;

    var width_budget = @min(max_width, out.len);
    while (width_budget > 0) : (width_budget -= 1) {
        var end: usize = 0;
        if (statusline.git_branch) |branch| {
            if (branch.len > 0) {
                // Below seven cells, showing fragments of both values is less
                // useful than retaining the working-directory tail alone.
                if (width_budget >= 7) {
                    const branch_width = display_width.visibleWidth(branch);
                    const max_branch_width = width_budget - 4;
                    const branch_budget = @min(
                        branch_width,
                        @min(max_branch_width, @max(@as(usize, 4), width_budget / 2)),
                    );
                    const path_budget = width_budget - 3 - branch_budget;
                    const path = clippedWorkspaceSuffix(statusline.workspace_label, path_budget);
                    const branch_label = clippedBranchPrefix(branch, branch_budget);
                    if (appendClippedIdentityPart(out, &end, path) and
                        appendIdentityBytes(out, &end, " (") and
                        appendClippedIdentityPart(out, &end, branch_label) and
                        appendIdentityBytes(out, &end, ")"))
                    {
                        return out[0..end];
                    }
                    continue;
                }
            }
        }

        const path = clippedWorkspaceSuffix(statusline.workspace_label, width_budget);
        if (appendClippedIdentityPart(out, &end, path)) return out[0..end];
    }
    return null;
}

fn appendWorkspaceIdentity(
    out: []u8,
    end: *usize,
    status_limit: usize,
    statusline: StatuslineItems,
) void {
    if (statusline.workspace_label.len == 0) return;
    const used_width = display_width.visibleWidthIgnoringAnsi(out[0..end.*]);
    const separator_width = if (end.* > 0)
        display_width.visibleWidth(statusline_separator)
    else
        0;
    if (used_width + separator_width >= status_limit) return;

    const separator_bytes = if (end.* > 0) statusline_separator.len else 0;
    if (end.* + separator_bytes >= out.len) return;
    const available_width = status_limit - used_width - separator_width;
    const available_bytes = out.len - end.* - separator_bytes;
    var identity_buf: [512]u8 = undefined;
    const identity = composeWorkspaceIdentity(
        statusline,
        available_width,
        identity_buf[0..@min(identity_buf.len, available_bytes)],
    ) orelse return;
    appendStatusSegment(out, end, identity);
}

fn appendSessionStatusSegments(
    out: []u8,
    end: *usize,
    status_limit: usize,
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    fast_indicator_active: bool,
    statusline: StatuslineItems,
) void {
    var model_buf: [96]u8 = undefined;
    var safe_model_buf: [256]u8 = undefined;
    appendStatusSegment(out, end, statusModelLabel(model, &model_buf, &safe_model_buf));
    if (model_supports_effort and !effort.isDefault()) {
        appendStatusSegment(out, end, effort.displayLabel());
    }
    if (statusline.mode_badge) |badge| {
        var badge_buf: [96]u8 = undefined;
        appendStatusSegment(out, end, std.fmt.bufPrint(&badge_buf, "{s}{s}{s}", .{ badge.style(), badge.label, statusline_style }) catch "");
    }
    for (statusline.usage_meter.slice()) |window| {
        var meter_buf: [192]u8 = undefined;
        appendStatusSegment(out, end, usageMeterSegment(window, &meter_buf));
    }
    if (statusline.ultrafast_indicator_active) {
        const marker_style = if (truecolor_enabled) "\x1b[38;2;255;204;0m" else "\x1b[38;5;220m";
        var marker_buf: [64]u8 = undefined;
        const marker = std.mem.print(&marker_buf, "{s}⚡︎{s}", .{ marker_style, statusline_style }) catch "⚡︎";
        appendStatusSegment(out, end, marker);
    } else if (fast_indicator_active) {
        appendStatusSegment(out, end, "⚡︎");
    }
    if (statusline.monitor_count > 0) {
        var monitor_buf: [32]u8 = undefined;
        appendStatusSegment(out, end, monitorCountLabel(statusline.monitor_count, &monitor_buf));
    }
    if (statusline.session_title) |title| {
        appendStatusSegment(out, end, display_width.prefixByWidth(title, max_session_title_cells));
    }
    if (statusline.context_used > 0) {
        if (statusline.context_total) |total| {
            const used_k = statusline.context_used / 1000;
            const total_k: u64 = @as(u64, total) / 1000;
            const pct = if (total > 0) (statusline.context_used * 100) / @as(u64, total) else 0;
            var ctx_buf: [48]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k/{d}k {d}%", .{ used_k, total_k, pct }) catch "");
        } else {
            const used_k = statusline.context_used / 1000;
            var ctx_buf: [32]u8 = undefined;
            appendStatusSegment(out, end, std.mem.print(&ctx_buf, "{d}k", .{used_k}) catch "");
        }
    }
    appendWorkspaceIdentity(out, end, status_limit, statusline);
}

fn monitorCountLabel(count: usize, out: []u8) []const u8 {
    return std.mem.print(out, "{d} {s}", .{ count, if (count == 1) "monitor" else "monitors" }) catch "";
}

pub const subagent_status_width: u16 = 200;

pub fn buildSessionStatusLine(
    model: []const u8,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var end: usize = 0;
    const status_limit = @min(@as(usize, width), out.len);
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, false, statusline);
    if (width == 0) return "";
    return display_width.prefixByWidthIgnoringAnsi(out[0..end], width);
}

/// Builds the hint line from the segments that suit `width` columns. It is not
/// cut to `width`: the caller cuts it, so it can mark the cut.
pub fn buildHintLine(
    awaiting_permission: bool,
    has_api_key: bool,
    model: []const u8,
    permission_mode: ?types.PermissionMode,
    fast_indicator_active: bool,
    effort: types.ReasoningEffort,
    model_supports_effort: bool,
    statusline: StatuslineItems,
    width: u16,
    out: []u8,
) []const u8 {
    var model_buf: [96]u8 = undefined;
    var safe_model_buf: [256]u8 = undefined;
    const model_label = statusModelLabel(model, &model_buf, &safe_model_buf);

    var end: usize = 0;
    if (!awaiting_permission and !has_api_key) {
        appendStatusSegment(out, &end, "run /login");
    }
    const status_limit = @min(@as(usize, width), out.len);
    if (permission_mode) |mode| {
        var permission_buf: [64]u8 = undefined;
        const permission_label = permissionModeStatusLabel(mode, &permission_buf);
        if (leadingPermissionModeFits(status_limit, permission_label, model_label)) {
            appendStatusSegment(out, &end, permission_label);
        }
    }
    appendSessionStatusSegments(out, &end, status_limit, model, effort, model_supports_effort, fast_indicator_active, statusline);
    return out[0..end];
}

// OSC 0 sets both icon/tab title and window title (OSC 2 only sets the window
// title and is ignored by iTerm2 tabs and some tab strips). Terminating with
// ST (`ESC \`) matches tx's other OSC sequences and avoids emitting stray BEL
// (`0x07`) bytes.
const terminal_title_osc_prefix = "\x1b]0;";
const terminal_title_osc_suffix = "\x1b\\";
pub const terminal_title_clear_sequence = terminal_title_osc_prefix ++ terminal_title_osc_suffix;
const terminal_title_max_content_bytes: usize = 128;
const terminal_title_max_label_bytes = terminal_title_max_content_bytes;

fn sanitizedTerminalTitleLabel(raw: []const u8, buffer: *[terminal_title_max_label_bytes]u8) []const u8 {
    const marker = "...";
    var source_index: usize = 0;
    var written: usize = 0;
    while (source_index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[source_index]) catch {
            source_index += 1;
            continue;
        };
        if (raw.len - source_index < sequence_len) break;
        const sequence = raw[source_index .. source_index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            source_index += 1;
            continue;
        };
        source_index += sequence_len;
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f)) continue;
        if (written + sequence_len > buffer.len) {
            written = text_utils.utf8BackwardBoundary(buffer[0..written], buffer.len - marker.len);
            @memcpy(buffer[written .. written + marker.len], marker);
            written += marker.len;
            break;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return buffer[0..written];
}

pub const TerminalTitleBuffer = [terminal_title_osc_prefix.len + terminal_title_max_content_bytes + terminal_title_osc_suffix.len]u8;

/// The OSC 0 sequence that sets the title to `label`, sanitized and bounded.
pub fn terminalTitleSequence(buffer: *TerminalTitleBuffer, label: []const u8) []const u8 {
    var label_buffer: [terminal_title_max_label_bytes]u8 = undefined;
    const sanitized = sanitizedTerminalTitleLabel(label, &label_buffer);
    var sequence: std.Io.Writer = .fixed(buffer);
    sequence.writeAll(terminal_title_osc_prefix) catch unreachable;
    sequence.writeAll(sanitized) catch unreachable;
    sequence.writeAll(terminal_title_osc_suffix) catch unreachable;
    return sequence.buffered();
}

/// The command gets a line to itself, so selecting that line copies only the
/// command.
pub fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
    return std.mem.print(
        buffer,
        "{s}Resume this session with:\ntx --resume {s}{s}\n",
        .{ dim_style, session_id, reset_style },
    );
}
