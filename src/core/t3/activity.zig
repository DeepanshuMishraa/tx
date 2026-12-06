//! Maps T3 turn items onto the tool rows the FX transcript draws. T3 names
//! tools after each provider (`Read`, `Bash`, `command_execution`); the
//! transcript reads FX tool names and arguments, so each item is translated
//! here once. Pure: no I/O, no clock.
const std = @import("std");
const types = @import("../shared/types.zig");
const Value = std.json.Value;

pub const State = enum { running, completed, failed, cancelled };

pub const Tool = struct {
    /// The FX tool name the transcript formats.
    name: []const u8,
    kind: types.ToolActivityKind,
    /// FX-shaped arguments, owned by the caller's allocator.
    arguments_json: []const u8,
    state: State,
    /// What the tool returned, borrowed from the item.
    result: ?[]const u8 = null,
    /// What the call acts on (a command, path, query, or URL), borrowed.
    target: []const u8 = "",

    /// The status line the transcript shows for the call, such as
    /// "Ran zig build" or "Reading src/main.zig". FX core writes these for its
    /// own tools; T3 calls need the same so their rows name what they did.
    /// Paths under `cwd` are shown relative to it. Owned by the caller.
    pub fn phrase(self: Tool, alloc: std.mem.Allocator, cwd: []const u8) ![]u8 {
        const done = self.state != .running;
        const target = relative(self.target, cwd);
        const verb: []const u8 = if (eql(self.name, "shell"))
            (if (done) "Ran" else "Running")
        else if (eql(self.name, "read_file"))
            (if (done) "Read" else "Reading")
        else if (eql(self.name, "write_file"))
            (if (done) "Wrote" else "Writing")
        else if (eql(self.name, "edit_file"))
            (if (done) "Edited" else "Editing")
        else if (eql(self.name, "web_fetch"))
            (if (done) "Fetched" else "Fetching")
        else if (eql(self.name, "web_search"))
            (if (done) "Searched the web for" else "Searching the web for")
        else if (eql(self.name, "glob_files") or eql(self.name, "grep_files"))
            (if (done) "Searched for" else "Searching for")
        else if (eql(self.name, "subagent"))
            (if (done) "Subagent finished:" else "Subagent running:")
        else
            (if (done) "Called" else "Calling");
        if (target.len == 0) return std.fmt.allocPrint(alloc, "{s} {s}", .{ verb, self.name });
        if (self.kind == .mcp) return std.fmt.allocPrint(alloc, "{s} {s}", .{ verb, self.name });
        return std.fmt.allocPrint(alloc, "{s} {s}", .{ verb, firstLine(target) });
    }
};

fn relative(path: []const u8, cwd: []const u8) []const u8 {
    const root = std.mem.trimEnd(u8, cwd, "/");
    if (root.len == 0 or path.len <= root.len + 1 or !std.mem.startsWith(u8, path, root) or path[root.len] != '/') return path;
    return path[root.len + 1 ..];
}

fn firstLine(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    return trimmed[0..end];
}

/// The row for `item`, or null when the item is not a tool call.
pub fn tool(alloc: std.mem.Allocator, item: Value) !?Tool {
    const kind = string(field(item, "type"));
    const state = itemState(item);
    if (eql(kind, "command_execution")) {
        var result_state = state;
        const exit = field(item, "exitCode");
        const failed_output = field(item, "outputIndicatesFailure");
        if (state == .completed and ((exit == .integer and exit.integer != 0) or (failed_output == .bool and failed_output.bool))) result_state = .failed;
        const command = string(field(item, "input"));
        return .{
            .name = "shell",
            .kind = .command,
            .arguments_json = try args(alloc, .{ .command = command }),
            .state = result_state,
            .result = optionalString(field(item, "output")),
            .target = command,
        };
    }
    if (eql(kind, "file_change")) {
        const path = string(field(item, "fileName"));
        return .{ .name = "edit_file", .kind = .edit, .arguments_json = try args(alloc, .{ .path = path }), .state = state, .target = path };
    }
    if (eql(kind, "web_search")) {
        const query = firstString(field(item, "patterns"));
        return .{ .name = "web_search", .kind = .read, .arguments_json = try args(alloc, .{ .query = query }), .state = state, .target = query };
    }
    if (eql(kind, "file_search")) {
        const pattern = string(field(item, "pattern"));
        return .{ .name = "glob_files", .kind = .list, .arguments_json = try args(alloc, .{ .pattern = pattern }), .state = state, .target = pattern };
    }
    if (eql(kind, "dynamic_tool") or eql(kind, "mcp_tool_call")) return try providerTool(alloc, item, state);
    return null;
}

