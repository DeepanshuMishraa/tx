//! What the model sees of the MCP engine: each server's tools under the
//! names fx gives them, and the has, validate, call, search, schema, and
//! snapshot operations fx's tool runtime asks for. The tool lists come from
//! the runtime; parsing, names, bindings, ranking, schemas, and call results
//! are fx's own MCP code.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const runtime_mod = @import("runtime.zig");
const config = @import("config.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const types = @import("../shared/types.zig");
const context_limits = @import("../config/context_limits.zig");
const permissions = @import("../permissions/permissions.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const tool_runtime = @import("../tooling/tool_runtime.zig");
const access_policy = @import("../mcp/access_policy.zig");
const catalog_state = @import("../mcp/catalog_state.zig");
const selected_schema = @import("../mcp/selected_schema.zig");
const tool_names = @import("../mcp/tool_names.zig");
const tool_result = @import("../mcp/tool_result.zig");
const tool_search = @import("../mcp/tool_search.zig");
const tools_feature = @import("../mcp/features/tools.zig");
const dropped_tools = @import("dropped_tools.zig");
const elicitation = @import("../mcp/elicitation.zig");
const elicitation_interaction = @import("../mcp/elicitation_interaction.zig");

const Allocator = std.mem.Allocator;
const Runtime = runtime_mod.Runtime;
const McpTool = catalog_state.McpTool;
const Access = tool_mcp_runtime.Access;
const Binding = tool_mcp_runtime.Binding;
const Cancel = ?*std.atomic.Value(bool);

pub const Catalog = struct {
    gpa: Allocator,
    io: std.Io,
    runtime: *Runtime,
    builtins: tool_dispatch.Registry,
    /// Every binding carries it, so a binding from another run, or from
    /// before a reload dropped a server, never matches. Read through
    /// `currentGeneration`, since `reload` changes it. 32 bits, since
    /// wasm32 has no 64-bit atomics; bindings only compare it for equality.
    generation: std.atomic.Value(u32),
    names: tool_names.Registry,
    mutex: std.Io.Mutex = .init,
    /// The servers the lists are of, from `runtime.servers()`, which keep
    /// their names until the runtime goes; replaced with `lists` by
    /// `reload`. Guarded by `mutex`.
    servers: []const config.Server,
    /// One per server in `servers`; guarded by `mutex`.
    lists: []List,
    /// The last number `serial` gave out; guarded by `mutex`.
    serials: u64 = 0,

    const List = struct {
        /// Which list this is, from `serial`: a list loaded for one a reload
        /// replaced meanwhile is dropped.
        token: u64,
        arena: ?std.heap.ArenaAllocator = null,
        tools: []McpTool = &.{},
        digest: ?[32]u8 = null,
        /// A new `serial` when the list changes, so no two lists, even of a
        /// server removed and added back, share one; bindings carry it.
        generation: u64 = 0,
        /// The server's `toolsEpoch` when this list was asked for.
        epoch: u64 = 0,
        state: enum { unknown, loaded, needs_login, failed } = .unknown,
        /// Why the list couldn't be had; owned by the catalog.
        failure: ?[]u8 = null,
    };

    const Found = struct { server: usize, tool: *const McpTool };

    /// `runtime` must outlive the catalog. `builtins` are fx's own tools, so an
    /// MCP tool's name never takes one of theirs.
    pub fn init(c: *Catalog, gpa: Allocator, io: std.Io, runtime: *Runtime, builtins: tool_dispatch.Registry) Allocator.Error!void {
        const servers = runtime.servers();
        const lists = try gpa.alloc(List, servers.len);
        const now: u96 = @bitCast(std.Io.Clock.real.now(io).nanoseconds);
        c.* = .{
            .gpa = gpa,
            .io = io,
            .runtime = runtime,
            .builtins = builtins,
            .generation = .init(@as(u32, @truncate(now)) | 1),
            .names = .init(gpa),
            .servers = servers,
            .lists = lists,
        };
        for (lists) |*l| l.* = .{ .token = c.serial() };
    }

    pub fn deinit(c: *Catalog) void {
        for (c.lists) |*l| freeList(c.gpa, l);
        c.gpa.free(c.lists);
        c.names.deinit();
        c.* = undefined;
    }

    /// Follows `Runtime.reload`, on the thread that called it: a server that
    /// kept running keeps its list, and the rest start without one. When a
    /// server the catalog knew went or was replaced, every binding and
    /// subagent view made before stops matching, as with a new host.
    pub fn reload(c: *Catalog, done: runtime_mod.Reloaded) Allocator.Error!void {
        const servers = c.runtime.servers();
        std.debug.assert(servers.len == done.kept.len);
        const lists = try c.gpa.alloc(List, servers.len);
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (servers, done.kept, lists) |s, kept, *l| {
            l.* = .{ .token = c.serial() };
            if (!kept) continue;
            for (c.servers, c.lists) |old, *from| if (from.token != 0 and std.mem.eql(u8, old.name, s.name)) {
                l.* = from.*;
                from.token = 0;
                break;
            };
        }
        for (c.lists) |*l| if (l.token != 0) freeList(c.gpa, l);
        c.gpa.free(c.lists);
        c.servers = servers;
        c.lists = lists;
        if (done.dropped) _ = c.generation.fetchAdd(2, .acq_rel);
    }

    fn currentGeneration(c: *const Catalog) u64 {
        return c.generation.load(.acquire);
    }

    fn freeList(gpa: Allocator, l: *List) void {
        if (l.arena) |*arena| arena.deinit();
        if (l.failure) |why| gpa.free(why);
    }

    /// A number no list or list state had, under `mutex` once others may run.
    fn serial(c: *Catalog) u64 {
        c.serials += 1;
        return c.serials;
    }

    /// The servers the catalog knows now. Their names outlive the catalog.
    fn currentServers(c: *Catalog) []const config.Server {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.servers;
    }

    fn indexLocked(c: *const Catalog, name: []const u8) ?usize {
        for (c.servers, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
        return null;
    }

    /// Server `name`'s list, if it is still list `token`.
    fn listLocked(c: *Catalog, name: []const u8, token: u64) ?*List {
        const l = &c.lists[c.indexLocked(name) orelse return null];
        return if (l.token == token) l else null;
    }

    /// The has, validate, and call operations, for checks made outside a
    /// tool context.
    pub fn runtimeCapabilities(c: *Catalog) tool_mcp_runtime.RuntimeCapabilities {
        const ops = Operations(Catalog);
        return .{ .context = c, .has_tool = ops.hasTool, .validate_tool = ops.validateTool, .call_tool = ops.callTool };
    }

    /// Points a tool context's MCP operations at this catalog. Every surface
    /// gets its MCP answers through this and `wireVia`, and no other adapter.
    pub fn wire(c: *Catalog, tc: *tool_runtime.Context) void {
        wireVia(Catalog, c, tc);
    }

    /// `wire` for a source that may replace its host while contexts live, as
    /// the terminal app does on a reload. Each operation asks `source` for the
    /// catalog of the host it has when the operation runs, and gives it back
    /// when the operation ends: `Source` has `pub fn acquireCatalog(*Source) ?*Catalog`
    /// and `pub fn releaseCatalog(*Source, *Catalog) void`. With no catalog an
    /// operation answers as a context with no MCP does.
    pub fn wireVia(comptime Source: type, source: *Source, tc: *tool_runtime.Context) void {
        const ops = Operations(Source);
        tc.mcp_ctx = source;
        tc.mcp_has_tool = ops.hasTool;
        tc.mcp_access_changed = ops.accessChanged;
        tc.mcp_validate_tool = ops.validateTool;
        tc.mcp_call_tool = ops.callTool;
        tc.mcp_search_tools = ops.searchTools;
        tc.mcp_tool_schema = ops.toolSchema;
        tc.mcp_snapshot_tool = ops.snapshotTool;
    }

    /// A catalog is its own source: it is always there, and nothing to give back.
    fn acquireCatalog(c: *Catalog) ?*Catalog {
        return c;
    }

    fn releaseCatalog(_: *Catalog, _: *Catalog) void {}

    pub fn hasTool(c: *Catalog, name: []const u8, access: Access) bool {
        if (!c.mayAllow(access)) return false;
        c.ensure(name, null) catch return false;
        return c.allows(access, name);
    }

    pub fn validateTool(c: *Catalog, arena: Allocator, name: []const u8, arguments_json: []const u8, access: Access) !tool_mcp_runtime.ValidationResult {
        if (!c.mayAllow(access)) return .not_available;
        try c.ensure(name, null);
        if (!c.allows(access, name)) return .not_available;
        tools_feature.validateArguments(arena, arguments_json, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .invalid = try fmt_rt.allocPrint(arena, "Invalid arguments for MCP tool {s}: {s}", .{ name, @errorName(err) }) };
        };
        return .{ .valid = c.currentGeneration() };
    }

    /// Null when no server has the tool.
    pub fn callTool(
        c: *Catalog,
        arena: Allocator,
        name: []const u8,
        arguments_json: []const u8,
        max_tool_result_bytes: usize,
        options: tool_mcp_runtime.CallOptions,
    ) !?tool_mcp_runtime.CallResult {
        if (!c.mayAllow(options.access)) return error.McpAccessDenied;
        if (options.expected_binding) |b| if (b.runtime_generation != c.currentGeneration()) return error.McpAdvertisedToolChanged;
        if (options.expected_runtime_generation) |g| if (g != c.currentGeneration()) return error.McpAuthorityChanged;
        try c.ensureCurrent(name, options.cancel_flag);
        const server, const tool, const transport, const how, const input_schema = found: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            const found = c.findLocked(name) orelse return null;
            if (!c.allowsLocked(options.access, found.server, name)) return error.McpAccessDenied;
            if (options.expected_binding) |b| {
                if (!b.sameDefinition(c.bindingLocked(found.server, found.tool.*))) return error.McpAdvertisedToolChanged;
            }
            const s = c.servers[found.server];
            break :found .{
                s.name,
                try arena.dupe(u8, found.tool.original_name),
                @tagName(s.transport),
                signIn(c.runtime.options.slash_commands, s.source),
                try arena.dupe(u8, found.tool.input_schema_json),
            };
        };
        // A value the model wrote as text goes out as the type the tool's
        // schema names, so a server that checks types takes the call.
        const sent_arguments = if (try tools_feature.repairArgumentTypes(arena, input_schema, arguments_json)) |repaired| sent: {
            for (repaired.fields) |field| {
                debug_trace.logf("mcp", "MCP argument sent as its schema's type server={s} tool={s} field={s} type={t}", .{ server, tool, field.name, field.json_type });
            }
            break :sent repaired.arguments_json;
        } else arguments_json;
        var asking: Asking = .{ .responder = options.input_responder orelse undefined, .tool = name, .cancel = options.cancel_flag, .io = c.io };
        const observed = if (options.observer) |observer| observer.beginMcp(.{ .call_id = options.call_id, .server = server, .tool = tool, .transport = transport }) else null;
        const asker: ?runtime_mod.Asker = if (options.input_responder != null) .{ .context = &asking, .ask = Asking.ask } else null;
        const answer = c.runtime.callObserved(arena, server, tool, sent_arguments, options.cancel_flag, asker, options.progress, observed) catch |err| {
            if (observed) |call| call.end(if (err == error.Cancelled) .cancelled else .failure, @errorName(err));
            asking.finish(arena, .abandoned);
            return err;
        };
        // The questions asked end with the call: an editor hears that a URL it
        // opened was used (ACP `elicitation/complete`).
        asking.finish(arena, if (answer == .result) .completed else .abandoned);
        // A call that gets the 401 itself, on a login that worked until now, hears the refusal and the
        // server's words, as a search that finds the server waiting for a login does.
        const refused: ?[]const u8 = switch (answer) {
            .ended => |e| if (e.outcome == .needs_auth) try c.runtime.refusedLogin(arena, server) else null,
            else => null,
        };
        const result = render(arena, server, name, answer, max_tool_result_bytes, options.view, how, refused) catch |err| {
            if (observed) |call| call.end(.failure, @errorName(err));
            return err;
        };
        if (observed) |call| call.end(if (result) |value| value.status.observed() else .unavailable, null);
        return result;
    }

    pub fn searchTools(
        c: *Catalog,
        alloc: Allocator,
        request: tool_mcp_runtime.SearchRequest,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: Access,
        cancel: Cancel,
    ) !tool_mcp_runtime.SearchResult {
        // A subagent's view from before the servers changed finds none of them, and says why.
        if (c.accessChanged(access)) return .{ .model_output = try tool_search.writeServersChanged(alloc, tool_mcp_runtime.servers_changed_reason) };
        const servers = c.currentServers();
        if (request.server) |name| {
            for (servers) |s| {
                if (std.mem.eql(u8, s.name, name)) break;
            } else return .{ .model_output = try tool_search.renderServerNotFound(alloc) };
        }
        // Every server starts at once, then each list is waited for.
        for (servers) |s| if (searched(request, s)) c.runtime.prepare(s.name) catch {};
        for (servers) |s| if (searched(request, s)) try c.refresh(s.name, cancel);
        if (try c.renderUnavailable(alloc, request)) |output| return .{ .model_output = output };

        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        var candidates: collections.List(tool_search.Candidate) = .empty;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.servers, c.lists, 0..) |s, l, i| {
            if (!searched(request, s) or l.state != .loaded) continue;
            for (l.tools) |*tool| {
                if (!c.allowsLocked(access, i, tool.prefixed_name)) continue;
                if (!try tool_search.searchable(scratch.allocator(), permission_rules, s.name, tool)) continue;
                try candidates.append(scratch.allocator(), .{ .server_name = s.name, .instructions = try c.runtime.instructions(scratch.allocator(), s.name), .tool = tool, .binding = c.bindingLocked(i, tool.*) });
            }
        }
        // An open search that matches nothing says which servers it couldn't
        // look in; one that names a server said so above.
        const open = request.server == null;
        var matched: std.ArrayList(usize) = .empty;
        defer matched.deinit(alloc);
        var result = try tool_search.rank(alloc, candidates.items, request, limits, if (open) &matched else null);
        errdefer result.deinit(alloc);
        if (open and matched.items.len == 0) result.model_output = try c.withUnavailableLocked(alloc, result.model_output);
        return result;
    }

    /// `page` saying why each searched server whose list failed, needs a
    /// login, or is held was skipped.
    fn withUnavailableLocked(c: *Catalog, alloc: Allocator, page: []u8) ![]u8 {
        var reasons: collections.List([]const u8) = .empty;
        defer {
            for (reasons.items) |reason| alloc.free(reason);
            reasons.deinit(alloc);
        }
        for (c.servers, c.lists) |s, l| {
            const reason = try c.unavailableText(alloc, s, l) orelse continue;
            errdefer alloc.free(reason);
            try reasons.append(alloc, reason);
        }
        if (reasons.items.len == 0) return page;
        return tool_search.withUnavailable(alloc, page, reasons.items);
    }

    pub fn toolSchema(
        c: *Catalog,
        alloc: Allocator,
        name: []const u8,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: Access,
        cancel: Cancel,
    ) !?tool_mcp_runtime.ToolSchemaResult {
        if (cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (!c.mayAllow(access)) return null;
        try c.ensure(name, cancel);
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const found = c.findLocked(name) orelse {
            // A caller with a limited view (a subagent) hears nothing of a server it may not use: not for a name the
            // rules hide, nor for one on a server its view leaves out. The main agent's view is not limited, and it
            // hears why a tool can't be used, as it always has, even when a rule hides the tool.
            if (access != .unrestricted and permissions.rulesDenyAllTargetsForPermission(permission_rules, name)) return null;
            return c.whyUnavailableLocked(alloc, name, access);
        };
        if (!c.allowsLocked(access, found.server, name)) return null;
        if (permissions.rulesDenyAllTargetsForPermission(permission_rules, name)) return null;
        const instructions = try c.runtime.instructions(alloc, c.servers[found.server].name);
        defer if (instructions) |text| alloc.free(text);
        var projection = try selected_schema.project(alloc, found.tool.*, instructions, limits);
        if (projection == .selected) projection.selected.mcp_binding = c.bindingLocked(found.server, found.tool.*);
        return projection;
    }

    /// Every tool of the always-loaded servers, so an editor's tools are
    /// callable each turn without a search. Their lists
    /// load first, all at once.
    pub fn snapshotAlwaysLoadedTools(
        c: *Catalog,
        alloc: Allocator,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: Access,
        cancel: Cancel,
    ) !selected_schema.AlwaysLoadedTools {
        const servers = c.currentServers();
        for (servers) |s| if (s.always_loaded) c.runtime.prepare(s.name) catch {};
        for (servers) |s| if (s.always_loaded) try c.refresh(s.name, cancel);
        var loaded: selected_schema.AlwaysLoaded = .init(limits);
        errdefer loaded.deinit(alloc);
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.servers, c.lists, 0..) |s, l, i| {
            if (!s.always_loaded or l.state != .loaded) continue;
            const instructions = try c.runtime.instructions(alloc, s.name);
            defer if (instructions) |text| alloc.free(text);
            for (l.tools) |*tool| {
                if (permissions.rulesDenyAllTargetsForPermission(permission_rules, tool.prefixed_name)) continue;
                if (!c.allowsLocked(access, i, tool.prefixed_name)) continue;
                try loaded.add(alloc, tool.*, instructions, c.bindingLocked(i, tool.*), limits);
            }
        }
        return loaded.finish(alloc);
    }

    /// Whether an advertised tool is still the one the model was shown.
    pub fn snapshotToolDefinition(
        c: *Catalog,
        alloc: Allocator,
        name: []const u8,
        known_binding: Binding,
        permission_rules: types.PermissionRuleSet,
        limits: context_limits.Values,
        access: Access,
    ) !tool_mcp_runtime.DefinitionSnapshot {
        if (!c.mayAllow(access)) return .unavailable;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const found = c.findLocked(name) orelse return .unavailable;
        if (!c.allowsLocked(access, found.server, name)) return .unavailable;
        if (permissions.rulesDenyAllTargetsForPermission(permission_rules, name)) return .unavailable;
        const current = c.bindingLocked(found.server, found.tool.*);
        if (std.meta.eql(known_binding, current)) return .current;
        const instructions = try c.runtime.instructions(alloc, c.servers[found.server].name);
        defer if (instructions) |text| alloc.free(text);
        var projection = try selected_schema.project(alloc, found.tool.*, instructions, limits);
        if (projection == .rejected) {
            projection.deinit(alloc);
            return .unavailable;
        }
        if (projection.selected.notice) |notice| alloc.free(notice);
        errdefer alloc.free(projection.selected.model_output);
        return .{ .updated = .{ .name = try alloc.dupe(u8, name), .schema_json = projection.selected.model_output, .mcp_binding = current } };
    }

    /// The names of the tools in the lists the catalog has, owned by `alloc`.
    /// Every loaded tool is named: what a deny rule hides is decided by the
    /// mode of the agent that uses the list (`permissions.mcpRules`), not here.
    pub fn snapshotToolNames(c: *Catalog, alloc: Allocator) ![][]u8 {
        var names: collections.List([]u8) = .empty;
        errdefer {
            for (names.items) |n| alloc.free(n);
            names.deinit(alloc);
        }
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.lists) |l| {
            if (l.state != .loaded) continue;
            for (l.tools) |tool| {
                const name = try alloc.dupe(u8, tool.prefixed_name);
                names.append(alloc, name) catch |err| {
                    alloc.free(name);
                    return err;
                };
            }
        }
        return names.toOwnedSlice(alloc);
    }

    /// What a subagent may use: every server its parent may use, whether or
    /// not its list has loaded, and the tools of the lists already loaded.
    /// Access is not decided by rules: a deny rule applies to the mode the
    /// agent runs in, on every path that uses the tool (`permissions.mcpRules`).
    pub fn snapshotAccessView(
        c: *Catalog,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !access_policy.View {
        var servers: collections.List(access_policy.ServerIdentity) = .empty;
        var tools: collections.List(access_policy.ToolIdentity) = .empty;
        errdefer {
            for (servers.items) |*s| s.deinit(alloc);
            servers.deinit(alloc);
            for (tools.items) |*t| t.deinit(alloc);
            tools.deinit(alloc);
        }
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        const statuses = try c.runtime.statuses(scratch.allocator());
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.servers, c.lists) |s, l| {
            // The runtime may have moved on to a reload the catalog hasn't
            // taken yet; a server it no longer has is left out.
            const status = statusOf(statuses, s.name) orelse continue;
            switch (status.state) {
                .waiting_for_approval, .rejected, .disabled, .unsupported, .missing_env, .invalid_env => continue,
                else => {},
            }
            const server_name = try alloc.dupe(u8, s.name);
            errdefer alloc.free(server_name);
            try servers.append(alloc, .{ .name = server_name });
            if (l.state != .loaded) continue;
            for (l.tools) |tool| {
                const name = try alloc.dupe(u8, tool.prefixed_name);
                errdefer alloc.free(name);
                const owner_server = try alloc.dupe(u8, s.name);
                errdefer alloc.free(owner_server);
                try tools.append(alloc, .{ .name = name, .server_name = owner_server });
            }
        }
        const owner = try alloc.dupe(u8, owner_id);
        errdefer alloc.free(owner);
        const parent = try alloc.dupe(u8, parent_id);
        errdefer alloc.free(parent);
        const server_slice = try servers.toOwnedSlice(alloc);
        errdefer {
            for (server_slice) |*s| s.deinit(alloc);
            alloc.free(server_slice);
        }
        return .{
            .runtime_generation = c.currentGeneration(),
            .owner_id = owner,
            .parent_id = parent,
            .servers = server_slice,
            .tools = try tools.toOwnedSlice(alloc),
        };
    }

    /// The servers the model's prompt lists. Project servers that aren't
    /// approved stay out of it.
    /// The names of the servers the model may reach, for the toolbox menu:
    /// every configured server but one waiting for approval or rejected.
    /// `alloc` owns the slice and each name.
    pub fn serverNames(c: *Catalog, alloc: Allocator) ![]const []const u8 {
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        const statuses = try c.runtime.statuses(scratch.allocator());
        var out: collections.List([]const u8) = .empty;
        errdefer {
            for (out.items) |name| alloc.free(name);
            out.deinit(alloc);
        }
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.servers) |server| {
            const s = statusOf(statuses, server.name) orelse continue;
            switch (s.state) {
                .waiting_for_approval, .rejected => continue,
                else => {},
            }
            const name = try alloc.dupe(u8, s.name);
            errdefer alloc.free(name);
            try out.append(alloc, name);
        }
        return out.toOwnedSlice(alloc);
    }

    // ---- lists ----

    fn searched(request: tool_mcp_runtime.SearchRequest, s: config.Server) bool {
        if (s.held != null) return false;
        const name = request.server orelse return true;
        return std.mem.eql(u8, s.name, name);
    }

    /// Loads the lists that could hold `name`, until one does.
    fn ensure(c: *Catalog, name: []const u8, cancel: Cancel) !void {
        if (c.known(name)) return;
        try c.load(name, cancel);
    }

    /// `ensure` before a call: a list its server may have changed since is
    /// loaded again first, so a tool the server took away is refused unsent.
    /// Only calls wait for this; showing the model a list a moment old is
    /// harmless, as its calls come here.
    fn ensureCurrent(c: *Catalog, name: []const u8, cancel: Cancel) !void {
        if (c.upToDate(name)) return;
        try c.load(name, cancel);
    }

    fn load(c: *Catalog, name: []const u8, cancel: Cancel) !void {
        const servers = c.currentServers();
        switch (c.ownerOf(servers, name)) {
            .server => |i| if (servers[i].held == null) try c.refresh(servers[i].name, cancel),
            .gone => {},
            // No list has held this name, so it can't say which server does: any server whose name prefixes it may,
            // and each is loaded until one does.
            .unknown => for (servers) |s| {
                if (s.held != null or !tool_names.matchesServer(name, s.name)) continue;
                try c.refresh(s.name, cancel);
                if (c.known(name)) return;
            },
        }
    }

    const Owner = union(enum) {
        /// The server, as an index into the servers asked about.
        server: usize,
        /// The registry bound the name to a server these servers no longer have.
        gone,
        /// No list has ever held a tool of this name.
        unknown,
    };

    /// Who `name` belongs to, by the session's name registry: the server whose list assigned the alias, which is what a
    /// call finds a tool by. A name no list has held has no binding, and its spelling can't tell the servers apart
    /// (`mcp_linear_dev_x` fits `linear` and `linear_dev`).
    fn ownerOf(c: *Catalog, servers: []const config.Server, name: []const u8) Owner {
        const bound = c.names.serverName(name) orelse return .unknown;
        for (servers, 0..) |s, i| if (std.mem.eql(u8, s.name, bound)) return .{ .server = i };
        return .gone;
    }

    /// The one server whose name prefixes `name`; none when no server does or when two or more do.
    fn onlyPrefixMatch(servers: []const config.Server, name: []const u8) ?usize {
        var only: ?usize = null;
        for (servers, 0..) |s, i| {
            if (!tool_names.matchesServer(name, s.name)) continue;
            if (only != null) return null;
            only = i;
        }
        return only;
    }

    fn known(c: *Catalog, name: []const u8) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.findLocked(name) != null;
    }

    /// `name` is in a loaded list its server hasn't changed since.
    fn upToDate(c: *Catalog, name: []const u8) bool {
        const server, const epoch = found: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            const found = c.findLocked(name) orelse return false;
            break :found .{ c.servers[found.server].name, c.lists[found.server].epoch };
        };
        return epoch == c.runtime.toolsEpoch(server);
    }

    /// Whether `access` is a subagent's view from before the servers last
    /// changed: a server dropped since, so the view allows nothing now.
    fn accessChanged(c: *const Catalog, access: Access) bool {
        return switch (access) {
            .scoped => |scope| scope.captured.runtime_generation != c.currentGeneration(),
            .unrestricted, .servers, .disabled => false,
        };
    }

    /// False when `access` can allow nothing here: no MCP, or a subagent's
    /// view from another host. Checked before a list is loaded.
    fn mayAllow(c: *const Catalog, access: Access) bool {
        return switch (access) {
            .unrestricted, .servers => true,
            .disabled => false,
            .scoped => |scope| scope.captured.runtime_generation == c.currentGeneration(),
        };
    }

    /// A subagent may use a tool its view lists, or any tool of a server in
    /// its view. Servers start when first needed, so a list that loads after
    /// the subagent was made still counts
    /// (tests/tla/mcp_host/SubagentAccess.tla NotNarrower).
    fn allowsLocked(c: *const Catalog, access: Access, server: usize, name: []const u8) bool {
        if (!c.mayAllow(access)) return false;
        return switch (access) {
            .scoped => |scope| scope.captured.tool(name) != null or
                scope.captured.server(c.servers[server].name) != null,
            .servers => |filter| filter.allows(c.servers[server].name),
            else => true,
        };
    }

    /// Who serves `name`, for an editor's tool-call display; null when no
    /// loaded list has it. Owned by the caller.
    pub fn toolIdentity(c: *Catalog, alloc: Allocator, name: []const u8) Allocator.Error!?catalog_state.ToolIdentity {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const found = c.findLocked(name) orelse return null;
        const server = try alloc.dupe(u8, c.servers[found.server].name);
        errdefer alloc.free(server);
        const tool = try alloc.dupe(u8, found.tool.original_name);
        errdefer alloc.free(tool);
        return .{ .server = server, .tool = tool, .title = try catalog_state.displayTitle(alloc, found.tool.*) };
    }

    /// `allowsLocked` for a tool in a loaded list; false when none has it.
    fn allows(c: *Catalog, access: Access, name: []const u8) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const found = c.findLocked(name) orelse return false;
        return c.allowsLocked(access, found.server, name);
    }

    fn findLocked(c: *const Catalog, name: []const u8) ?Found {
        for (c.lists, 0..) |l, i| {
            if (l.state != .loaded) continue;
            for (l.tools) |*tool| if (std.mem.eql(u8, tool.prefixed_name, name)) return .{ .server = i, .tool = tool };
        }
        return null;
    }

    fn bindingLocked(c: *const Catalog, server: usize, tool: McpTool) Binding {
        const generation = c.lists[server].generation;
        return .{
            .runtime_generation = c.currentGeneration(),
            .connection_generation = generation,
            .catalog_generation = generation,
            .auth_generation = 0,
            .definition_digest = catalog_state.definitionDigest(tool, null),
        };
    }

    /// Gets server `name`'s list from the runtime and replaces the catalog's
    /// copy, unless a reload replaced that list meanwhile.
    fn refresh(c: *Catalog, name: []const u8, cancel: Cancel) !void {
        const server, const token = found: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            const i = c.indexLocked(name) orelse return;
            break :found .{ c.servers[i], c.lists[i].token };
        };
        if (server.held != null) return;
        var scratch: std.heap.ArenaAllocator = .init(c.gpa);
        defer scratch.deinit();
        // Read first: a change that comes while the list is on its way
        // leaves this list out of date.
        const epoch = c.runtime.toolsEpoch(server.name);
        const result = try c.runtime.tools(scratch.allocator(), server.name, cancel);
        switch (result) {
            .tools => |listed| {
                var arena: std.heap.ArenaAllocator = .init(c.gpa);
                errdefer arena.deinit();
                const tools = try c.build(arena.allocator(), server.name, listed);
                const digest = catalog_state.digestTools(tools);
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                const l = c.listLocked(server.name, token) orelse {
                    arena.deinit();
                    return;
                };
                if (l.digest == null or !std.mem.eql(u8, &l.digest.?, &digest)) l.generation = c.serial();
                if (l.arena) |*old| old.deinit();
                l.arena = arena;
                l.tools = tools;
                l.digest = digest;
                l.epoch = epoch;
                c.setStateLocked(l, .loaded, null);
            },
            .needs_login => {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                c.setStateLocked(c.listLocked(server.name, token) orelse return, .needs_login, null);
            },
            .failed => |why| {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                c.setStateLocked(c.listLocked(server.name, token) orelse return, .failed, why);
            },
            .unknown_server => {},
        }
    }

    fn setStateLocked(c: *Catalog, l: *List, state: @FieldType(List, "state"), failure: ?[]const u8) void {
        if (l.failure) |old| c.gpa.free(old);
        l.failure = if (failure) |why| c.gpa.dupe(u8, why) catch null else null;
        l.state = state;
    }

    /// The tools of one listed server as fx names them, in `a`.
    fn build(c: *Catalog, a: Allocator, server_name: []const u8, listed: []const runtime_mod.Tool) Allocator.Error![]McpTool {
        var out: collections.List(McpTool) = .empty;
        for (listed) |item| {
            const parsed = switch (try dropped_tools.read(a, item.raw)) {
                .tool => |tool| tool,
                .left_out => |left_out| {
                    debug_trace.logf("mcp", "MCP tool left out server={s} tool={s} err={s}", .{ server_name, item.name, @errorName(left_out.err) });
                    continue;
                },
            };
            const prefixed = c.names.name(a, c.builtins, server_name, parsed.name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.McpToolNameLimitExceeded => {
                    debug_trace.logf("mcp", "MCP tool left out server={s} tool={s} err={s}", .{ server_name, item.name, @errorName(err) });
                    continue;
                },
            };
            try out.append(a, .{
                .original_name = parsed.name,
                .prefixed_name = prefixed,
                .title = parsed.title,
                .description = if (std.mem.trim(u8, parsed.description, &std.ascii.whitespace).len > 0) parsed.description else try a.dupe(u8, "MCP tool"),
                .input_schema_json = parsed.input_schema_json,
                .output_schema_json = parsed.output_schema_json,
                .icons_json = parsed.icons_json,
                .annotations_json = parsed.annotations_json,
                .metadata_json = parsed.metadata_json,
                .tags = try tool_names.tagsFor(a, server_name, parsed.name),
            });
        }
        return out.items;
    }

    /// Why server `s` offers the model no tools now, in the words both a
    /// search that finds nothing and a tool that can't be selected use;
    /// null when nothing keeps its tools from the model.
    fn unavailableText(c: *Catalog, alloc: Allocator, s: config.Server, l: List) !?[]u8 {
        return switch (l.state) {
            .needs_login => blk: {
                const refused = try c.runtime.refusedLogin(alloc, s.name);
                defer if (refused) |text| alloc.free(text);
                break :blk try needsLoginText(alloc, s.name, signIn(c.runtime.options.slash_commands, s.source), refused);
            },
            .failed => try fmt_rt.allocPrint(alloc, "MCP server '{s}' is unavailable: {s}", .{ s.name, l.failure orelse "it did not start" }),
            else => if (s.held == .missing_env)
                try tool_search.missingEnvironmentText(alloc, s.name, s.missing orelse "a variable")
            else if (s.held == .invalid_env)
                try fmt_rt.allocPrint(alloc, "MCP server '{s}' can't use {s}: its value holds a line break or another character a header can't carry. Fix it, then restart fx.", .{ s.name, s.missing orelse "a variable" })
            else
                null,
        };
    }

    /// Why `name` can't be selected when its server's list didn't load, so
    /// the model hears more than "not found". The server is the one the name is bound to. A name no list has held may
    /// be a tool of the one server it could belong to, but blames none when two could own it. A server outside the
    /// caller's view says nothing.
    fn whyUnavailableLocked(c: *Catalog, alloc: Allocator, name: []const u8, access: Access) !?tool_mcp_runtime.ToolSchemaResult {
        const i = switch (c.ownerOf(c.servers, name)) {
            .server => |bound| bound,
            .gone => return null,
            .unknown => onlyPrefixMatch(c.servers, name) orelse return null,
        };
        if (!c.allowsLocked(access, i, name)) return null;
        const text = try c.unavailableText(alloc, c.servers[i], c.lists[i]) orelse return null;
        return .{ .rejected = .{ .model_output = text } };
    }

    /// The answer for a search that names a server needing a login, or one
    /// that is down.
    fn renderUnavailable(c: *Catalog, alloc: Allocator, request: tool_mcp_runtime.SearchRequest) !?[]u8 {
        const named = request.server orelse request.query.raw;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.servers, c.lists) |s, l| {
            if (!tool_search.queryContainsCompleteIdentity(named, s.name)) continue;
            if (l.state == .needs_login) {
                const how = signIn(c.runtime.options.slash_commands, s.source);
                const refused = try c.runtime.refusedLogin(alloc, s.name);
                defer if (refused) |text| alloc.free(text);
                const guidance = try loginGuidance(alloc, request.login_sentence, s.name, how, refused);
                defer alloc.free(guidance);
                return try tool_search.writeAuthenticationRequired(alloc, s.name, .{ .oauth = guidance });
            }
            if (s.held == .missing_env) {
                return try tool_search.writeAuthenticationRequired(alloc, s.name, .{ .bearer_environment = s.missing orelse "" });
            }
        }
        const name = request.server orelse return null;
        for (c.servers, c.lists) |s, l| {
            if (!std.mem.eql(u8, s.name, name) or l.state != .failed) continue;
            return try tool_search.writeServerFailure(alloc, s.name, l.failure orelse "the server is unavailable");
        }
        return null;
    }
};

