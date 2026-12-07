//! The MCP owner's routing: clients share servers, and this decides what goes
//! where (D: `tests/tla/mcp_host/SharedServers.tla`). One `step` takes the
//! route table and one event and returns the effects to run: it performs no
//! I/O, reads no clock, and allocates nothing. `owner.zig` owns the socket,
//! the clients' writer queues, and the engine, and feeds every result back as
//! an event.
//!
//! Rules, from the model:
//! - A session registers for a share key; the first registration adds that
//!   key's server to the owner's engine.
//! - `phase`, `tools`, `status`, and `stopped_idle` go to every client
//!   registered for the key (`broadcast`).
//! - A 2026 input request names its call, so it goes to that call's client.
//! - A 2025 question names no call: it goes to the only client with calls in
//!   flight on the key. When two or more clients have calls there, or that one
//!   client cannot show that kind of question, the owner declines it.
//! - A call's outcome and progress go only to its caller.
//! - A client that leaves has each of its calls cancelled in the engine, and
//!   nothing of another client's is touched. Later events for its calls are
//!   dropped and logged.
//!
//! Engine handles exist only after the shell calls `Engine.call`, so a call is
//! pending between the `call` effect and its `issued` event: a cancel or
//! respond that arrives sooner waits for the handle, and `issue_failed` ends
//! the call as a transport failure.
const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const share_key = @import("share_key.zig");
const wire = @import("owner_wire.zig");

const engine = mcp.engine;

/// One socket, numbered by the shell and never reused.
pub const ClientId = enum(u32) { _ };

/// One call, numbered once and never reused, so a late answer can never reach
/// a later call.
pub const CallId = enum(u32) { _ };

pub const max_clients = 256;
pub const max_keys = 256;
pub const max_calls = 1024;
/// Calls one client may hold at once; the engine itself holds 24 per server.
pub const max_calls_per_client = 24;
/// Keys one client may register for.
pub const max_keys_per_client = 32;
/// 2025 questions the owner holds at once. Each names no call, so the owner
/// remembers which client it showed it to.
pub const max_questions = 64;
/// The effects one step can produce: a leaving client cancels at most its own
/// calls, answers the questions it holds, and disconnects the keys it alone
/// was registered for.
pub const max_effects = max_calls_per_client + max_questions + max_keys_per_client + 8;

pub const Key = share_key.Key;

pub const Client = struct {
    id: ClientId,
    ask_form: bool,
    ask_url: bool,
};

pub const Slot = struct {
    key: Key,
    clients: std.bit_set.Static(max_clients) = .empty,
};

pub const Call = struct {
    id: CallId,
    /// Null once its client left; its handle is still cancelled.
    client: ?ClientId,
    client_call: u32,
    key: Key,
    handle: ?engine.Handle = null,
    /// A cancel arrived before the handle did.
    cancel_held: bool = false,
};

/// A 2025 question, which names no call: the owner remembers which client it
/// showed it to, so only that client's answer reaches the server.
pub const Question = struct {
    key: Key,
    slot: u8,
    n: u32,
    client: ClientId,
};

pub const State = struct {
    clients: [max_clients]?Client = @splat(null),
    slots: [max_keys]?Slot = @splat(null),
    calls: [max_calls]?Call = @splat(null),
    questions: [max_questions]?Question = @splat(null),
    next_call: u32 = 1,

    /// Initializes `state` in place without materializing a 90 KiB struct literal.
    pub fn init(state: *State) void {
        for (&state.clients) |*slot| slot.* = null;
        for (&state.slots) |*slot| slot.* = null;
        for (&state.calls) |*slot| slot.* = null;
        for (&state.questions) |*slot| slot.* = null;
        state.next_call = 1;
    }

    pub fn clientOf(state: *const State, id: ClientId) ?*const Client {
        const index = @backingInt(id);
        if (index == 0 or index > max_clients) return null;
        if (state.clients[index - 1]) |*client| return client;
        return null;
    }
};

pub const QuestionKind = enum { form, url };

