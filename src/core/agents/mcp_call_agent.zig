//! The terminal app's side of an agent's `tx mcp call` capability
//! (`src/core/tooling/mcp_call_capability.zig`). A command's call can come at
//! any moment, on a bridge thread, but the agent's state belongs to the app's
//! thread, which can change or free it between turns, such as on a model
//! switch. So a bridge thread asks here for the tool context of one request,
//! and the app builds it on its own thread, in the request's memory, at its
//! next pass (`src/core/app/app_agent_runtime.zig` `serviceMcpCallBuilds`).
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");

const Allocator = std.mem.Allocator;

/// Wakes the app's loop from any thread, so a build waits for one pass of the
/// loop and not for its idle poll. Set once by the app.
var wake_loop: ?*const fn () void = null;

pub fn setWake(wake: *const fn () void) void {
    wake_loop = wake;
}

/// One request's tool context, built by the app's thread.
pub const Build = struct {
    /// The request's memory, where the app builds the context.
    arena: Allocator,
    /// What the app built, typed by its builder, or why it could not.
    result: ?*const anyopaque = null,
    failure: ?anyerror = null,
    done: bool = false,
    next: ?*Build = null,
};

pub const McpCallAgent = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    /// From `capability_mod.nextAgentId`, given on first use.
    id: u32 = 0,
    /// Builds the app has not taken yet, oldest first.
    pending: ?*Build = null,
    /// The agent ended: no build waits, and none starts.
    ended: bool = false,

    /// This agent's id in the bridge, the same for its whole life.
    pub fn agentId(self: *McpCallAgent) u32 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.id == 0) self.id = capability_mod.nextAgentId();
        return self.id;
    }

    /// On a bridge thread: queues `build` for the app's thread and waits until
    /// it is built, or until the agent ends.
    pub fn request(self: *McpCallAgent, build: *Build) error{AgentEnded}!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ended) return error.AgentEnded;
        build.next = null;
        if (self.pending) |first| {
            var last = first;
            while (last.next) |next| last = next;
            last.next = build;
        } else self.pending = build;
        if (wake_loop) |wake| wake();
        while (!build.done and !self.ended) self.changed.waitUncancelable(io, &self.mutex);
        if (!build.done) {
            self.removeLocked(build);
            return error.AgentEnded;
        }
    }

    /// Whether a build waits for the app's thread. The app visits a hidden
    /// agent with no other work for it, so its commands' calls never wait for
    /// the agent's next turn.
    pub fn hasPending(self: *McpCallAgent) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending != null;
    }

    /// On the app's thread: takes the builds that wait, oldest first. The app
    /// builds each, then calls `finish` on it.
    pub fn take(self: *McpCallAgent) ?*Build {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const first = self.pending orelse return null;
        self.pending = null;
        return first;
    }

    /// On the app's thread: hands `build` back to the bridge thread that waits
    /// for it. Its `next` is read first, since the waiter may free it.
    pub fn finish(self: *McpCallAgent, build: *Build) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        build.done = true;
        self.changed.broadcast(io);
    }

    /// At the agent's end, before its commands stop: every build that waits,
    /// and every later one, fails, so a request's check never waits on an app
    /// thread that is closing the agent.
    pub fn end(self: *McpCallAgent) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.ended = true;
        self.changed.broadcast(io);
    }

    fn removeLocked(self: *McpCallAgent, build: *Build) void {
        var link = &self.pending;
        while (link.*) |item| {
            if (item == build) {
                link.* = item.next;
                return;
            }
            link = &item.next;
        }
    }
};
