//! The flags that shape an agent run, one set for every command that runs the
//! agent: `tx ask`, `tx pr`, `tx issue`, and `tx acp`. Each command documents
//! them in `src/builtins/commands.zig` and parses them here, so a flag means
//! the same thing everywhere.

const std = @import("std");
const model_provider = @import("../config/model_provider.zig");
const provider_order = @import("../shared/provider_order.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const Flag = enum {
    permission_mode,
    ask,
    auto,
    full_access,
    yolo,
    provider,
    model,
    effort,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,
    provider_order,
    provider_strict,
    no_provider_strict,
};

/// The shared flag a command's own flag id names, or null for a flag only
/// that command has. Command flag enums use the same field names.
pub fn fromId(id: anytype) ?Flag {
    return std.meta.stringToEnum(Flag, @tagName(id));
}

pub const Overrides = struct {
    permission: ?types.PermissionMode = null,
    provider: ?model_provider.ProviderId = null,
    /// Owned.
    model: ?[]u8 = null,
    effort: ?types.ReasoningEffort = null,
    fast: ?bool = null,
    ultrafast: ?bool = null,
    /// Owned, as are its slugs.
    provider_order: ?[][]const u8 = null,
    provider_strict: ?bool = null,

    pub fn deinit(self: *Overrides, alloc: Allocator) void {
        if (self.model) |model| alloc.free(model);
        if (self.provider_order) |order| provider_order.free(alloc, order);
        self.* = .{};
    }

    /// Applies one flag; a later flag replaces an earlier one. `value` is the
    /// flag's argument, or empty for a switch. Fails with
    /// `InvalidAgentRunValue` for a value the flag can't take.
    pub fn apply(self: *Overrides, alloc: Allocator, flag: Flag, value: []const u8) !void {
        switch (flag) {
            .permission_mode => self.permission = types.PermissionMode.parse(value) orelse return error.InvalidAgentRunValue,
            .ask => self.permission = .ask,
            .auto => self.permission = .auto,
            .full_access, .yolo => self.permission = .yolo,
            .provider => self.provider = model_provider.parse(value) orelse return error.InvalidAgentRunValue,
            .model => {
                const model = std.mem.trim(u8, value, " \t\r\n");
                if (model.len == 0) return error.InvalidAgentRunValue;
                const owned = try alloc.dupe(u8, model);
                if (self.model) |old| alloc.free(old);
                self.model = owned;
            },
            .effort => self.effort = types.ReasoningEffort.parse(value) orelse return error.InvalidAgentRunValue,
            // Fast and Ultra are separate service tiers, so asking for one
            // turns the other off.
            .fast => {
                self.fast = true;
                self.ultrafast = false;
            },
            .no_fast => self.fast = false,
            .ultrafast => {
                self.ultrafast = true;
                self.fast = false;
            },
            .no_ultrafast => self.ultrafast = false,
            .provider_order => {
                const order = switch (try provider_order.parse(alloc, value)) {
                    .list => |list| list,
                    .unset, .invalid => return error.InvalidAgentRunValue,
                };
                if (self.provider_order) |old| provider_order.free(alloc, old);
                self.provider_order = order;
            },
            .provider_strict => self.provider_strict = true,
            .no_provider_strict => self.provider_strict = false,
        }
    }
};
