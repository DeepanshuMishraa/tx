//! The `tx mcp call` bridge: how a running session takes MCP tool calls from
//! the commands its shell runs, so a large result can go to a file instead of
//! into the model's context.
//!
//! `step` is the whole decision: given the bridge's state and one event, it
//! returns the next state and the effects to run. It performs no I/O and reads
//! no clock, randomness, environment, or global. The shell around it makes the
//! tokens, owns the socket and each client's connection, asks the permission
//! check, runs the MCP call, writes the reply, and feeds each result back as an
//! event. Request arguments and results never pass through here: the shell
//! keeps them by request id, and the core decides only what happens to them.
//!
//! `tests/tla/mcp_call/spec/McpCall.tla` models `step` action for action, and
//! `abstract` maps a state onto that model's variables. The laws below are the
//! model's properties; `tests/tla/mcp_call/design/DESIGN.md` lists where each
//! one is enforced.
//!
//! Outside its tests, this file imports only `std`, so the JSON-lines harness
//! in `tests/tla/drivers/mcp_call/` can build it on its own.
const std = @import("std");

/// The request protocol this build speaks. A client from another tx build may
/// speak another one, and is refused with a reason rather than misread.
pub const protocol_version: u32 = 1;

/// The requests a state can hold at once, in any stage: one for each
/// connection the bridge serves (`mcp_call_bridge.zig` `max_connections`).
pub const max_entries = 64;

/// How long a request whose permission check needs a person may wait for a
/// turn of its agent, when none can answer before one: an editor that shows
/// prompts only in a prompt turn, or a subagent whose parent answers in its turn.
pub const turn_wait_ms: u32 = 120_000;

/// Calls in flight at once, unless the shell asks for fewer. Each holds its
/// result in memory until its reply is written; an allowed request past it
/// waits in the queue (`Stage.queued`).
pub const default_capacity: u8 = 16;

/// The bridge's own registration and the shell calls it serves at once. The
/// bridge refuses a shell call past it (`mcp_call_bridge.zig` `register`).
pub const max_owners = 1 + 256;

/// A bearer secret the shell makes for one owner: 32 random bytes.
pub const Token = [32]u8;

/// Who a request acts for: the bridge's own registration, or a command.
pub const OwnerId = enum(u32) {
    main = 0,
    _,
};

/// The agent a command acts for, as the shell numbers its agents: its
/// permission check and its turns are that agent's.
pub const AgentId = enum(u32) {
    _,
};

/// A request's id, unique within one process. Ids are never reused, so an
/// answer that names one can never reach a later request.
pub const RequestId = enum(u64) {
    _,
};

pub const Stage = enum {
    /// The permission check is deciding.
    authorizing,
    /// The check needs a person, and none can answer until a turn of the
    /// request's agent starts. It holds no room.
    awaiting_turn,
    /// Allowed, it waits for one of `capacity` calls in flight, first in
    /// first out.
    queued,
    /// The MCP call is running.
    calling,
    /// The reply is being written.
    replying,
    /// A short answer is being written: a denial, or a refusal after a wait
    /// that ran out or an end that let the request go. It holds no result.
    answering,
    /// The client or its owner left while the check was deciding; the shell
    /// still owes its answer.
    abandoned_auth,
    /// The client or its owner left while the call ran; the shell still owes
    /// its end.
    abandoned_call,
};

/// `needs_turn`: the check needs a person, and none can answer until a turn
/// of the agent starts.
pub const Decision = enum { allow, deny, needs_turn };
pub const Delivery = enum { delivered, lost };

/// How an MCP call ended. A cancelled call ends `failed`. `busy`: the call
/// waited its full time for room on its MCP server, which already ran its
/// most calls, and never reached it.
pub const Outcome = enum { ok, tool_error, failed, busy };

/// `busy`: the request waited its full time for room, in the queue or on its
/// server. `ended`: its command or the bridge ended while it waited for room
/// or a turn. `no_turn`: its check needed a person, and no turn of its agent
/// came to ask one before its wait ran out.
pub const ReplyOutcome = enum { ok, tool_error, failed, denied, busy, ended, no_turn };

/// Why a request was not admitted, in the order the checks run.
pub const Refusal = enum { closed, unauthorized, unsupported_version, busy };