/// A provider's own tool, such as Claude's `Read` or `Bash`.
fn providerTool(alloc: std.mem.Allocator, item: Value, state: State) !Tool {
    const name = string(field(item, "toolName"));
    const input = field(item, "input");
    const result = optionalString(field(item, "output"));
    const Mapping = struct { names: []const []const u8, fx: []const u8, kind: types.ToolActivityKind };
    const mappings = [_]Mapping{
        .{ .names = &.{ "Read", "read", "read_file", "view" }, .fx = "read_file", .kind = .read },
        .{ .names = &.{ "Write", "write", "write_file", "create" }, .fx = "write_file", .kind = .write },
        .{ .names = &.{ "Edit", "MultiEdit", "edit", "edit_file", "str_replace", "apply_patch", "NotebookEdit" }, .fx = "edit_file", .kind = .edit },
        .{ .names = &.{ "Bash", "bash", "shell", "exec_command", "run_command" }, .fx = "shell", .kind = .command },
        .{ .names = &.{ "Glob", "glob", "list_files", "LS", "ls" }, .fx = "glob_files", .kind = .list },
        .{ .names = &.{ "Grep", "grep", "search", "rg" }, .fx = "grep_files", .kind = .list },
        .{ .names = &.{ "WebFetch", "web_fetch", "fetch" }, .fx = "web_fetch", .kind = .read },
        .{ .names = &.{ "WebSearch", "web_search" }, .fx = "web_search", .kind = .read },
        .{ .names = &.{ "Task", "Agent", "spawn_agent", "subagent" }, .fx = "subagent", .kind = .subagent },
    };
    for (mappings) |mapping| {
        for (mapping.names) |candidate| {
            if (!eql(name, candidate)) continue;
            var target: []const u8 = "";
            const arguments = switch (mapping.kind) {
                .read, .write, .edit => if (eql(mapping.fx, "web_fetch")) blk: {
                    target = firstOf(input, &.{ "url", "uri" });
                    break :blk try args(alloc, .{ .url = target });
                } else if (eql(mapping.fx, "web_search")) blk: {
                    target = firstOf(input, &.{ "query", "q" });
                    break :blk try args(alloc, .{ .query = target });
                } else blk: {
                    target = firstOf(input, &.{ "file_path", "path", "notebook_path", "filePath" });
                    break :blk try args(alloc, .{ .path = target });
                },
                .command => blk: {
                    target = firstOf(input, &.{ "command", "cmd" });
                    break :blk try args(alloc, .{ .command = target });
                },
                .list => blk: {
                    target = firstOf(input, &.{ "pattern", "query", "path" });
                    break :blk try args(alloc, .{ .pattern = target, .path = firstOf(input, &.{"path"}) });
                },
                .subagent => blk: {
                    target = firstOf(input, &.{ "description", "prompt" });
                    break :blk try args(alloc, .{ .description = target });
                },
                else => unreachable,
            };
            return .{ .name = mapping.fx, .kind = mapping.kind, .arguments_json = arguments, .state = state, .result = result, .target = target };
        }
    }
    // Any other tool keeps its own name and arguments, as an MCP call does.
    const raw = if (input == .null) try alloc.dupe(u8, "{}") else try std.json.Stringify.valueAlloc(alloc, input, .{});
    return .{ .name = if (name.len == 0) "tool" else name, .kind = .mcp, .arguments_json = raw, .state = state, .result = result };
}

pub fn itemState(item: Value) State {
    const status = string(field(item, "status"));
    if (eql(status, "completed")) return .completed;
    if (eql(status, "failed") or eql(status, "error")) return .failed;
    if (eql(status, "cancelled") or eql(status, "interrupted") or eql(status, "declined") or eql(status, "superseded")) return .cancelled;
    return .running;
}

