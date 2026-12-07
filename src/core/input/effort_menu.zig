//! State of the `/effort` menu: the reasoning effort levels the current
//! model offers, the one in use, and the one highlighted. The composer text
//! filters the levels, as it filters the `/model` menu's models.

const std = @import("std");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// `default`, then every level a model can declare.
pub const max_options = types.ReasoningEffort.max_options + 1;

/// Writes the levels of `levels` whose label matches `query` to `out`, in
/// their order, and returns how many. The `/effort` menu and the `/effort `
/// column both filter with it, so a query lists the same levels in each.
pub fn filterLevels(
    levels: []const types.ReasoningEffort,
    query: []const u8,
    out: *[max_options]types.ReasoningEffort,
) usize {
    const count = @min(levels.len, max_options);
    // A named level keeps its label inline, so each label slices into
    // `levels`, which outlives the filter.
    var labels: [max_options][]const u8 = undefined;
    for (levels[0..count], labels[0..count]) |*level, *label| label.* = level.displayLabel();
    const kept: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = labels[0..count], .query = query }, count);
    var kept_count: usize = 0;
    for (levels[0..count], 0..) |level, i| {
        if (!kept.keeps(i)) continue;
        out[kept_count] = level;
        kept_count += 1;
    }
    return kept_count;
}

/// Call `close` with the allocator passed to `open`.
pub const State = struct {
    active: bool = false,
    /// The model whose levels the menu lists.
    model: std.ArrayList(u8) = .empty,
    /// `default`, then the model's levels in the order it declares them.
    options: [max_options]types.ReasoningEffort = undefined,
    option_count: usize = 0,
    /// The level in use when the menu opened.
    in_use: types.ReasoningEffort = .auto,
    /// The options that match the query, in their order.
    shown: [max_options]types.ReasoningEffort = @splat(.auto),
    shown_count: usize = 0,
    /// Index of `in_use` in `shown`, or null when the query leaves it out.
    current: ?usize = null,
    /// Index of the highlighted level in `shown`.
    selected: usize = 0,
    /// The first level shown when they do not all fit.
    window_start: usize = 0,

    /// Opens the menu on `model`'s levels with the level the model runs at for
    /// `current` highlighted (`model_capabilities.effectiveEffort`), or
    /// `default` when none fits. Leaves the state as it was when the copy of
    /// `model` fails.
    pub fn open(
        self: *State,
        alloc: Allocator,
        model: []const u8,
        capabilities: model_capabilities.Capabilities,
        current: types.ReasoningEffort,
    ) Allocator.Error!void {
        try self.model.ensureTotalCapacity(alloc, model.len);
        self.model.clearRetainingCapacity();
        self.model.appendSliceAssumeCapacity(model);
        const declared = capabilities.reasoning_efforts.slice();
        const count = @min(declared.len, max_options - 1);
        self.options[0] = .auto;
        @memcpy(self.options[1 .. count + 1], declared[0..count]);
        self.option_count = count + 1;
        self.in_use = self.options[@min(model_capabilities.reasoningEffortIndex(capabilities, current), count)];
        self.active = true;
        self.setQuery("");
    }

    /// Lists the levels that match `query`. A query highlights the first
    /// match, and an empty one the level in use, as when the menu opened.
    pub fn setQuery(self: *State, query: []const u8) void {
        if (!self.active) return;
        const trimmed = std.mem.trim(u8, query, " \t");
        self.shown_count = filterLevels(self.options[0..self.option_count], trimmed, &self.shown);
        self.current = for (self.shown[0..self.shown_count], 0..) |level, i| {
            if (level.eql(self.in_use)) break i;
        } else null;
        self.selected = if (trimmed.len == 0) self.current orelse 0 else 0;
        self.window_start = 0;
    }

    /// Moves the highlight, wrapping past the first and the last level as
    /// the `/model` menu does.
    pub fn move(self: *State, delta: i32) void {
        if (!self.active or self.shown_count == 0) return;
        const count: i64 = @intCast(self.shown_count);
        self.selected = @intCast(@mod(@as(i64, @intCast(self.selected)) + delta, count));
    }

    /// The highlighted level, or null when the menu is closed or no level
    /// matches the query.
    pub fn selectedEffort(self: *const State) ?types.ReasoningEffort {
        if (!self.active or self.shown_count == 0) return null;
        return self.shown[self.selected];
    }

    /// The levels that match the query.
    pub fn levels(self: *const State) []const types.ReasoningEffort {
        return self.shown[0..self.shown_count];
    }

    pub fn close(self: *State, alloc: Allocator) void {
        self.model.deinit(alloc);
        self.* = .{};
    }
};