/// What a search page says to do about a server that needs a login. A command prints the page's message as it is,
/// so it gets the sentence `toolbox {open}` says; the model gets the step to take, then to search again.
fn loginGuidance(alloc: Allocator, login_sentence: bool, server: []const u8, how: SignIn, refused: ?[]const u8) ![]u8 {
    if (login_sentence) return needsLoginText(alloc, server, how, refused);
    const step = try signInStep(alloc, server, how);
    defer alloc.free(step);
    step[0] = std.ascii.toUpper(step[0]);
    if (refused) |why| return fmt_rt.allocPrint(alloc, "{s} {s}, then search again.", .{ why, step });
    return fmt_rt.allocPrint(alloc, "{s}, then search again.", .{step});
}

/// How long fx's question UI waits for the user before giving up.
const question_timeout_ms: i64 = 10 * 60 * 1000;

/// A call's questions, asked through the tool context's input responder:
/// fx's question UI in the shell, the client's elicitation in ACP.
const Asking = struct {
    responder: tool_mcp_runtime.InputResponder,
    tool: []const u8,
    cancel: ?*std.atomic.Value(bool),
    io: std.Io,
    /// The last question's origin, once one was asked.
    origin: ?tool_mcp_runtime.InputOrigin = null,
    /// The user has heard that fx declined a question of this call; a server that asks again is not told again.
    told: bool = false,

    fn finish(self: *const Asking, alloc: Allocator, outcome: tool_mcp_runtime.ContinuationTerminal) void {
        if (self.origin) |origin| self.responder.finish(alloc, origin, outcome);
    }

    fn ask(context: *anyopaque, alloc: Allocator, question: runtime_mod.Question) anyerror!?[]u8 {
        const self: *Asking = @ptrCast(@alignCast(context));
        const origin: tool_mcp_runtime.InputOrigin = .{
            .wire = wireFor(question.version),
            .server_name = question.server,
            .operation = .{ .tools_call = self.tool },
            .connection_generation = 0,
            .client_generation = 0,
            .catalog_generation = 0,
            .request_generation = 0,
            .auth_generation = 0,
            .deadline_ms = std.Io.Clock.awake.now(self.io).toMilliseconds() + question_timeout_ms,
            .lifecycle_cancel_flag = self.cancel,
        };
        self.origin = origin;
        const signal = question.url_wait orelse {
            const answer = try self.respond(alloc, origin, .{ .input_requests_json = question.input_requests_json, .requests = question.requests }, question.server);
            return @constCast(answer);
        };
        // A surface with no Retry control (ACP) waits for the server alone.
        if (!self.responder.legacy_url_manual_completion) return self.waitForUrls(signal, origin.deadline_ms);
        const answer = try self.respond(alloc, origin, .{
            .input_requests_json = question.input_requests_json,
            .legacy_retry_without_responses = true,
            .legacy_url_phase = .await_completion,
            .legacy_url_completion_signal = signal,
        }, question.server);
        return @constCast(answer);
    }

    /// Puts the question to the surface's responder. When the responder refuses it, the user hears why, and the
    /// error goes on, so the form is declined as before.
    fn respond(self: *Asking, alloc: Allocator, origin: tool_mcp_runtime.InputOrigin, required: tool_mcp_runtime.InputRequired, server: []const u8) anyerror![]const u8 {
        return self.responder.callback(self.responder.context, alloc, origin, required) catch |err| {
            self.tellDeclined(alloc, server, err);
            return err;
        };
    }

    fn tellDeclined(self: *Asking, alloc: Allocator, server: []const u8, err: anyerror) void {
        if (self.told) return;
        const text = (elicitation_interaction.declinedText(alloc, server, err) catch {
            debug_trace.logf("mcp", "MCP declined-question notice dropped: out of memory server={s}", .{server});
            return;
        }) orelse return;
        self.told = true;
        self.responder.declined(text);
    }

    /// Waits until the server completes every URL, the question's deadline,
    /// or a cancel. The owner reads the signal, so there is no answer.
    fn waitForUrls(self: *const Asking, signal: *const tool_mcp_runtime.LegacyUrlCompletionSignal, deadline_ms: i64) ?[]u8 {
        while (signal.status.load(.acquire) == .pending) {
            if (self.cancel) |flag| if (flag.load(.acquire)) break;
            if (std.Io.Clock.awake.now(self.io).toMilliseconds() >= deadline_ms) break;
            std.Io.sleep(self.io, .fromMilliseconds(50), .awake) catch {};
        }
        return null;
    }

    /// A 2025 server's form schema reads by its version's rules.
    fn wireFor(version: ?[]const u8) elicitation.Wire {
        const v = version orelse return .modern_mcp;
        if (std.mem.eql(u8, v, "2025-06-18") or std.mem.eql(u8, v, "2025-03-26")) return .legacy_mcp_2025_06;
        if (std.mem.startsWith(u8, v, "2025-")) return .legacy_mcp_2025_11;
        return .modern_mcp;
    }
};

