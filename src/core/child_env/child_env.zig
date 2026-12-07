//! The variables fx gives a program that its agent starts.
//!
//! This file owns every such name and the value each program gets
//! (`RULES.md` R1.8). Each place that starts a program for the agent takes
//! the list from here: a command's environment map through `apply`, and an
//! interactive terminal's shell, which a helper process starts, through the
//! startup text that `shell_resolver.buildBootstrap` writes from `variables`.
//!
//! Outside code imports only this file, and this file imports only `std`
//! (`scripts/check-child-env-boundary.sh`).

const std = @import("std");

/// Where the agent that starts a program runs. Slices are borrowed.
pub const Identity = struct {
    /// The chat the person sees: the session at the top of the agent's tree,
    /// the one `fx --resume` takes. Null when it has none, as `fx ask
    /// --no-save` has none.
    session_id: ?[]const u8 = null,
    /// A subagent's names below the chat, joined by `/`, as `fx session
    /// <id>/<agent>` takes them: `reviewer`, or `reviewer/helper` for the
    /// subagent that `reviewer` started. Null for the agent at the top.
    agent: ?[]const u8 = null,
    /// The chat of the outer fx, when a command of another fx started this
    /// fx: the `session_id` that this fx itself started with. Null for an fx
    /// that no other fx started. Only the direct outer chat; never its names.
    parent_session_id: ?[]const u8 = null,
    /// The absolute path of the fx that runs the agent, so a program reaches
    /// the same build. Null when fx cannot name its own executable.
    executable: ?[]const u8 = null,

    pub fn eql(self: Identity, other: Identity) bool {
        return optionalEql(self.session_id, other.session_id) and
            optionalEql(self.agent, other.agent) and
            optionalEql(self.parent_session_id, other.parent_session_id) and
            optionalEql(self.executable, other.executable);
    }

    /// A copy whose slices `alloc` owns; `free` releases it.
    pub fn dupe(self: Identity, alloc: std.mem.Allocator) std.mem.Allocator.Error!Identity {
        const session_id = try dupeOptional(alloc, self.session_id);
        errdefer if (session_id) |id| alloc.free(id);
        const agent = try dupeOptional(alloc, self.agent);
        errdefer if (agent) |names| alloc.free(names);
        const parent_session_id = try dupeOptional(alloc, self.parent_session_id);
        errdefer if (parent_session_id) |id| alloc.free(id);
        return .{
            .session_id = session_id,
            .agent = agent,
            .parent_session_id = parent_session_id,
            .executable = try dupeOptional(alloc, self.executable),
        };
    }

    /// Frees a copy that `dupe` made with `alloc`.
    pub fn free(self: Identity, alloc: std.mem.Allocator) void {
        if (self.session_id) |id| alloc.free(id);
        if (self.agent) |names| alloc.free(names);
        if (self.parent_session_id) |id| alloc.free(id);
        if (self.executable) |path| alloc.free(path);
    }
};

/// One variable fx gives a program. A value replaces any value the program
/// would inherit from fx's own environment; a null value removes the
/// inherited one, so an outer fx's value never passes through.
pub const Variable = struct {
    name: []const u8,
    value: ?[]const u8,
};

/// The variable that holds `Identity.session_id`.
pub const session_id_name = "FX_SESSION_ID";
/// The variable that holds `Identity.agent`.
pub const agent_name = "FX_AGENT";
/// The variable that holds `Identity.parent_session_id`. fx never reads it.
pub const parent_session_id_name = "FX_PARENT_SESSION_ID";
/// The variable that holds `Identity.executable`. fx never reads it.
pub const executable_name = "FX_BIN";

/// Every variable a program of fx's agent gets, in the order a shell sets them.
/// The values borrow from `identity`.
pub fn variables(identity: Identity) [5]Variable {
    return .{
        // Tells a program that fx's agent started it. fx reads the same name to
        // tell its own agent from another one (`hooks_host/trust.zig` `refusedForAgent`).
        .{ .name = "AI_AGENT", .value = "fx" },
        .{ .name = session_id_name, .value = nonEmpty(identity.session_id) },
        .{ .name = agent_name, .value = nonEmpty(identity.agent) },
        .{ .name = parent_session_id_name, .value = nonEmpty(identity.parent_session_id) },
        .{ .name = executable_name, .value = nonEmpty(identity.executable) },
    };
}

/// The target `fx session` reads for `identity`: `<session>` for the agent at
/// the top, `<session>/<names>` for a subagent. Null when it names no session.
/// `error.InvalidSessionId` when the session id holds a `/`, which `fx
/// session` would read as the start of the names. The caller owns the result.
pub fn sessionTarget(alloc: std.mem.Allocator, identity: Identity) error{ OutOfMemory, InvalidSessionId }!?[]u8 {
    const session_id = nonEmpty(identity.session_id) orelse return null;
    if (std.mem.findScalar(u8, session_id, '/') != null) return error.InvalidSessionId;
    const agent = nonEmpty(identity.agent) orelse return try alloc.dupe(u8, session_id);
    return try std.mem.concat(alloc, u8, &.{ session_id, "/", agent });
}

/// Sets or removes every variable of `variables(identity)` in `environment`.
pub fn apply(environment: *std.process.Environ.Map, identity: Identity) std.mem.Allocator.Error!void {
    for (variables(identity)) |variable| {
        if (variable.value) |value| {
            try environment.put(variable.name, value);
        } else {
            _ = environment.swapRemove(variable.name);
        }
    }
}

/// An empty value names nothing.
fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}

fn dupeOptional(alloc: std.mem.Allocator, value: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (value) |text| try alloc.dupe(u8, text) else null;
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}
