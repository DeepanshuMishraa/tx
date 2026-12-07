//! The rows of the wait card: the subagent and the reason, the countdown the
//! wait may carry, a numbered choice for each action the card offers, and the
//! keys. The footer draws the card in the block a question panel takes
//! (`src/ui/footer/paint_plan.zig`), so this module only turns the card into
//! clipped, terminal-safe rows.

const std = @import("std");
const wait_card = @import("../../core/agent/wait_card.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const ui_render = @import("../render.zig");
const row_text = @import("row_text.zig");

const Allocator = std.mem.Allocator;

/// The rows above the first choice: the name and reason, the detail line and
/// a gap. The choices follow, then the key row.
const lead_rows: u16 = 3;
const warning_sign = "\u{26a0} ";
const chosen_mark = "\u{25b8} ";
const spare_mark = "  ";
const hint_text = "  \u{2191}\u{2193} choose   enter run   esc cancel this turn   type after you choose";

/// The rows the card needs, never more than the block the footer has for it.
pub fn rowCount(card: *const wait_card.WaitCardPrompt, max_rows: u16) u16 {
    const wanted = lead_rows + @as(u16, @intCast(card.choices().len)) + 1;
    return @min(wanted, @max(max_rows, 1));
}

/// One row of the card, styled and clipped to `width`. Every row ends in a
/// reset, so the footer can paint it alone.
pub fn composeRow(
    alloc: Allocator,
    card: *const wait_card.WaitCardPrompt,
    row_index: u16,
    width: u16,
) !std.ArrayList(u8) {
    var row: std.ArrayList(u8) = .empty;
    const choice_count: u16 = @intCast(card.choices().len);
    if (row_index == 0) {
        const line = try alloc.print("  {s}{s}: {s}", .{ warning_sign, card.nameText(), card.reasonText() });
        defer alloc.free(line);
        try row.appendSlice(alloc, ui_render.bold_style);
        try appendTerminalSafe(alloc, &row, line, width);
    } else if (row_index == 1) {
        if (card.detailText().len > 0) {
            const line = try alloc.print("  {s}", .{card.detailText()});
            defer alloc.free(line);
            try row.appendSlice(alloc, ui_render.dim_style);
            try appendTerminalSafe(alloc, &row, line, width);
        }
    } else if (row_index < lead_rows) {
        // The gap between the reason and the choices.
    } else if (row_index < lead_rows + choice_count) {
        const index = row_index - lead_rows;
        const choice = card.choiceAt(index) orelse return row;
        var label_buf: [96]u8 = undefined;
        const chosen = index == card.selected;
        const line = try alloc.print("  {s}{d} {s}", .{
            if (chosen) chosen_mark else spare_mark,
            index + 1,
            card.labelFor(choice, &label_buf),
        });
        defer alloc.free(line);
        try row.appendSlice(alloc, if (chosen) ui_render.selected_completion_style else ui_render.dim_style);
        try appendTerminalSafe(alloc, &row, line, width);
    } else {
        try row.appendSlice(alloc, ui_render.dim_style);
        try row_text.appendClipped(alloc, &row, hint_text, width);
    }
    try row.appendSlice(alloc, ui_render.reset_style);
    return row;
}

/// The subagent's name comes from its parent, and a reason may quote a
/// provider: draw both as text, never as escapes the terminal would act on.
fn appendTerminalSafe(alloc: Allocator, row: *std.ArrayList(u8), raw: []const u8, width: u16) !void {
    const safe = try alloc.print("{f}", .{text_utils.terminalSafe(raw)});
    defer alloc.free(safe);
    try row_text.appendClipped(alloc, row, safe, width);
}
