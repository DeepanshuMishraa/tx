//! A view of T3's provider instances. Keep the instance ID even when two
//! instances expose identical model IDs.
const std = @import("std");
const Value = std.json.Value;

pub const Catalog = struct {
    config: Value,
    project_id: []const u8,
    cwd: []const u8,

    pub fn providers(self: Catalog) []const Value {
        return array(field(self.config, "providers"));
    }

    pub fn provider(self: Catalog, details: Value) ?Provider {
        const id = text(field(details, "instanceId")) orelse return null;
        const settings = field(self.config, "settings");
        const saved = field(field(settings, "providerInstances"), id);
        const project = field(field(settings, "projectSettingsOverrides"), self.project_id);
        const enabled_override = field(field(field(project, "providerInstances"), id), "enabled");
        const preferences = field(field(settings, "providerModelPreferences"), id);
        const enabled = switch (enabled_override) {
            .bool => enabled_override.bool,
            else => !isFalse(field(saved, "enabled")) and !isFalse(field(field(saved, "config"), "enabled")) and !isFalse(field(details, "enabled")),
        };
        var models = array(field(details, "models"));
        for (array(field(details, "workspaceSnapshots"))) |snapshot| {
            if (std.mem.eql(u8, text(field(snapshot, "cwd")) orelse continue, self.cwd)) {
                const workspace_models = field(snapshot, "models");
                if (workspace_models == .array) models = workspace_models.array.items;
                break;
            }
        }
        return .{
            .id = id,
            .label = text(field(saved, "displayName")) orelse text(field(details, "displayName")) orelse id,
            .models = models,
            .hidden_models = array(field(preferences, "hiddenModels")),
            .available = enabled and !isFalse(field(details, "installed")) and
                !matches(field(field(details, "auth"), "status"), "unauthenticated") and
                !matches(field(details, "availability"), "unavailable") and
                (matches(field(details, "status"), "ready") or isTrue(field(details, "modelsRetained"))),
        };
    }
};

pub const Provider = struct {
    id: []const u8,
    label: []const u8,
    available: bool,
    models: []const Value,
    hidden_models: []const Value,

    pub fn model(self: Provider, details: Value) ?Model {
        const id = text(field(details, "slug")) orelse return null;
        for (self.hidden_models) |hidden| if (matches(hidden, id)) return null;
        return .{
            .id = id,
            .label = text(field(details, "name")) orelse id,
            .options = array(field(field(details, "capabilities"), "optionDescriptors")),
        };
    }
};

pub const Model = struct {
    id: []const u8,
    label: []const u8,
    options: []const Value,

    /// The model's thinking-level choice, whatever its provider calls it.
    pub fn reasoning(self: Model) ?Value {
        for (self.options) |option| {
            if (!matches(field(option, "type"), "select")) continue;
            if (matches(field(option, "role"), "reasoning")) return option;
            const id = text(field(option, "id")) orelse continue;
            for (reasoning_ids) |known| if (std.mem.eql(u8, id, known)) return option;
        }
        // A provider with its own id still labels the choice for people.
        for (self.options) |option| {
            if (!matches(field(option, "type"), "select")) continue;
            const label = text(field(option, "label")) orelse continue;
            for (reasoning_labels) |known| if (std.ascii.eqlIgnoreCase(label, known)) return option;
        }
        return null;
    }

    /// The model's fast-mode switch, when it has one: a `fastMode` boolean,
    /// as Claude models offer, or a select with a "Fast" choice, as Codex's
    /// service tier is.
    pub fn fast(self: Model) ?Fast {
        for (self.options) |option| {
            const id = text(field(option, "id")) orelse continue;
            if (matches(field(option, "type"), "boolean")) {
                const label = text(field(option, "label")) orelse "";
                if (!std.mem.eql(u8, id, "fastMode") and !std.ascii.eqlIgnoreCase(label, "fast mode")) continue;
                return .{ .option_id = id, .kind = .boolean, .default = .{ .bool = isTrue(field(option, "currentValue")) } };
            }
            if (!matches(field(option, "type"), "select")) continue;
            var fast_id: ?[]const u8 = null;
            var standard_id: ?[]const u8 = null;
            var default_id: ?[]const u8 = null;
            for (array(field(option, "options"))) |choice| {
                const choice_id = text(field(choice, "id")) orelse continue;
                const label = text(field(choice, "label")) orelse choice_id;
                if (isTrue(field(choice, "isDefault"))) default_id = choice_id;
                if (std.ascii.eqlIgnoreCase(label, "fast")) {
                    fast_id = choice_id;
                } else if (std.ascii.eqlIgnoreCase(label, "standard") or std.mem.eql(u8, choice_id, "default")) {
                    standard_id = choice_id;
                }
            }
            const fast_choice = fast_id orelse continue;
            const standard = standard_id orelse continue;
            const current = text(field(option, "currentValue")) orelse default_id orelse standard;
            return .{
                .option_id = id,
                .kind = .{ .select = .{ .fast = fast_choice, .standard = standard } },
                .default = .{ .string = current },
            };
        }
        return null;
    }
};

pub const Fast = struct {
    option_id: []const u8,
    kind: union(enum) {
        boolean,
        select: struct { fast: []const u8, standard: []const u8 },
    },
    /// The value the model runs with when a selection names none.
    default: Value,

    /// Whether `value`, the selection's value for `option_id` or null when
    /// it names none, runs the model fast. A faster tier counts as fast.
    pub fn isOn(self: Fast, value: ?Value) bool {
        const current = value orelse self.default;
        return switch (self.kind) {
            .boolean => current == .bool and current.bool,
            .select => |choices| current == .string and !std.mem.eql(u8, current.string, choices.standard),
        };
    }

    /// The value that flips fast mode from what `value` gives.
    pub fn toggled(self: Fast, value: ?Value) Value {
        const on = self.isOn(value);
        return switch (self.kind) {
            .boolean => .{ .bool = !on },
            .select => |choices| .{ .string = if (on) choices.standard else choices.fast },
        };
    }
};

/// The ids T3's own client treats as the thinking level (`reasoningEffort`
/// for Codex and Grok, `effort` for Claude, `reasoning` for Cursor), plus
/// `thinking` for Pi.
const reasoning_ids = [_][]const u8{ "reasoningEffort", "effort", "reasoning", "variant", "reasoning_effort", "thinking_level", "thinking" };
const reasoning_labels = [_][]const u8{ "Reasoning", "Effort", "Thinking", "Reasoning Effort", "Thinking Level" };

pub fn reasoningDefault(descriptor: Value) []const u8 {
    const current = text(field(descriptor, "currentValue"));
    var default: []const u8 = "default";
    for (array(field(descriptor, "options"))) |choice| {
        const id = text(field(choice, "id")) orelse continue;
        if (current) |value| {
            if (std.mem.eql(u8, value, id)) return id;
        }
        if (isTrue(field(choice, "isDefault"))) default = id;
    }
    return default;
}

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn text(value: Value) ?[]const u8 {
    return if (value == .string and value.string.len != 0) value.string else null;
}

fn isFalse(value: Value) bool {
    return value == .bool and !value.bool;
}

fn isTrue(value: Value) bool {
    return value == .bool and value.bool;
}

fn matches(value: Value, expected: []const u8) bool {
    return std.mem.eql(u8, text(value) orelse return false, expected);
}