pub const Registered = struct { client: ClientId, key: Key, ask_form: bool, ask_url: bool };
pub const CallRequest = struct { client: ClientId, id: u32, key: Key, tool: []const u8 = "", arguments: ?[]const u8 = null };
pub const AnswerRequest = struct { client: ClientId, key: Key, slot: u8, n: u32, action: mcp.elicitation.Action, content: ?[]const u8 = null };
pub const Issued = struct { call: CallId, handle: engine.Handle };
pub const IssueFailed = struct { call: CallId };
pub const EngineCalled = struct { handle: engine.Handle, outcome: engine.Outcome, maybe_ran: bool, timed_out: bool, oversized: bool, answer: ?[]const u8 = null, refused_bytes: u32 = 0, refused_body: bool = false, lost_why: ?mcp.server.LostWhy = null };
pub const EngineProgress = struct { handle: engine.Handle, progress: f64, total: ?f64, message: ?[]const u8 };
pub const EngineInput = struct { handle: engine.Handle, requests: []const u8 };
pub const EngineQuestion = struct { key: Key, slot: u8, n: u32, kind: QuestionKind, params: []const u8, version: ?[]const u8, required: bool = false };

pub const Event = union(enum) {
    /// The shell numbered a new connection.
    hello: ClientId,
    /// That client needs this key's server; the flags say which questions it
    /// can show.
    registered: Registered,
    /// The client stops using this key's server.
    unregister: struct { client: ClientId, key: Key },
    /// The connection closed.
    gone: ClientId,
    /// The session said goodbye, then closes. Its keys disconnect at once.
    bye: ClientId,
    need: struct { client: ClientId, key: Key },
    call: CallRequest,
    cancel: struct { client: ClientId, id: u32 },
    respond: struct { client: ClientId, id: u32, values: []const u8 = "" },
    /// A 2025 question's answer, by its slot and number.
    answer: AnswerRequest,
    /// The shell called `Engine.call` and got the handle.
    issued: Issued,
    /// `Engine.call` failed.
    issue_failed: IssueFailed,
    engine_phase: struct { key: Key, phase: engine.Phase },
    engine_tools: struct { key: Key, ok: bool, fresh: bool, needs_auth: bool },
    engine_called: EngineCalled,
    engine_progress: EngineProgress,
    /// The call's 2026 input requests, as JSON text that lives until the
    /// effects run.
    engine_input: EngineInput,
    /// A 2025 question, whose params live until the effects run.
    engine_question: EngineQuestion,
    engine_stopped_idle: struct { key: Key },
    engine_status: struct { key: Key },
    /// The server completed, or withdrew, the 2025 question in `slot`.
    engine_elicitation_complete: struct { key: Key, slot: u8 },
    engine_elicitation_withdrawn: struct { key: Key, slot: u8 },
};

/// What every client registered for a key hears.
pub const Broadcast = union(enum) {
    phase: engine.Phase,
    tools: struct { ok: bool, fresh: bool, needs_auth: bool },
    status,
    stopped_idle,
    elicitation_complete: u8,
    elicit_withdrawn: u8,
};

/// Why a client's request was refused, so its session can fall back. The wire
/// message carries the same names, so the owner sends one without a mapping
/// table to keep in step.
pub const Refuse = wire.Refused;

/// User state the core drops.
pub const Drop = enum {
    /// A cancel arrived before the engine had the call; it is held until then.
    cancel_held,
    /// A cancel or respond for a call that already ended.
    late,
    /// An engine event for a call whose client is gone.
    orphaned_call,
    /// An answer from a client that is not registered for the key.
    answer_unregistered,
    /// A 2025 question with no single caller that can show it.
    question_declined,
    /// A second hello for a client id that is in use.
    client_twice,
    /// An answer from a client the question was not shown to.
    answer_other,
    /// An answer for a question the owner does not hold.
    answer_unknown,
    /// A connection that was never numbered.
    unknown_client,
    /// An unregister for a key the client is not registered for.
    unregister_unregistered,
};