/// User data, or an answer about it, that the core discards.
pub const Drop = enum {
    /// An answer for a request that is gone or does not wait for it.
    stale,
    /// A call result whose client is gone.
    result_dropped,
    /// A reply the shell could not write.
    reply_lost,
};

pub const Owner = struct {
    id: OwnerId,
    token: Token,
    agent: AgentId,
};

pub const Entry = struct {
    id: RequestId,
    owner: OwnerId,
    stage: Stage,
};

pub const State = struct {
    open: bool = false,
    /// Calls in flight at once (`inFlight`).
    capacity: u8 = default_capacity,
    /// Requests held at once, in any stage. A request past it is refused
    /// `busy`. Fewer than `max_entries` only when the shell asks.
    entry_limit: u8 = max_entries,
    owners: [max_owners]?Owner = @splat(null),
    /// The id the next admitted request takes.
    next: u64 = 0,
    slots: [max_entries]?Entry = @splat(null),
    /// The agents with a turn running. An agent's turns outlive the bridge's
    /// runs, so only a new process clears it. A turn past its room is not
    /// recorded: its agent's requests that need a person wait for a later turn
    /// or their deadline.
    turning: [max_owners]?AgentId = @splat(null),

    /// The zero state of a process whose bridge runs `capacity` calls at once
    /// and holds `entry_limit` requests.
    pub fn init(capacity: u8, entry_limit: u8) State {
        std.debug.assert(capacity >= 1 and capacity <= entry_limit and entry_limit <= max_entries);
        return .{ .capacity = capacity, .entry_limit = entry_limit };
    }
};

pub const Event = union(enum) {
    /// The shell opened the bridge with its own token, acting for `agent`.
    started: struct { token: Token, agent: AgentId },
    /// The bridge stopped after its last command ended.
    stopped,
    /// A command started and got its own token; it acts for `agent`.
    owner_added: struct { owner: OwnerId, token: Token, agent: AgentId },
    /// A command ended.
    owner_removed: OwnerId,
    /// A turn of this agent started, so a person can answer its prompts.
    turn_started: AgentId,
    /// A turn of this agent ended.
    turn_ended: AgentId,
    /// A client sent one complete request line.
    request: struct { token: Token, version: u32 },
    /// The permission check answered. A withdrawn prompt answers `deny`.
    authorized: struct { id: RequestId, decision: Decision },
    call_finished: struct { id: RequestId, outcome: Outcome },
    reply_done: struct { id: RequestId, delivery: Delivery },
    /// The client's connection closed.
    client_gone: RequestId,
    /// A request waited its full time for room (the shell's deadline).
    queue_timeout: RequestId,
    /// A request waited its full time for a turn (the shell's deadline).
    turn_wait_timeout: RequestId,
};

pub const Work = struct {
    id: RequestId,
    owner: OwnerId,
};

pub const Effect = union(enum) {
    /// Answer the connection that sent this request, then close it.
    refuse: Refusal,
    /// Ask the permission check about this request's call, as its owner.
    authorize: Work,
    /// Run this request's MCP call, with its owner's access.
    call: Work,
    /// Take back this request's permission prompt.
    withdraw: RequestId,
    /// Cancel this request's running call.
    cancel: RequestId,
    /// Write this request's reply: its result for `ok` and `tool_error`.
    reply: struct { id: RequestId, outcome: ReplyOutcome },
    /// Record a drop with `debug_trace.logf`.
    log: struct { id: RequestId, drop: Drop },
};

/// At most one effect per request the state holds, on a stop, an owner's end,
/// or a turn's start.
pub const max_effects = max_entries;

pub const Output = struct {
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn effects(self: *const Output) []const Effect {
        return self.buffer[0..self.len];
    }

    fn push(self: *Output, effect: Effect) void {
        self.buffer[self.len] = effect;
        self.len += 1;
    }
};

pub fn step(state: *State, event: Event) Output {
    return switch (event) {
        .started => |started| onStarted(state, started.token, started.agent),
        .stopped => onStopped(state),
        .owner_added => |added| onOwnerAdded(state, added.owner, added.token, added.agent),
        .owner_removed => |owner| onOwnerRemoved(state, owner),
        .turn_started => |agent| onTurnStarted(state, agent),
        .turn_ended => |agent| onTurnEnded(state, agent),
        .request => |request| onRequest(state, request.token, request.version),
        .authorized => |answer| onAuthorized(state, answer.id, answer.decision),
        .call_finished => |finished| onCallFinished(state, finished.id, finished.outcome),
        .reply_done => |done| onReplyDone(state, done.id, done.delivery),
        .client_gone => |id| onClientGone(state, id),
        .queue_timeout => |id| onQueueTimeout(state, id),
        .turn_wait_timeout => |id| onTurnWaitTimeout(state, id),
    };
}

