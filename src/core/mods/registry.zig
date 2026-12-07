const std = @import("std");

/// Registry for tool-like capabilities keyed by stable public name.
pub fn ToolRegistry(comptime Tool: type) type {
    return struct {
        const Self = @This();

        tools: []const Tool = &.{},

        /// Looks up a tool by name. Duplicate registry names are a programmer bug.
        pub fn lookup(self: Self, name: []const u8) ?*const Tool {
            for (self.tools) |*tool| {
                if (std.mem.eql(u8, tool.name, name)) return tool;
            }
            return null;
        }
    };
}

/// Registry for command-like capabilities keyed by a public command token and aliases.
/// A completion for a command's arguments that only the running app knows,
/// such as a server name.
pub const ArgumentCompletion = struct {
    /// The whole input it completes to, such as "/mcp show context7".
    full: []const u8,
    description: ?[]const u8 = null,
    /// Selected, the whole row is drawn selected, its description included,
    /// as the agent list draws its rows. Otherwise the description stays dim.
    select_description: bool = false,
};