pub const Effect = union(enum) {
    send: struct { to: ClientId, message: wire.OwnerMessage },
    broadcast: struct { key: Key, what: Broadcast },
    /// One request refused, so its session falls back for that server or call
    /// alone. `key` names the server it was about when it named one, and
    /// `call` the session's call id when it was a call.
    refuse: struct { to: ClientId, reason: Refuse, key: ?Key = null, call: ?u32 = null },
    /// The shell adds this key's server to the engine.
    register_slot: struct { key: Key },
    /// The last client registered for the key left: the shell disconnects it,
    /// so its server stops now instead of outliving its last session.
    disconnect: struct { key: Key },
    need: struct { key: Key },
    /// The shell calls `Engine.call` and reports `issued` or `issue_failed`.
    call: struct { call: CallId, key: Key, tool: []const u8 = "", arguments: ?[]const u8 = null },
    cancel: struct { handle: engine.Handle },
    respond: struct { handle: engine.Handle, values: []const u8 = "" },
    answer: struct { key: Key, slot: u8, n: u32, action: mcp.elicitation.Action, content: ?[]const u8 = null },
    log: struct { what: Drop, client: ?ClientId = null, key: ?Key = null },
};

pub const Output = struct {
    buffer: [max_effects]Effect = undefined,
    len: usize = 0,

    pub fn reset(out: *Output) void {
        out.len = 0;
    }

    pub fn effects(out: *const Output) []const Effect {
        return out.buffer[0..out.len];
    }

    fn push(out: *Output, effect: Effect) void {
        std.debug.assert(out.len < out.buffer.len);
        out.buffer[out.len] = effect;
        out.len += 1;
    }
};

pub fn step(state: *State, event: Event, out: *Output) void {
    switch (event) {
        .hello => |client| onHello(state, client, out),
        .registered => |added| onRegistered(state, added, out),
        .unregister => |left| onUnregister(state, left.client, left.key, out),
        .gone => |client| onGone(state, client, out),
        .bye => |client| onGone(state, client, out),
        .need => |need| onNeed(state, need.client, need.key, out),
        .call => |call| onCall(state, call, out),
        .cancel => |cancel| onCancel(state, cancel.client, cancel.id, out),
        .respond => |respond| onRespond(state, respond.client, respond.id, respond.values, out),
        .answer => |answer| onAnswer(state, answer, out),
        .issued => |issued| onIssued(state, issued.call, issued.handle, out),
        .issue_failed => |failed| onIssueFailed(state, failed.call, out),
        .engine_phase => |phase| out.push(.{ .broadcast = .{ .key = phase.key, .what = .{ .phase = phase.phase } } }),
        .engine_tools => |tools| out.push(.{ .broadcast = .{ .key = tools.key, .what = .{ .tools = .{ .ok = tools.ok, .fresh = tools.fresh, .needs_auth = tools.needs_auth } } } }),
        .engine_status => |status| out.push(.{ .broadcast = .{ .key = status.key, .what = .status } }),
        .engine_stopped_idle => |stopped| out.push(.{ .broadcast = .{ .key = stopped.key, .what = .stopped_idle } }),
        .engine_called => |called| onEngineCalled(state, called, out),
        .engine_progress => |progress| onEngineProgress(state, progress, out),
        .engine_input => |input| onEngineInput(state, input, out),
        .engine_question => |question| onEngineQuestion(state, question, out),
        .engine_elicitation_complete => |done| {
            clearQuestion(state, done.key, done.slot);
            out.push(.{ .broadcast = .{ .key = done.key, .what = .{ .elicitation_complete = done.slot } } });
        },
        .engine_elicitation_withdrawn => |gone| {
            clearQuestion(state, gone.key, gone.slot);
            out.push(.{ .broadcast = .{ .key = gone.key, .what = .{ .elicit_withdrawn = gone.slot } } });
        },
    }
}

fn onHello(state: *State, id: ClientId, out: *Output) void {
    const index = @backingInt(id);
    if (index == 0 or index > max_clients) return out.push(.{ .log = .{ .what = .unknown_client } });
    if (state.clients[index - 1] != null) return out.push(.{ .log = .{ .what = .client_twice, .client = id } });
    state.clients[index - 1] = .{ .id = id, .ask_form = false, .ask_url = false };
}