fn logged(id: RequestId, drop: Drop) Output {
    var out: Output = .{};
    out.push(.{ .log = .{ .id = id, .drop = drop } });
    return out;
}

fn onStarted(state: *State, token: Token, agent: AgentId) Output {
    if (state.open) return .{};
    state.open = true;
    state.owners = @splat(null);
    state.owners[0] = .{ .id = .main, .token = token, .agent = agent };
    return .{};
}

fn onStopped(state: *State) Output {
    if (!state.open) return .{};
    var out: Output = .{};
    state.open = false;
    state.owners = @splat(null);
    abandonWhere(state, &out, null);
    return out;
}

fn onOwnerAdded(state: *State, owner: OwnerId, token: Token, agent: AgentId) Output {
    if (!state.open or ownerSlot(state, owner) != null or ownerOf(state, token) != null) return .{};
    for (&state.owners) |*slot| {
        if (slot.* == null) {
            slot.* = .{ .id = owner, .token = token, .agent = agent };
            return .{};
        }
    }
    // The bridge refuses a shell call before the table fills. If it ever is
    // full, the owner is not added, so its requests are refused.
    return .{};
}

fn onOwnerRemoved(state: *State, owner: OwnerId) Output {
    if (owner == .main) return .{};
    const index = ownerSlot(state, owner) orelse return .{};
    var out: Output = .{};
    state.owners[index] = null;
    abandonWhere(state, &out, owner);
    return out;
}

/// A person can now answer the agent's prompts, so each of its requests that
/// waits for a turn is checked again, with the agent's rules as they are now.
fn onTurnStarted(state: *State, agent: AgentId) Output {
    var out: Output = .{};
    if (!agentTurning(state, agent)) {
        for (&state.turning) |*slot| {
            if (slot.* == null) {
                slot.* = agent;
                break;
            }
        }
    }
    for (&state.slots) |*slot| {
        const entry = &(slot.* orelse continue);
        if (entry.stage != .awaiting_turn or agentOf(state, entry.owner) != agent) continue;
        entry.stage = .authorizing;
        out.push(.{ .authorize = .{ .id = entry.id, .owner = entry.owner } });
    }
    return out;
}

fn onTurnEnded(state: *State, agent: AgentId) Output {
    for (&state.turning) |*slot| {
        if (slot.*) |turning| if (turning == agent) {
            slot.* = null;
        };
    }
    return .{};
}

fn agentTurning(state: *const State, agent: AgentId) bool {
    for (state.turning) |slot| {
        if (slot) |turning| if (turning == agent) return true;
    }
    return false;
}

/// The agent `owner` acts for, or null once it is gone.
fn agentOf(state: *const State, owner: OwnerId) ?AgentId {
    const index = ownerSlot(state, owner) orelse return null;
    return state.owners[index].?.agent;
}

/// Whether a request that started waiting for a turn `waited_ms` ago has
/// waited its full `limit_ms`.
pub fn turnWaitOver(waited_ms: i64, limit_ms: u32) bool {
    return waited_ms >= @as(i64, limit_ms);
}

/// The first check a request fails, if any.
fn refusal(state: *const State, owner: ?OwnerId, version: u32) ?Refusal {
    if (!state.open) return .closed;
    if (owner == null) return .unauthorized;
    if (version != protocol_version) return .unsupported_version;
    if (entryCount(state) >= state.entry_limit) return .busy;
    return null;
}

fn onRequest(state: *State, token: Token, version: u32) Output {
    const owner = ownerOf(state, token);
    var out: Output = .{};
    if (refusal(state, owner, version)) |reason| {
        out.push(.{ .refuse = reason });
        return out;
    }
    const id: RequestId = @fromBackingInt(state.next);
    state.next += 1;
    state.slots[freeSlot(state)] = .{ .id = id, .owner = owner.?, .stage = .authorizing };
    out.push(.{ .authorize = .{ .id = id, .owner = owner.? } });
    return out;
}