/// A subagent from `projection.subagents`, drawn as FX's subagent row.
pub fn subagent(alloc: std.mem.Allocator, entry: Value) !Tool {
    const title = string(field(entry, "title"));
    const description = if (title.len != 0) title else string(field(entry, "prompt"));
    return .{
        .name = "subagent",
        .kind = .subagent,
        .arguments_json = try args(alloc, .{ .description = description }),
        .state = itemState(entry),
        .result = optionalString(field(entry, "result")),
        .target = description,
    };
}

/// The FX turn for a T3 run: its ordinal, which T3 puts at the end of the ID.
pub fn turnId(run_id: []const u8) u64 {
    const colon = std.mem.lastIndexOfScalar(u8, run_id, ':') orelse return std.hash.Wyhash.hash(0, run_id);
    return std.fmt.parseUnsigned(u64, run_id[colon + 1 ..], 10) catch std.hash.Wyhash.hash(0, run_id);
}

pub fn outcome(state: State) types.ToolOutcomeKind {
    return switch (state) {
        .running, .completed => .completed,
        .failed => .failed,
        .cancelled => .cancelled,
    };
}

fn args(alloc: std.mem.Allocator, value: anytype) ![]const u8 {
    return std.json.Stringify.valueAlloc(alloc, value, .{});
}

fn firstOf(value: Value, keys: []const []const u8) []const u8 {
    if (value == .string) return value.string;
    for (keys) |key| {
        const found = string(field(value, key));
        if (found.len != 0) return found;
    }
    return "";
}

fn firstString(value: Value) []const u8 {
    if (value != .array or value.array.items.len == 0) return "";
    return string(value.array.items[0]);
}

fn optionalString(value: Value) ?[]const u8 {
    return if (value == .string and value.string.len != 0) value.string else null;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "T3 tool items become FX tool rows with FX arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const items = try std.json.parseFromSliceLeaky(Value, alloc,
        \\[{"type":"command_execution","status":"completed","input":"zig build","exitCode":1,"output":"error"},
        \\ {"type":"dynamic_tool","status":"running","toolName":"Read","input":{"file_path":"/repo/a.zig"}},
        \\ {"type":"dynamic_tool","status":"completed","toolName":"Grep","input":{"pattern":"fn main","path":"src"}},
        \\ {"type":"dynamic_tool","status":"completed","toolName":"mcp__docs__search","input":{"q":"x"}},
        \\ {"type":"file_change","status":"completed","fileName":"/repo/b.zig"},
        \\ {"type":"web_search","status":"completed","patterns":["zig 0.17"]},
        \\ {"type":"assistant_message","status":"completed","text":"hi"}]
    , .{});
    const rows = items.array.items;

    const shell = (try tool(alloc, rows[0])).?;
    try std.testing.expectEqualStrings("shell", shell.name);
    try std.testing.expectEqualStrings("{\"command\":\"zig build\"}", shell.arguments_json);
    try std.testing.expectEqual(State.failed, shell.state);
    try std.testing.expectEqualStrings("error", shell.result.?);
    try std.testing.expectEqualStrings("Ran zig build", try shell.phrase(alloc, "/repo"));

    const read = (try tool(alloc, rows[1])).?;
    try std.testing.expectEqualStrings("read_file", read.name);
    try std.testing.expectEqualStrings("{\"path\":\"/repo/a.zig\"}", read.arguments_json);
    try std.testing.expectEqual(State.running, read.state);
    try std.testing.expectEqualStrings("Reading a.zig", try read.phrase(alloc, "/repo/"));

    const grep = (try tool(alloc, rows[2])).?;
    try std.testing.expectEqualStrings("grep_files", grep.name);
    try std.testing.expectEqualStrings("{\"pattern\":\"fn main\",\"path\":\"src\"}", grep.arguments_json);

    const other = (try tool(alloc, rows[3])).?;
    try std.testing.expectEqualStrings("mcp__docs__search", other.name);
    try std.testing.expectEqual(types.ToolActivityKind.mcp, other.kind);

    try std.testing.expectEqualStrings("edit_file", (try tool(alloc, rows[4])).?.name);
    try std.testing.expectEqualStrings("{\"query\":\"zig 0.17\"}", (try tool(alloc, rows[5])).?.arguments_json);
    try std.testing.expect(try tool(alloc, rows[6]) == null);
}

test "T3 run IDs map to stable FX turn numbers" {
    try std.testing.expectEqual(@as(u64, 7), turnId("run:thread:abc:ordinal:7"));
    try std.testing.expect(turnId("odd") != 0);
}