fn onRegistered(state: *State, added: Registered, out: *Output) void {
    _ = clientOrRefuse(state, added.client, out) orelse return;
    if (registered(state, added.client, added.key)) return;
    const fresh = slotFor(state, added.key) == null;
    if (keysOf(state, added.client) >= max_keys_per_client) {
        return out.push(.{ .refuse = .{ .to = added.client, .reason = .too_many_keys, .key = added.key } });
    }
    if (fresh and freeSlots(state) == 0) return out.push(.{ .refuse = .{ .to = added.client, .reason = .too_many_keys, .key = added.key } });
    const slot = ensureSlot(state, added.key).?;
    slot.clients.set(@backingInt(added.client) - 1);
    const stored = &state.clients[@backingInt(added.client) - 1].?;
    stored.ask_form = stored.ask_form or added.ask_form;
    stored.ask_url = stored.ask_url or added.ask_url;
    if (fresh) {
        out.push(.{ .register_slot = .{ .key = added.key } });
    } else {
        // The owner already runs this server: the joining session hears where
        // it is, since no phase or status change may come for a while.
        out.push(.{ .broadcast = .{ .key = added.key, .what = .status } });
    }
}

fn onGone(state: *State, id: ClientId, out: *Output) void {
    const index = @backingInt(id);
    if (index == 0 or index > max_clients) return out.push(.{ .log = .{ .what = .unknown_client } });
    if (state.clients[index - 1] == null) return; // already gone: bye, then the socket closed
    state.clients[index - 1] = null;
    // A question it holds can never be answered now: decline it, so the
    // server does not wait.
    for (&state.questions) |*maybe| {
        const question = if (maybe.*) |*value| value else continue;
        if (question.client != id) continue;
        out.push(.{ .answer = .{ .key = question.key, .slot = question.slot, .n = question.n, .action = .cancel } });
        maybe.* = null;
    }
    // Its calls end; another client's calls are untouched.
    var cancelled: usize = 0;
    for (&state.calls) |*maybe| {
        const call = if (maybe.*) |*value| value else continue;
        const owner = call.client orelse continue;
        if (owner != id) continue;
        call.client = null;
        if (call.handle) |handle| {
            out.push(.{ .cancel = .{ .handle = handle } });
            cancelled += 1;
        } else {
            // The shell will report the handle; the cancel goes then.
            call.cancel_held = true;
        }
    }
    // A key it alone was registered for stops its server now, so no server
    // outlives its last session, and its slot is freed so a long-lived owner
    // keeps serving new keys: the key's next registration is a fresh one.
    for (&state.slots) |*maybe| {
        const slot = if (maybe.*) |*value| value else continue;
        if (!slot.clients.isSet(index - 1)) continue;
        const key = slot.key;
        slot.clients.unset(index - 1);
        if (slot.clients.count() == 0) {
            maybe.* = null;
            out.push(.{ .disconnect = .{ .key = key } });
        }
    }
    if (cancelled > 0) out.push(.{ .log = .{ .what = .orphaned_call, .client = id } });
}

/// One client stops using one key: it leaves that key's slot, its calls on
/// that key end as cancelled, and the key's server stops once no client is
/// left. Its calls and questions on other keys are untouched.
fn onUnregister(state: *State, id: ClientId, key: Key, out: *Output) void {
    const index = @backingInt(id);
    if (index == 0 or index > max_clients or state.clients[index - 1] == null) return out.push(.{ .log = .{ .what = .unknown_client } });
    const slot = slotForMut(state, key) orelse return out.push(.{ .log = .{ .what = .unregister_unregistered, .client = id, .key = key } });
    if (!slot.clients.isSet(index - 1)) return out.push(.{ .log = .{ .what = .unregister_unregistered, .client = id, .key = key } });
    // A question routed to it on this key can never be answered now.
    for (&state.questions) |*maybe| {
        const question = if (maybe.*) |*value| value else continue;
        if (question.client != id or !std.mem.eql(u8, &question.key, &key)) continue;
        out.push(.{ .answer = .{ .key = question.key, .slot = question.slot, .n = question.n, .action = .cancel } });
        maybe.* = null;
    }
    // Its calls on this key end; another client's calls, and its own on other
    // keys, are untouched.
    var cancelled: usize = 0;
    for (&state.calls) |*maybe| {
        const call = if (maybe.*) |*value| value else continue;
        const owner = call.client orelse continue;
        if (owner != id or !std.mem.eql(u8, &call.key, &key)) continue;
        call.client = null;
        if (call.handle) |handle| {
            out.push(.{ .cancel = .{ .handle = handle } });
            cancelled += 1;
        } else {
            // The shell will report the handle; the cancel goes then.
            call.cancel_held = true;
        }
    }
    slot.clients.unset(index - 1);
    // No session left on the key: its server stops now, and its slot is freed
    // so the key's next registration is a fresh one.
    if (slot.clients.count() == 0) {
        _ = freeSlotIfEmpty(state, key);
        out.push(.{ .disconnect = .{ .key = key } });
    }
    if (cancelled > 0) out.push(.{ .log = .{ .what = .orphaned_call, .client = id } });
}