/// An allowed request joins the queue, and runs at once only when it is
/// first and a call fits. A check that needs a person waits for a turn of its
/// agent; when one already runs, it started after this check began, so the
/// check runs again at once (`tests/tla/mcp_call/spec/McpCall.tla` NoLostTurn).
fn onAuthorized(state: *State, id: RequestId, decision: Decision) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => switch (decision) {
            .allow => {
                entry.stage = .queued;
                promote(state, &out);
            },
            .deny => {
                entry.stage = .answering;
                out.push(.{ .reply = .{ .id = id, .outcome = .denied } });
            },
            .needs_turn => {
                const agent = agentOf(state, entry.owner);
                if (agent != null and agentTurning(state, agent.?)) {
                    out.push(.{ .authorize = .{ .id = id, .owner = entry.owner } });
                } else {
                    entry.stage = .awaiting_turn;
                }
            },
        },
        .abandoned_auth => state.slots[index] = null,
        .awaiting_turn, .queued, .calling, .replying, .answering, .abandoned_call => return logged(id, .stale),
    }
    return out;
}

fn onCallFinished(state: *State, id: RequestId, outcome: Outcome) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .calling => {
            const reply: ReplyOutcome = switch (outcome) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed => .failed,
                .busy => .busy,
            };
            state.slots[index].?.stage = .replying;
            out.push(.{ .reply = .{ .id = id, .outcome = reply } });
        },
        .abandoned_call => {
            state.slots[index] = null;
            if (outcome == .ok or outcome == .tool_error) out.push(.{ .log = .{ .id = id, .drop = .result_dropped } });
            promote(state, &out);
        },
        .authorizing, .awaiting_turn, .queued, .replying, .answering, .abandoned_auth => return logged(id, .stale),
    }
    return out;
}

fn onReplyDone(state: *State, id: RequestId, delivery: Delivery) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    switch (state.slots[index].?.stage) {
        .replying, .answering => {},
        else => return logged(id, .stale),
    }
    var out: Output = .{};
    state.slots[index] = null;
    if (delivery == .lost) out.push(.{ .log = .{ .id = id, .drop = .reply_lost } });
    promote(state, &out);
    return out;
}

/// A request that waits for room or for a turn ran nothing, so it just leaves.
fn onClientGone(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return .{};
    var out: Output = .{};
    switch (state.slots[index].?.stage) {
        .queued, .awaiting_turn => state.slots[index] = null,
        else => letGo(state, &out, index),
    }
    return out;
}

fn onQueueTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .queued) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .busy } });
    return out;
}

fn onTurnWaitTimeout(state: *State, id: RequestId) Output {
    const index = slotOf(state, id) orelse return logged(id, .stale);
    if (state.slots[index].?.stage != .awaiting_turn) return logged(id, .stale);
    var out: Output = .{};
    state.slots[index].?.stage = .answering;
    out.push(.{ .reply = .{ .id = id, .outcome = .no_turn } });
    return out;
}

/// Starts the queued requests that fit, lowest id first, so no request is
/// passed and no room idles while one waits (`tests/tla/mcp_call/spec/McpCall.tla`
/// FifoPromotion, WorkConserving).
fn promote(state: *State, out: *Output) void {
    while (inFlight(state) < state.capacity) {
        const index = firstQueued(state) orelse return;
        const entry = &state.slots[index].?;
        entry.stage = .calling;
        out.push(.{ .call = .{ .id = entry.id, .owner = entry.owner } });
    }
}

/// Calls whose results may be in memory: running, replying, or let go but
/// still running.
fn inFlight(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        const entry = slot.* orelse continue;
        switch (entry.stage) {
            .calling, .replying, .abandoned_call => count += 1,
            else => {},
        }
    }
    return count;
}

fn firstQueued(state: *const State) ?usize {
    var first: ?usize = null;
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (entry.stage != .queued) continue;
        if (first) |current| if (@backingInt(state.slots[current].?.id) < @backingInt(entry.id)) continue;
        first = index;
    }
    return first;
}

/// Lets go of the work in flight of `owner`'s requests, or of every request.
fn abandonWhere(state: *State, out: *Output, owner: ?OwnerId) void {
    for (&state.slots, 0..) |*slot, index| {
        const entry = slot.* orelse continue;
        if (owner) |only| if (entry.owner != only) continue;
        letGo(state, out, index);
    }
}

