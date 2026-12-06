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

    pub fn reasoning(self: Model) ?Value {
        for (self.options) |option| {
            if (!matches(field(option, "type"), "select")) continue;
            if (matches(field(option, "role"), "reasoning") or matches(field(option, "id"), "reasoningEffort")) return option;
        }
        return null;
    }
};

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

test "T3 catalog keeps instance names and workspace-specific thinking options" {
    const json =
        \\{
        \\  "settings": {
        \\    "providerInstances": {"remote": {"displayName":"Work account"}},
        \\    "projectSettingsOverrides": {"other": {"providerInstances":{"remote":{"enabled":false}}}},
        \\    "providerModelPreferences": {"remote":{"hiddenModels":["hidden"]}}
        \\  },
        \\  "providers": [{
        \\    "instanceId":"remote","status":"ready","models":[{"slug":"default"}],
        \\    "workspaceSnapshots":[{"cwd":"/project","models":[
        \\      {"slug":"selected","capabilities":{"optionDescriptors":[
        \\        {"type":"select","id":"thought_level","role":"reasoning","options":[{"id":"high","label":"High"}]}
        \\      ]}},
        \\      {"slug":"hidden"}
        \\    ]}]
        \\  }]
        \\}
    ;
    var result = try std.json.parseFromSlice(Value, std.testing.allocator, json, .{});
    defer result.deinit();
    var catalog: Catalog = .{ .config = result.value, .project_id = "project", .cwd = "/project" };
    const provider = catalog.provider(catalog.providers()[0]).?;
    try std.testing.expectEqualStrings("remote", provider.id);
    try std.testing.expectEqualStrings("Work account", provider.label);
    try std.testing.expect(provider.available);
    const model = provider.model(provider.models[0]).?;
    try std.testing.expectEqualStrings("selected", model.id);
    try std.testing.expectEqualStrings("thought_level", field(model.reasoning().?, "id").string);
    try std.testing.expect(provider.model(provider.models[1]) == null);
    catalog.project_id = "other";
    try std.testing.expect(!catalog.provider(catalog.providers()[0]).?.available);
}

test "T3 reasoning prefers a supported current value before the declared default" {
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator,
        \\{"currentValue":"medium","options":[{"id":"low","isDefault":true},{"id":"medium"}]}
    , .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("medium", reasoningDefault(parsed.value));
    var descriptor = parsed.value;
    _ = descriptor.object.swapRemove("currentValue");
    try std.testing.expectEqualStrings("low", reasoningDefault(descriptor));
}