fn onNeed(state: *State, client: ClientId, key: Key, out: *Output) void {
    if (!registered(state, client, key)) return out.push(.{ .refuse = .{ .to = client, .reason = .not_registered, .key = key } });
    out.push(.{ .need = .{ .key = key } });
}

fn onCall(state: *State, request: CallRequest, out: *Output) void {
    _ = clientOrRefuse(state, request.client, out) orelse return;
    if (!registered(state, request.client, request.key)) return out.push(.{ .refuse = .{ .to = request.client, .reason = .not_registered, .key = request.key, .call = request.id } });
    if (heldBy(state, request.client) >= max_calls_per_client) {
        return out.push(.{ .refuse = .{ .to = request.client, .reason = .too_many_calls, .key = request.key, .call = request.id } });
    }
    const index = freeCall(state) orelse return out.push(.{ .refuse = .{ .to = request.client, .reason = .too_many_calls, .key = request.key, .call = request.id } });
    const id: CallId = @fromBackingInt(state.next_call);
    state.next_call += 1;
    state.calls[index] = .{ .id = id, .client = request.client, .client_call = request.id, .key = request.key };
    out.push(.{ .call = .{ .call = id, .key = request.key, .tool = request.tool, .arguments = request.arguments } });
}

fn onCancel(state: *State, client: ClientId, id: u32, out: *Output) void {
    const call = callFor(state, client, id) orelse return out.push(.{ .log = .{ .what = .late, .client = client } });
    if (call.handle) |handle| return out.push(.{ .cancel = .{ .handle = handle } });
    call.cancel_held = true;
    out.push(.{ .log = .{ .what = .cancel_held, .client = client } });
}

fn onRespond(state: *State, client: ClientId, id: u32, values: []const u8, out: *Output) void {
    const call = callFor(state, client, id) orelse return out.push(.{ .log = .{ .what = .late, .client = client } });
    const handle = call.handle orelse return out.push(.{ .log = .{ .what = .cancel_held, .client = client } });
    out.push(.{ .respond = .{ .handle = handle, .values = values } });
}

fn onAnswer(state: *State, answer: AnswerRequest, out: *Output) void {
    if (!registered(state, answer.client, answer.key)) {
        return out.push(.{ .log = .{ .what = .answer_unregistered, .client = answer.client, .key = answer.key } });
    }
    const index = questionIndex(state, answer.key, answer.slot, answer.n) orelse {
        return out.push(.{ .log = .{ .what = .answer_unknown, .client = answer.client, .key = answer.key } });
    };
    if (state.questions[index].?.client != answer.client) {
        return out.push(.{ .log = .{ .what = .answer_other, .client = answer.client, .key = answer.key } });
    }
    state.questions[index] = null;
    out.push(.{ .answer = .{ .key = answer.key, .slot = answer.slot, .n = answer.n, .action = answer.action, .content = answer.content } });
}

fn onIssued(state: *State, id: CallId, handle: engine.Handle, out: *Output) void {
    const call = callById(state, id) orelse return out.push(.{ .log = .{ .what = .late } });
    if (call.handle != null) return out.push(.{ .log = .{ .what = .late, .client = call.client } });
    call.handle = handle;
    if (call.cancel_held) out.push(.{ .cancel = .{ .handle = handle } });
}

fn onIssueFailed(state: *State, id: CallId, out: *Output) void {
    const call = callById(state, id) orelse return out.push(.{ .log = .{ .what = .late } });
    if (call.client) |client| out.push(.{ .send = .{ .to = client, .message = .{ .called = .{
        .id = call.client_call,
        .outcome = .transport_failed,
        .maybe_ran = false,
        .timed_out = false,
    } } } });
    endCall(state, call);
}