/// A waiting prompt is withdrawn and a running call cancelled. The request
/// keeps its entry until the shell reports that its work ended. A request
/// that waits for room or a turn ran nothing, and its client hears that it ended.
fn letGo(state: *State, out: *Output, index: usize) void {
    const entry = &state.slots[index].?;
    switch (entry.stage) {
        .authorizing => {
            entry.stage = .abandoned_auth;
            out.push(.{ .withdraw = entry.id });
        },
        .calling => {
            entry.stage = .abandoned_call;
            out.push(.{ .cancel = entry.id });
        },
        .queued, .awaiting_turn => {
            entry.stage = .answering;
            out.push(.{ .reply = .{ .id = entry.id, .outcome = .ended } });
        },
        .replying, .answering, .abandoned_auth, .abandoned_call => {},
    }
}

/// The owner whose token this is. Every registered token is compared in
/// constant time, so the time taken says nothing about which one matched.
pub fn ownerOf(state: *const State, token: Token) ?OwnerId {
    var found: ?OwnerId = null;
    for (&state.owners) |*slot| {
        const owner = slot.* orelse continue;
        if (std.crypto.timing_safe.eql(Token, owner.token, token)) found = owner.id;
    }
    return found;
}

fn ownerSlot(state: *const State, owner: OwnerId) ?usize {
    for (&state.owners, 0..) |*slot, index| {
        if (slot.*) |registered| if (registered.id == owner) return index;
    }
    return null;
}

fn slotOf(state: *const State, id: RequestId) ?usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.*) |entry| if (entry.id == id) return index;
    }
    return null;
}

/// Request `id`'s stage, or null once the state no longer holds it.
pub fn stageOf(state: *const State, id: RequestId) ?Stage {
    const index = slotOf(state, id) orelse return null;
    return state.slots[index].?.stage;
}

fn entryCount(state: *const State) usize {
    var count: usize = 0;
    for (&state.slots) |*slot| {
        if (slot.* != null) count += 1;
    }
    return count;
}

/// A free slot; the caller has checked `entryCount(state) < state.entry_limit`.
fn freeSlot(state: *const State) usize {
    for (&state.slots, 0..) |*slot, index| {
        if (slot.* == null) return index;
    }
    unreachable;
}

/// The state as the model's variables: `open`, `next`, the registrations by
/// owner, the agents with a turn running, and the entries by id.
pub const Abstract = struct {
    open: bool,
    next: u64,
    owners_buffer: [max_owners]Owner = undefined,
    owners_len: usize = 0,
    turning_buffer: [max_owners]AgentId = undefined,
    turning_len: usize = 0,
    entries_buffer: [max_entries]Entry = undefined,
    entries_len: usize = 0,

    pub fn owners(self: *const Abstract) []const Owner {
        return self.owners_buffer[0..self.owners_len];
    }

    pub fn turning(self: *const Abstract) []const AgentId {
        return self.turning_buffer[0..self.turning_len];
    }

    pub fn entries(self: *const Abstract) []const Entry {
        return self.entries_buffer[0..self.entries_len];
    }
};

pub fn abstract(state: *const State) Abstract {
    var result: Abstract = .{ .open = state.open, .next = state.next };
    for (state.owners) |slot| {
        const owner = slot orelse continue;
        result.owners_buffer[result.owners_len] = owner;
        result.owners_len += 1;
    }
    for (state.turning) |slot| {
        const agent = slot orelse continue;
        result.turning_buffer[result.turning_len] = agent;
        result.turning_len += 1;
    }
    for (state.slots) |slot| {
        const entry = slot orelse continue;
        result.entries_buffer[result.entries_len] = entry;
        result.entries_len += 1;
    }
    std.mem.sort(Owner, result.owners_buffer[0..result.owners_len], {}, ownerBefore);
    std.mem.sort(AgentId, result.turning_buffer[0..result.turning_len], {}, agentBefore);
    std.mem.sort(Entry, result.entries_buffer[0..result.entries_len], {}, entryBefore);
    return result;
}

fn ownerBefore(_: void, a: Owner, b: Owner) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

fn agentBefore(_: void, a: AgentId, b: AgentId) bool {
    return @backingInt(a) < @backingInt(b);
}

fn entryBefore(_: void, a: Entry, b: Entry) bool {
    return @backingInt(a.id) < @backingInt(b.id);
}

// Tests. The model checks every law over its whole state space, and the
// drivers check this code against it; these pin the laws a reader looks for
// here first, and run seeded random sequences under the same bounds.