/// Turns the runtime's answer into the result the model sees, through fx's
/// result projection: content, images, size limits, and errors.
fn statusOf(statuses: []const runtime_mod.Status, name: []const u8) ?runtime_mod.Status {
    for (statuses) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn render(arena: Allocator, server: []const u8, name: []const u8, answer: runtime_mod.CallResult, max_bytes: usize, view: tool_mcp_runtime.ResultView, how: SignIn, refused: ?[]const u8) !?tool_mcp_runtime.CallResult {
    const response = switch (answer) {
        .result => |r| if (view == .as_sent)
            return try tool_result.commandData(arena, .{
                .tool_name = name,
                .content_json = r.content,
                .structured_json = r.structured,
                .is_error = r.is_error,
                .max_bytes = max_bytes,
            })
        else if (r.structured) |structured|
            try fmt_rt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{{\"content\":{s},\"structuredContent\":{s},\"isError\":{s}}}}}", .{ r.content, structured, if (r.is_error) "true" else "false" })
        else
            try fmt_rt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":0,\"result\":{{\"content\":{s},\"isError\":{s}}}}}", .{ r.content, if (r.is_error) "true" else "false" }),
        .failure => |f| if (f.data) |data|
            try fmt_rt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{{\"code\":{d},\"message\":{s},\"data\":{s}}}}}", .{ f.code, f.message, data })
        else
            try fmt_rt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":0,\"error\":{{\"code\":{d},\"message\":{s}}}}}", .{ f.code, f.message }),
        // A command hears that the tool ran and its answer was too large, as
        // for data over its cap (`tool_result.commandData`); the model hears
        // why the call ended.
        .ended => |e| return if (view == .as_sent and e.too_large != null) .{
            .model_output = try tool_result.tooLargeText(arena, name, max_bytes, e.too_large.? == .restarted),
            .status = .too_large,
        } else try ended(arena, server, name, e, max_bytes, how, refused),
        .unknown_server => return null,
    };
    return try tool_result.extract(arena, .{
        .server_name = server,
        .tool_name = name,
        .response = response,
        .max_tool_result_bytes = max_bytes,
        .protocol = .modern,
        .view = view,
    });
}

/// A call that ended without an answer. `refused` is `Runtime.refusedLogin`, for a call the
/// server answered with a 401: the model hears that the server refused the login.
fn ended(arena: Allocator, server: []const u8, name: []const u8, e: @FieldType(runtime_mod.CallResult, "ended"), max_bytes: usize, how: SignIn, refused: ?[]const u8) !tool_mcp_runtime.CallResult {
    // A call fx stopped waiting for ends cancelled too, but the model hears
    // that it ran out of time rather than that someone cancelled it.
    if (e.outcome == .cancelled and !e.timed_out) return error.Cancelled;
    const why = switch (e.outcome) {
        .needs_auth => return .{
            .model_output = try tool_result_limits.prepareModelOutput(arena, name, try needsLoginText(arena, server, how, refused), max_bytes),
            .status = .tool_failure,
        },
        .lost => "the server went away",
        .auth_unavailable => "its login couldn't be renewed because the sign-in server didn't answer. The tool didn't run; try again shortly",
        .transport_failed, .http_failure => "the connection failed",
        .malformed => "the server's answer was malformed",
        .rounds_exceeded => "the server asked for input too many times",
        .unsupported_input => "the server asked for input fx can't give",
        .denied => "fx's permission refused it",
        else => @tagName(e.outcome),
    };
    // fx ended a call that ran out of time, so it says so and names the
    // setting that waits longer. A server the editor supplied has none.
    const text = if (e.timed_out) try fmt_rt.allocPrint(
        arena,
        "fx stopped waiting for MCP server '{s}': it did not answer within its operation timeout.{s}{s}",
        .{
            server,
            if (e.maybe_ran) " The tool may have run." else "",
            if (how == .editor) "" else " Raise operation_timeout_ms for this server in its MCP config if it needs longer.",
        },
    ) else try fmt_rt.allocPrint(arena, "MCP server '{s}' ended the call: {s}{s}.", .{
        server,
        e.why orelse why,
        if (e.maybe_ran) ". The tool may have run" else "",
    });
    return .{ .model_output = try tool_result_limits.prepareModelOutput(arena, name, text, max_bytes), .status = .protocol_failure };
}

/// `refused` is `Runtime.refusedLogin`: when the server refused the saved
/// login, the model hears that and the server's error.
fn needsLoginText(alloc: Allocator, server: []const u8, how: SignIn, refused: ?[]const u8) ![]u8 {
    const step = try signInStep(alloc, server, how);
    defer alloc.free(step);
    if (refused) |why| return fmt_rt.allocPrint(alloc, "MCP server '{s}' needs a login: {s} Ask the user to {s}, then try again.", .{ server, why, step });
    return fmt_rt.allocPrint(alloc, "MCP server '{s}' needs a login. Ask the user to {s}, then try again.", .{ server, step });
}

/// Where the user signs in: fx's shell takes `/mcp login`; `fx ask` and an
/// editor have no slash commands, so it's a terminal. A server the editor
/// supplied isn't in fx's config, so its credentials go in the editor's.
const SignIn = enum { shell, terminal, editor };

fn signIn(slash_commands: bool, source: mcp_contract.ConfigSource) SignIn {
    if (source == .acp) return .editor;
    return if (slash_commands) .shell else .terminal;
}

/// What the user does, as the rest of a sentence. Caller owns the text.
fn signInStep(alloc: Allocator, server: []const u8, how: SignIn) ![]u8 {
    return switch (how) {
        .shell => fmt_rt.allocPrint(alloc, "run /mcp login {s}", .{server}),
        .terminal => fmt_rt.allocPrint(alloc, "run fx mcp login {s} in a terminal", .{server}),
        .editor => fmt_rt.allocPrint(alloc, "add an Authorization header for {s} in the editor's MCP server settings", .{server}),
    };
}

/// The operations `wire` installs, for contexts whose `mcp_ctx` is a `Source`.
fn Operations(comptime Source: type) type {
    return struct {
        fn hasTool(raw: *anyopaque, name: []const u8, access: Access) bool {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return false;
            defer source.releaseCatalog(c);
            return c.hasTool(name, access);
        }

        fn accessChanged(raw: *anyopaque, access: Access) bool {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return false;
            defer source.releaseCatalog(c);
            return c.accessChanged(access);
        }

        fn validateTool(raw: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, access: Access) anyerror!tool_mcp_runtime.ValidationResult {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return .not_available;
            defer source.releaseCatalog(c);
            return c.validateTool(arena, name, arguments_json, access);
        }

        fn callTool(raw: *anyopaque, arena: Allocator, name: []const u8, arguments_json: []const u8, max_bytes: usize, options: tool_mcp_runtime.CallOptions) anyerror!?tool_mcp_runtime.CallResult {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return null;
            defer source.releaseCatalog(c);
            return c.callTool(arena, name, arguments_json, max_bytes, options);
        }

        fn searchTools(raw: *anyopaque, alloc: Allocator, request: tool_mcp_runtime.SearchRequest, rules: types.PermissionRuleSet, limits: context_limits.Values, access: Access, cancel: Cancel) anyerror!tool_mcp_runtime.SearchResult {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return .{ .model_output = try alloc.dupe(u8, tool_mcp_runtime.unavailable_search_output) };
            defer source.releaseCatalog(c);
            return c.searchTools(alloc, request, rules, limits, access, cancel);
        }

        fn toolSchema(raw: *anyopaque, alloc: Allocator, name: []const u8, rules: types.PermissionRuleSet, limits: context_limits.Values, access: Access, cancel: Cancel) anyerror!?tool_mcp_runtime.ToolSchemaResult {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return null;
            defer source.releaseCatalog(c);
            return c.toolSchema(alloc, name, rules, limits, access, cancel);
        }

        fn snapshotTool(raw: *anyopaque, alloc: Allocator, name: []const u8, known_binding: Binding, rules: types.PermissionRuleSet, limits: context_limits.Values, access: Access) anyerror!tool_mcp_runtime.DefinitionSnapshot {
            const source = sourceOf(raw);
            const c = source.acquireCatalog() orelse return .unavailable;
            defer source.releaseCatalog(c);
            return c.snapshotToolDefinition(alloc, name, known_binding, rules, limits, access);
        }

        fn sourceOf(raw: *anyopaque) *Source {
            return @ptrCast(@alignCast(raw));
        }
    };
}

const testing = std.testing;
const mcp_contract = @import("../mcp/mcp_contract.zig");

const RefusingSurface = struct {
    result: anyerror![]const u8,
    said: [4][256]u8 = undefined,
    said_len: [4]usize = @splat(0),
    count: usize = 0,

    fn callback(context: *anyopaque, _: Allocator, _: tool_mcp_runtime.InputOrigin, _: tool_mcp_runtime.InputRequired) anyerror![]const u8 {
        const self: *RefusingSurface = @ptrCast(@alignCast(context));
        return self.result;
    }

    fn declined(context: *anyopaque, text: []const u8) void {
        const self: *RefusingSurface = @ptrCast(@alignCast(context));
        if (self.count < self.said.len) {
            @memcpy(self.said[self.count][0..text.len], text);
            self.said_len[self.count] = text.len;
        }
        self.count += 1;
    }

    fn asking(self: *RefusingSurface, with_notice: bool) Asking {
        return .{
            .responder = .{ .context = self, .callback = callback, .declined_notice = if (with_notice) declined else null },
            .tool = "mcp_docs_echo",
            .cancel = null,
            .io = testing.io,
        };
    }
};