fn onEngineCalled(state: *State, called: EngineCalled, out: *Output) void {
    const call = callByHandle(state, called.handle) orelse return out.push(.{ .log = .{ .what = .orphaned_call } });
    if (call.client) |client| out.push(.{
        .send = .{
            .to = client,
            .message = .{
                .called = .{
                    .id = call.client_call,
                    .outcome = called.outcome,
                    .maybe_ran = called.maybe_ran,
                    .timed_out = called.timed_out,
                    .oversized = called.oversized,
                    .answer = called.answer,
                    .refused_bytes = called.refused_bytes,
                    .refused_body = called.refused_body,
                    // Why the engine lost it, when it did: the session logs the same
                    // reason for a shared call as for one it ran itself.
                    .lost_why = called.lost_why,
                },
            },
        },
    }) else out.push(.{ .log = .{ .what = .orphaned_call } });
    endCall(state, call);
}

fn onEngineProgress(state: *State, progress: EngineProgress, out: *Output) void {
    const call = callByHandle(state, progress.handle) orelse return out.push(.{ .log = .{ .what = .orphaned_call } });
    const client = call.client orelse return out.push(.{ .log = .{ .what = .orphaned_call } });
    out.push(.{ .send = .{ .to = client, .message = .{ .progress = .{
        .id = call.client_call,
        .progress = progress.progress,
        .total = progress.total,
        .message = progress.message,
    } } } });
}

fn onEngineInput(state: *State, input: EngineInput, out: *Output) void {
    const call = callByHandle(state, input.handle) orelse return out.push(.{ .log = .{ .what = .orphaned_call } });
    const client = call.client orelse return out.push(.{ .log = .{ .what = .orphaned_call } });
    out.push(.{ .send = .{ .to = client, .message = .{ .input = .{ .id = call.client_call, .requests = input.requests } } } });
}

fn onEngineQuestion(state: *State, question: EngineQuestion, out: *Output) void {
    const caller = singleCaller(state, question.key, question.kind) orelse {
        out.push(.{ .log = .{ .what = .question_declined, .key = question.key } });
        return out.push(.{ .answer = .{ .key = question.key, .slot = question.slot, .n = question.n, .action = .cancel } });
    };
    const held = freeQuestion(state) orelse {
        // Nobody's answer could be told apart with more questions than this
        // holds, so the server is told to cancel rather than wait.
        out.push(.{ .log = .{ .what = .question_declined, .key = question.key } });
        return out.push(.{ .answer = .{ .key = question.key, .slot = question.slot, .n = question.n, .action = .cancel } });
    };
    state.questions[held] = .{ .key = question.key, .slot = question.slot, .n = question.n, .client = caller };
    out.push(.{
        .send = .{
            .to = caller,
            .message = .{
                .question = .{
                    .key = question.key,
                    .slot = question.slot,
                    .n = question.n,
                    .params = question.params,
                    .version = question.version,
                    // A required question is one its call's -32042 answer listed: the
                    // session shows it with that call and answers it when the user
                    // chooses, as the session's own engine does.
                    .required = question.required,
                },
            },
        },
    });
}

/// The server completed or withdrew the question in `slot`: nothing is left
/// to answer, so its record goes, whoever held it.
fn clearQuestion(state: *State, key: Key, slot: u8) void {
    for (&state.questions) |*maybe| {
        const question = if (maybe.*) |*value| value else continue;
        if (question.slot != slot or !std.mem.eql(u8, &question.key, &key)) continue;
        maybe.* = null;
    }
}

fn questionIndex(state: *const State, key: Key, slot: u8, n: u32) ?usize {
    for (state.questions, 0..) |maybe, index| {
        const question = maybe orelse continue;
        if (question.slot != slot or question.n != n) continue;
        if (!std.mem.eql(u8, &question.key, &key)) continue;
        return index;
    }
    return null;
}

fn freeQuestion(state: *const State) ?usize {
    for (state.questions, 0..) |maybe, index| if (maybe == null) return index;
    return null;
}

fn keysOf(state: *const State, client: ClientId) usize {
    var count: usize = 0;
    for (state.slots) |maybe| {
        const slot = maybe orelse continue;
        if (slot.clients.isSet(@backingInt(client) - 1)) count += 1;
    }
    return count;
}

/// The one client with a call in flight on the key that can show this kind of
/// question, or null when there is none or more than one.
fn singleCaller(state: *const State, key: Key, kind: QuestionKind) ?ClientId {
    var found: ?ClientId = null;
    for (state.calls) |maybe| {
        const call = maybe orelse continue;
        if (!std.mem.eql(u8, &call.key, &key)) continue;
        if (call.handle == null) continue;
        const client = call.client orelse continue;
        if (found != null and found.? != client) return null;
        found = client;
    }
    const client = found orelse return null;
    const stored = state.clientOf(client) orelse return null;
    const can_ask = switch (kind) {
        .form => stored.ask_form,
        .url => stored.ask_url,
    };
    return if (can_ask) client else null;
}

fn endCall(state: *State, call: *Call) void {
    for (state.calls, 0..) |maybe, index| {
        const stored = maybe orelse continue;
        if (stored.id == call.id) {
            state.calls[index] = null;
            return;
        }
    }
}

fn clientOrRefuse(state: *State, id: ClientId, out: *Output) ?ClientId {
    const index = @backingInt(id);
    if (index == 0 or index > max_clients or state.clients[index - 1] == null) {
        out.push(.{ .refuse = .{ .to = id, .reason = .unknown_client } });
        return null;
    }
    return id;
}

fn registered(state: *const State, client: ClientId, key: Key) bool {
    const slot = slotFor(state, key) orelse return false;
    return slot.clients.isSet(@backingInt(client) - 1);
}

fn slotFor(state: *const State, key: Key) ?*const Slot {
    for (&state.slots) |*maybe| {
        const slot = if (maybe.*) |*value| value else continue;
        if (std.mem.eql(u8, &slot.key, &key)) return slot;
    }
    return null;
}

fn slotForMut(state: *State, key: Key) ?*Slot {
    for (&state.slots) |*maybe| {
        const slot = if (maybe.*) |*value| value else continue;
        if (std.mem.eql(u8, &slot.key, &key)) return slot;
    }
    return null;
}

/// Frees the key's slot once no client is left on it, so a long-lived owner
/// keeps serving new keys. True when it freed one.
fn freeSlotIfEmpty(state: *State, key: Key) bool {
    for (&state.slots) |*maybe| {
        const slot = if (maybe.*) |*value| value else continue;
        if (!std.mem.eql(u8, &slot.key, &key)) continue;
        if (slot.clients.count() != 0) return false;
        maybe.* = null;
        return true;
    }
    return false;
}

fn ensureSlot(state: *State, key: Key) ?*Slot {
    if (slotForMut(state, key)) |slot| return slot;
    for (&state.slots) |*maybe| {
        if (maybe.* != null) continue;
        maybe.* = .{ .key = key };
        return if (maybe.*) |*slot| slot else unreachable;
    }
    return null;
}

fn freeSlots(state: *const State) usize {
    var count: usize = 0;
    for (state.slots) |maybe| if (maybe == null) {
        count += 1;
    };
    return count;
}

fn callFor(state: *State, client: ClientId, client_call: u32) ?*Call {
    for (&state.calls) |*maybe| {
        const call = if (maybe.*) |*value| value else continue;
        if (call.client != null and call.client.? == client and call.client_call == client_call) return call;
    }
    return null;
}

fn callById(state: *State, id: CallId) ?*Call {
    for (&state.calls) |*maybe| {
        const call = if (maybe.*) |*value| value else continue;
        if (call.id == id) return call;
    }
    return null;
}

fn callByHandle(state: *State, search: engine.Handle) ?*Call {
    for (&state.calls) |*maybe| {
        const call = if (maybe.*) |*value| value else continue;
        if (call.handle) |handle| if (handle == search) return call;
    }
    return null;
}

fn heldBy(state: *const State, client: ClientId) usize {
    var count: usize = 0;
    for (state.calls) |maybe| {
        const call = maybe orelse continue;
        if (call.client != null and call.client.? == client) count += 1;
    }
    return count;
}

fn freeCall(state: *const State) ?usize {
    for (state.calls, 0..) |maybe, index| if (maybe == null) return index;
    return null;
}

fn hello(state: *State, id: u32) void {
    var output: Output = .{};
    step(state, .{ .hello = @fromBackingInt(id) }, &output);
}

// ---- the model's invariants over random sequences ----

/// The clients registered for a key, so the shell can send a broadcast to each.
pub fn clientsOf(state: *const State, key: Key) ?std.bit_set.Static(max_clients) {
    const slot = slotFor(state, key) orelse return null;
    return slot.clients;
}
