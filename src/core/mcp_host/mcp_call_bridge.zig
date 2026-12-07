//! The `fx mcp call` bridge: the shell around the pure core in
//! `mcp_call.zig`. A command that fx's shell tool runs can call the
//! session's MCP tools through it, so a large result can go to a file
//! instead of into the model's context.
//!
//! Each command the shell tool runs registers as an owner with its own token
//! for as long as it runs. The agent that ran the command lends the bridge
//! its permission check and MCP call for the command's whole life
//! (`../tooling/mcp_call_capability.zig`), built from the agent's state at
//! each request, so a call meets the same rules, prompt, review, and access
//! as a direct one by that agent at that moment, whether or not a shell call
//! follows the command and whether or not a turn runs. A running call never
//! holds the shell call that follows its command. A check that needs a person
//! when none can answer waits for the agent's next turn. The bridge listens on
//! one Unix socket in a private directory while any command is registered, and
//! closes it after the last one ends.
//!
//! The core decides everything: admission, the order of the permission
//! check and the call, the queue for room in flight, one call and one reply
//! per request, and what to let go and log when a client or owner leaves. This file only runs its
//! effects and reports their results as events, under one mutex, so the
//! core has one writer. `tests/tla/mcp_call/` checks the core against its
//! model.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const poll_once = @import("../shared/poll_once.zig");
const text_utils = @import("../shared/text_utils.zig");
const command_runner = @import("../execution/command_runner.zig");
const capability_mod = @import("../tooling/mcp_call_capability.zig");
const mcp_call = @import("mcp_call.zig");
const wire = @import("mcp_call_wire.zig");

const Allocator = std.mem.Allocator;
const posix = std.posix;

/// Bridge state lives for the process, so it uses the process allocator.
pub const supported = capability_mod.supported;

const gpa = std.heap.c_allocator;
/// Connections served at once: one for each request the core can hold. A
/// client past it waits in the listener's queue, in the order it came, until
/// one ends (`acceptLoop`).
const max_connections = mcp_call.max_entries;
const poll_ms = 100;
/// The longest a wait on a wake pipe sleeps when no wake byte comes. A stop or
/// a request's end always writes one, so this bounds only a wake that is lost.
const wake_safety_poll_ms = 1000;
/// How long a client may take to send its request line.
const request_deadline_ms: i64 = 10_000;
/// How long writing a reply may go without progress. Past it the reply is
/// lost, so a client that stops reading frees its call's room.
const reply_stall_ms: u32 = 30_000;

/// A test's turn-wait limit in milliseconds, or 0 for none. Atomic, because
/// serving tasks read it while the test sets it.
var test_turn_wait_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};
/// While set, a request whose call the core started holds before it runs the
/// call, so a test can let the request go first, as a client that leaves just
/// as room frees can.
var test_park_started_calls: if (builtin.is_test) std.atomic.Value(bool) else void = if (builtin.is_test) .init(false) else {};
/// A test's queue wait and reply stall limits in milliseconds, or 0 for none.
var test_room_wait_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};
var test_reply_stall_ms: if (builtin.is_test) std.atomic.Value(u32) else void = if (builtin.is_test) .init(0) else {};

/// How long an allowed request may wait in the queue for room.
fn roomWaitMs() u32 {
    if (builtin.is_test) {
        const ms = test_room_wait_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return capability_mod.roomWaitMs();
}

fn replyStallMs() u32 {
    if (builtin.is_test) {
        const ms = test_reply_stall_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return reply_stall_ms;
}

/// How long a request whose check needs a person may wait for a turn of its
/// agent: `mcp_call.turn_wait_ms`, or a shorter positive one that
/// `FX_TEST_MCP_CALL_TURN_WAIT_MS` names, for a test.
fn turnWaitMs() u32 {
    if (builtin.is_test) {
        const ms = test_turn_wait_ms.load(.acquire);
        if (ms > 0) return ms;
    }
    return parseTurnWaitMs(io_mod.getenv("FX_TEST_MCP_CALL_TURN_WAIT_MS"));
}

fn parseTurnWaitMs(text: ?[]const u8) u32 {
    const value = text orelse return mcp_call.turn_wait_ms;
    const ms = std.fmt.parseInt(u32, value, 10) catch return mcp_call.turn_wait_ms;
    return if (ms > 0) ms else mcp_call.turn_wait_ms;
}

/// One running command, registered as an owner. It ends when the command
/// has ended and no shell call follows it (`finishLocked`).
pub const Registration = struct {
    owner: mcp_call.OwnerId,
    /// The agent that ran the command. It outlives the command, so it serves
    /// every request of the registration.
    agent: capability_mod.AgentCapability,
    /// Whether a shell call follows the command and holds this registration:
    /// from `register` or `follow` until `unfollow`. Guarded by the bridge mutex.
    followed: bool = true,
    /// Where the rows of calls show while a shell call follows the command.
    /// Guarded by the bridge mutex.
    row: ?capability_mod.RowTarget,
    /// Whether the command still runs, until `commandEnded`. Guarded by the
    /// bridge mutex.
    command_running: bool = true,
    /// Requests whose work uses the agent's capability. The registration ends
    /// only after they end. Guarded by the bridge mutex.
    in_use: u32 = 0,
    /// The user's requests as the shell call that started the command saw
    /// them, owned, for each check's automatic review.
    root_user_intent_context: []u8,
    /// One permission check of this command at a time, so a person answers
    /// its prompts in the order its calls came. Another command's checks,
    /// or another agent's, never wait for these.
    prompt: std.Io.Mutex = .init,
    token_hex: [wire.token_hex_len]u8,
    variables: [2]command_runner.EnvironmentVariable = undefined,

    /// The variables a command needs to reach the bridge as this owner.
    /// Valid while the command runs or a shell call follows it.
    pub fn environment(self: *const Registration) []const command_runner.EnvironmentVariable {
        return &self.variables;
    }
};

/// A request being served, so the effects a step gives it reach it, whichever
/// task's step that was (`applyLocked`).
const Live = struct {
    id: mcp_call.RequestId,
    cancel: std.atomic.Value(bool) = .init(false),
    /// The core started this request's call and it has not run yet. Guarded
    /// by the bridge mutex.
    call: bool = false,
    /// The core asks for this request's permission check again: a turn of its
    /// agent started while it waited for one. Guarded by the bridge mutex.
    recheck: bool = false,
    /// The reply the core owes this request, and the core event that led to
    /// it. Guarded by the bridge mutex.
    reply: ?mcp_call.ReplyOutcome = null,
    reply_event: []const u8 = "",
};

const Phase = enum { idle, running, stopping };

const Bridge = struct {
    mutex: std.Io.Mutex = .init,
    changed: std.Io.Condition = .init,
    phase: Phase = .idle,
    dir_path: ?[]u8 = null,
    socket_path: ?[]u8 = null,
    /// The live file beside the socket and its open handle, which holds the
    /// file's exclusive lock while the bridge runs (`wire.live_file`).
    live_path: ?[]u8 = null,
    live_file: ?std.Io.File = null,
    listener: ?std.Io.net.Server = null,
    /// The accept loop, awaited when the bridge stops.
    accept_task: ?std.Io.Future(void) = null,
    /// One task per open connection, cancelled and awaited when the bridge
    /// stops. Only the accept loop adds to it.
    connection_tasks: std.Io.Group = .init,
    stop: std.atomic.Value(bool) = .init(false),
    registrations: std.ArrayList(*Registration) = .empty,
    live: std.ArrayList(*Live) = .empty,
    next_owner: u32 = 0,
    connections: u32 = 0,
    /// The pipe that ends the accept loop's wait: read end, then write end.
    /// It lives as long as the listener, and `closeListenerLocked` closes it.
    wake: ?[2]posix.fd_t = null,
    /// Passes of the accept loop's wait in this run. A test waits for one.
    accept_waits: u32 = 0,
    /// Passes of a request-line wait in this run. A test waits for one.
    request_polls: u32 = 0,
    /// Where each request's memory comes from. A test counts it.
    request_allocator: Allocator = gpa,
    /// Requests that started to wait for a turn in this run. A test waits for one.
    turn_waits: u32 = 0,
    /// Passes of `agentEnded`'s wait for the agent's requests in this run. A
    /// test waits for one.
    agent_end_waits: u32 = 0,
    /// Core steps in this run. A test counts them.
    steps: u64 = 0,
};

var bridge: Bridge = .{};
// Stored separately with all-zero initial value so the 10 KiB owner/slot table
// lives in .bss instead of .data; `startLocked` sets `capacity` and `entry_limit` on first start.
var bridge_state: mcp_call.State = .{ .capacity = 0, .entry_limit = 0 };

/// Registers a command a shell call is about to start, starting the bridge
/// if this is the first, with that call as its follower and its calls' rows
/// in `row`'s group. `root_user_intent_context` is that call's, copied.
/// `agent.context` must outlive the command. The caller must `unfollow` when
/// it returns, and `commandEnded` must follow the command's end
/// (`managed_execution` `EndNotice`).
pub fn register(agent: capability_mod.AgentCapability, row: ?capability_mod.RowTarget, root_user_intent_context: []const u8) !*Registration {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    while (bridge.phase == .stopping) bridge.changed.waitUncancelable(io, &bridge.mutex);
    if (bridge.phase == .idle) try startLocked(io);
    // The core holds the bridge's own registration and its owners.
    if (bridge.registrations.items.len + 1 >= mcp_call.max_owners) return error.McpCallBridgeFull;
    try bridge.registrations.ensureUnusedCapacity(gpa, 1);
    const intent = try gpa.dupe(u8, root_user_intent_context);
    errdefer gpa.free(intent);
    const registration = try gpa.create(Registration);
    var token: mcp_call.Token = undefined;
    io.random(&token);
    registration.* = .{
        .owner = nextOwnerLocked(),
        .agent = agent,
        .row = row,
        .root_user_intent_context = intent,
        .token_hex = wire.tokenHex(token),
    };
    registration.variables = .{
        .{ .name = wire.socket_env, .value = bridge.socket_path.? },
        .{ .name = wire.token_env, .value = &registration.token_hex },
    };
    bridge.registrations.appendAssumeCapacity(registration);
    _ = step(.{ .owner_added = .{ .owner = registration.owner, .token = token, .agent = @fromBackingInt(agent.id) } });
    return registration;
}

/// The id `follow` and `commandEnded` take for `registration`'s command.
pub fn commandId(registration: *const Registration) u64 {
    return @backingInt(registration.owner);
}

/// Shows the rows of the calls of the command `id` names in `row`'s group
/// while a later shell call of agent `agent_id`, an `interact` on its session,
/// follows it. Its calls run whether or not one does. Returns null when the
/// command has ended, is not registered, another call follows it, or it is
/// another agent's. The caller must `unfollow` the registration it returns.
pub fn follow(id: u64, agent_id: u32, row: ?capability_mod.RowTarget) ?*Registration {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    const registration = findLocked(id) orelse return null;
    if (registration.followed or !registration.command_running) return null;
    if (registration.agent.id != agent_id) {
        debug_trace.logf("mcp-call", "a shell call of another agent does not follow this command owner={d} owner_agent={d} caller_agent={d}", .{ id, registration.agent.id, agent_id });
        return null;
    }
    registration.followed = true;
    registration.row = row;
    debug_trace.logf("mcp-call", "a shell call follows command owner={d}; its calls' rows show in its group", .{id});
    return registration;
}

/// Ends a shell call's following of its command at once: a running call
/// goes on, and later calls show no row. When the command has ended, this
/// finishes the registration.
pub fn unfollow(registration: *Registration) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    registration.followed = false;
    registration.row = null;
    if (registration.command_running) {
        bridge.mutex.unlock(io);
        return;
    }
    finishLocked(io, registration);
}

/// Records that a turn of agent `agent_id` started, so a person can answer
/// its prompts: its requests that wait for a turn are checked again.
pub fn turnStarted(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    _ = step(.{ .turn_started = @fromBackingInt(agent_id) });
}

/// Records that the turn of agent `agent_id` ended.
pub fn turnEnded(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    _ = step(.{ .turn_ended = @fromBackingInt(agent_id) });
}

/// Records that the command `id` names has ended: revokes its token, frees the
/// registration once no shell call follows it, and stops the bridge after the
/// last one. A duplicate call or one for a gone registration does nothing.
pub fn commandEnded(id: u64) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    const registration = findLocked(id) orelse {
        bridge.mutex.unlock(io);
        return;
    };
    if (!registration.command_running) {
        bridge.mutex.unlock(io);
        return;
    }
    registration.command_running = false;
    _ = step(.{ .owner_removed = registration.owner });
    bridge.changed.broadcast(io);
    if (registration.followed) {
        // The follower's `unfollow` calls `finishLocked`.
        bridge.mutex.unlock(io);
        return;
    }
    finishLocked(io, registration);
}

/// Records that agent `agent_id` ended while commands it ran may still run,
/// as an ACP session that closes leaves its commands running: each of their
/// registrations ends as at its command's end, so their waiting requests are
/// let go, a running call is cancelled, and later requests are refused. It
/// returns once no request uses the agent, so the agent's state can go: also
/// a request of a command that ended before, whose registration a follower's
/// `unfollow` or the command's own `commandEnded` still finishes.
pub fn agentEnded(agent_id: u32) void {
    const io = io_mod.getIo();
    bridge.mutex.lockUncancelable(io);
    while (true) {
        const registration = for (bridge.registrations.items) |item| {
            if (item.agent.id == agent_id and item.command_running) break item;
        } else break;
        debug_trace.logf("mcp-call", "agent={d} ended before its command owner={d}; its requests are let go", .{ agent_id, @backingInt(registration.owner) });
        registration.command_running = false;
        stepNamed(.{ .owner_removed = registration.owner }, "agent_ended");
        // The follower's `unfollow` frees a followed one; the wait below
        // covers its requests.
        if (registration.followed) continue;
        finishLocked(io, registration);
        bridge.mutex.lockUncancelable(io);
    }
    // Another task's `finishLocked` frees a registration once its requests
    // end, while this wait lets go of the mutex, so each pass reads the list
    // again and holds no registration across the wait.
    while (agentInUseLocked(agent_id)) {
        bridge.agent_end_waits += 1;
        bridge.changed.waitUncancelable(io, &bridge.mutex);
    }
    bridge.mutex.unlock(io);
}

/// Whether a request of a command of agent `agent_id` still uses the agent's
/// capability. Called with `bridge.mutex` held.
fn agentInUseLocked(agent_id: u32) bool {
    for (bridge.registrations.items) |item| {
        if (item.agent.id == agent_id and item.in_use > 0) return true;
    }
    return false;
}

fn findLocked(id: u64) ?*Registration {
    for (bridge.registrations.items) |registration| {
        if (commandId(registration) == id) return registration;
    }
    return null;
}

/// Ends a registration once its command has ended and no shell call follows
/// it, after the requests that use its agent's capability end: its command's
/// end let them go. Called with `bridge.mutex` held, which it releases.
fn finishLocked(io: std.Io, registration: *Registration) void {
    while (registration.in_use > 0) bridge.changed.waitUncancelable(io, &bridge.mutex);
    for (bridge.registrations.items, 0..) |item, index| {
        if (item == registration) {
            _ = bridge.registrations.swapRemove(index);
            break;
        }
    }
    const last = bridge.registrations.items.len == 0;
    var accept_task: ?std.Io.Future(void) = null;
    if (last) {
        _ = step(.stopped);
        bridge.phase = .stopping;
        bridge.stop.store(true, .release);
        if (bridge.wake) |wake| writeWakeByte(wake[1]);
        bridge.changed.broadcast(io);
        accept_task = bridge.accept_task;
        bridge.accept_task = null;
    }
    bridge.mutex.unlock(io);
    gpa.free(registration.root_user_intent_context);
    registration.* = undefined;
    gpa.destroy(registration);
    if (!last) return;
    // The wake byte ends the accept loop's wait at once; after it ends nothing adds
    // a connection. No owner is left, so the connections still open are
    // unadmitted ones; cancelling ends their wait for a request line.
    if (accept_task) |*task| task.await(io);
    bridge.connection_tasks.cancel(io);
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    closeListenerLocked(io);
    bridge.stop.store(false, .release);
    bridge.phase = .idle;
    bridge.changed.broadcast(io);
}

fn nextOwnerLocked() mcp_call.OwnerId {
    while (true) {
        const candidate = bridge.next_owner;
        bridge.next_owner +%= 1;
        if (candidate == 0) continue;
        const owner: mcp_call.OwnerId = @fromBackingInt(candidate);
        for (bridge.registrations.items) |registration| {
            if (registration.owner == owner) break;
        } else return owner;
    }
}

fn startLocked(io: std.Io) !void {
    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const hex = std.fmt.bytesToHex(suffix, .lower);
    const tmp = std.mem.trimEnd(u8, io_mod.getenv("TMPDIR") orelse "/tmp", "/");
    // A Unix socket path is at most 104 bytes on macOS.
    const base = if (tmp.len + 40 < 100) tmp else "/tmp";
    const dir_path = try fmt_rt.allocPrint(gpa, "{s}/fx-mcp-{s}", .{ base, &hex });
    errdefer gpa.free(dir_path);
    const socket_path = try fmt_rt.allocPrint(gpa, "{s}/s", .{dir_path});
    errdefer gpa.free(socket_path);
    try std.Io.Dir.cwd().createDir(io, dir_path, .fromMode(0o700));
    errdefer std.Io.Dir.cwd().deleteDir(io, dir_path) catch {};
    var live_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const live_path = try gpa.dupe(u8, wire.livePath(&live_buffer, socket_path) orelse return error.NameTooLong);
    errdefer gpa.free(live_path);
    // Locked before the socket exists, so a client never meets a socket without it (`wire.live_file`).
    const live_file = try std.Io.Dir.cwd().createFile(io, live_path, .{ .exclusive = true, .lock = .exclusive, .lock_nonblocking = true, .permissions = .fromMode(0o600) });
    errdefer live_file.close(io);
    // Ignored: the start already fails with its own error.
    errdefer std.Io.Dir.cwd().deleteFile(io, live_path) catch {};
    const address = try std.Io.net.UnixAddress.init(socket_path);
    // Ignored: listen may fail before the file exists, and the start already fails with its own error.
    errdefer std.Io.Dir.cwd().deleteFile(io, socket_path) catch {};
    var listener = try address.listen(io, .{});
    errdefer listener.deinit(io);
    // Errdefers run in reverse: the listener closes, then the socket file goes, then the directory, which needs to be empty.
    // Close-on-exec, so the commands fx starts do not inherit the wake pipe.
    const wake = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true });
    errdefer closeWake(wake);
    bridge.listener = listener;
    bridge.wake = wake;
    bridge.accept_waits = 0;
    bridge.request_polls = 0;
    bridge.turn_waits = 0;
    bridge.agent_end_waits = 0;
    bridge.steps = 0;
    bridge.stop.store(false, .release);
    bridge.accept_task = std.Io.concurrent(io, acceptLoop, .{}) catch |err| {
        bridge.listener = null;
        bridge.wake = null;
        return err;
    };
    bridge.dir_path = dir_path;
    bridge.socket_path = socket_path;
    bridge.live_path = live_path;
    bridge.live_file = live_file;
    var main_token: mcp_call.Token = undefined;
    io.random(&main_token);
    // The bridge's own registration: no command ever receives this token, and
    // it acts for agent 0, which `nextAgentId` never gives out.
    if (bridge_state.capacity == 0) {
        bridge_state.capacity = mcp_call.default_capacity;
        bridge_state.entry_limit = mcp_call.max_entries;
    }
    _ = step(.{ .started = .{ .token = main_token, .agent = @fromBackingInt(0) } });
    bridge.phase = .running;
    debug_trace.logf("mcp-call", "bridge listening socket={s}", .{socket_path});
}

/// Writes the byte that ends a wait on a wake pipe. Each pipe gets one byte, so
/// it never fills and the write does not block. A failed write leaves the wait
/// to its safety poll, so it is only logged, with the errno name.
fn writeWakeByte(write_end: posix.fd_t) void {
    const byte = [1]u8{0};
    const rc = std.c.write(write_end, &byte, 1);
    if (rc == 1) return;
    const reason = if (rc < 0) @tagName(std.posix.errno(rc)) else "short write";
    debug_trace.logf("mcp-call", "bridge wake not written err={s}; the wait ends at its safety poll", .{reason});
}

fn closeWake(wake: [2]posix.fd_t) void {
    _ = std.c.close(wake[0]);
    _ = std.c.close(wake[1]);
}

fn closeListenerLocked(io: std.Io) void {
    if (bridge.listener) |*listener| listener.deinit(io);
    bridge.listener = null;
    if (bridge.wake) |wake| closeWake(wake);
    bridge.wake = null;
    if (bridge.socket_path) |path| {
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| debug_trace.logf("mcp-call", "bridge socket not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    // After the socket, so a refused client that checks the lock meets no socket next.
    if (bridge.live_file) |file| file.close(io);
    bridge.live_file = null;
    if (bridge.live_path) |path| {
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| debug_trace.logf("mcp-call", "bridge live file not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    bridge.live_path = null;
    if (bridge.dir_path) |path| {
        std.Io.Dir.cwd().deleteDir(io, path) catch |err| debug_trace.logf("mcp-call", "bridge directory not removed err={s}", .{@errorName(err)});
        gpa.free(path);
    }
    bridge.socket_path = null;
    bridge.dir_path = null;
    debug_trace.logf("mcp-call", "bridge closed", .{});
}

/// Takes the core's new state and runs its effects: cancels, withdrawals,
/// and logs here, and each call and reply handed to its request's serving
/// task. A step can start another request's queued call, let its waiting go,
/// drop it, or ask a waiting request's check again, so a step wakes the tasks
/// that wait on the bridge, unless it only refused or logged a stale answer,
/// which changes nothing.
/// `event` names the core event that led to the effects.
fn applyLocked(out: mcp_call.Output, event: []const u8) void {
    var changed = out.len == 0;
    for (out.effects()) |effect| switch (effect) {
        .refuse => {},
        .log => |log| if (log.drop != .stale) {
            changed = true;
        },
        else => changed = true,
    };
    for (out.effects()) |effect| switch (effect) {
        .cancel => |id| {
            debug_trace.logf("mcp-call", "request={d} running call cancelled after {s}; its result is dropped", .{ @backingInt(id), event });
            if (liveLocked(id)) |live| live.cancel.store(true, .release);
        },
        .withdraw => |id| debug_trace.logf("mcp-call", "request={d} client or owner gone; its permission prompt stays until answered, and nothing runs", .{@backingInt(id)}),
        .log => |log| debug_trace.logf("mcp-call", "request={d} dropped={s}", .{ @backingInt(log.id), @tagName(log.drop) }),
        .call => |work| if (liveLocked(work.id)) |live| {
            live.call = true;
        } else debug_trace.logf("mcp-call", "request={d} call not run: no task serves it", .{@backingInt(work.id)}),
        .reply => |reply| if (liveLocked(reply.id)) |live| {
            live.reply = reply.outcome;
            live.reply_event = event;
        } else debug_trace.logf("mcp-call", "request={d} reply not written: no task serves it", .{@backingInt(reply.id)}),
        // An admission's check is the admitting task's own; a check asked
        // again goes to the request's task, which waits for it.
        .authorize => |work| if (liveLocked(work.id)) |live| {
            live.recheck = true;
        },
        .refuse => {},
    };
    if (changed) bridge.changed.broadcast(io_mod.getIo());
}

fn liveLocked(id: mcp_call.RequestId) ?*Live {
    for (bridge.live.items) |live| {
        if (live.id == id) return live;
    }
    return null;
}

fn step(event: mcp_call.Event) mcp_call.Output {
    bridge.steps += 1;
    const out = mcp_call.step(&bridge_state, event);
    applyLocked(out, @tagName(event));
    return out;
}

/// `step`, with the cause its replies name given as `cause` rather than the
/// event's name (`endedText`).
fn stepNamed(event: mcp_call.Event, cause: []const u8) void {
    bridge.steps += 1;
    applyLocked(mcp_call.step(&bridge_state, event), cause);
}

fn acceptLoop() void {
    const io = io_mod.getIo();
    const listener = &bridge.listener.?;
    const wake_read = bridge.wake.?[0];
    while (!bridge.stop.load(.acquire)) {
        bridge.mutex.lockUncancelable(io);
        // At the most connections, new clients wait in the listener's queue,
        // unaccepted and costing fx nothing, until a connection ends.
        while (bridge.connections >= max_connections and !bridge.stop.load(.acquire)) {
            bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => {
                    bridge.mutex.unlock(io);
                    debug_trace.logf("mcp-call", "bridge accept loop cancelled while full", .{});
                    return;
                },
            };
        }
        bridge.accept_waits += 1;
        bridge.changed.broadcast(io);
        bridge.mutex.unlock(io);
        if (bridge.stop.load(.acquire)) return;
        var fds = [_]posix.pollfd{
            .{ .fd = listener.socket.handle, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_read, .events = posix.POLL.IN, .revents = 0 },
        };
        const ready = posix.poll(&fds, wake_safety_poll_ms) catch |err| {
            debug_trace.logf("mcp-call", "bridge accept loop ended err={s}", .{@errorName(err)});
            return;
        };
        if (fds[1].revents != 0) {
            if (fds[0].revents != 0) debug_trace.logf("mcp-call", "bridge accept loop ends on stop; a connection that arrived with the stop is not accepted", .{});
            return;
        }
        if (ready == 0) continue;
        const stream = listener.accept(io) catch |err| {
            debug_trace.logf("mcp-call", "bridge accept failed err={s}", .{@errorName(err)});
            continue;
        };
        // Only this loop adds a connection, and it waited for room above.
        bridge.mutex.lockUncancelable(io);
        bridge.connections += 1;
        bridge.mutex.unlock(io);
        bridge.connection_tasks.concurrent(io, serve, .{ stream, wake_read }) catch |err| {
            debug_trace.logf("mcp-call", "bridge connection dropped: no task err={s}", .{@errorName(err)});
            finishConnection(io, stream);
            continue;
        };
    }
}

fn finishConnection(io: std.Io, stream: std.Io.net.Stream) void {
    stream.close(io);
    bridge.mutex.lockUncancelable(io);
    defer bridge.mutex.unlock(io);
    bridge.connections -= 1;
    bridge.changed.broadcast(io);
}

const ReadError = error{ TooLarge, Silent, Closed, ReadFailed, OutOfMemory, Canceled };

/// Reads one request line within the deadline, without its newline. Ends
/// with `error.Canceled` when the bridge stops first: the wake byte that
/// `finishLocked` writes ends the wait at once.
fn readRequestLine(arena: Allocator, fd: posix.socket_t, wake_read: posix.fd_t) ReadError![]const u8 {
    const io = io_mod.getIo();
    var line: std.ArrayList(u8) = .empty;
    const deadline = io_mod.milliTimestamp() + request_deadline_ms;
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        try io.checkCancel();
        const remaining = deadline - io_mod.milliTimestamp();
        if (remaining <= 0) return error.Silent;
        bridge.mutex.lockUncancelable(io);
        bridge.request_polls += 1;
        bridge.changed.broadcast(io);
        bridge.mutex.unlock(io);
        var fds = [_]posix.pollfd{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = wake_read, .events = posix.POLL.IN, .revents = 0 },
        };
        const outcome = poll_once.pollOnce(&fds, @min(remaining, wake_safety_poll_ms)) catch return error.ReadFailed;
        if (outcome == .interrupted) continue;
        if (fds[1].revents != 0) return error.Canceled;
        if (outcome == .timed_out or fds[0].revents == 0) continue;
        const rc = std.c.recv(fd, &chunk, chunk.len, 0);
        if (rc < 0) {
            if (posix.errno(rc) == .INTR or posix.errno(rc) == .AGAIN) continue;
            return error.ReadFailed;
        }
        const n: usize = @intCast(rc);
        if (n == 0) return error.Closed;
        if (std.mem.findScalar(u8, chunk[0..n], '\n')) |end| {
            if (line.items.len + end > wire.max_request_bytes) return error.TooLarge;
            try line.appendSlice(arena, chunk[0..end]);
            return line.items;
        }
        if (line.items.len + n > wire.max_request_bytes) return error.TooLarge;
        try line.appendSlice(arena, chunk[0..n]);
    }
}

/// Writes one reply. Returns whether the client got all of it: false when
/// the client left, or when the write went `replyStallMs` without progress
/// (`tests/tla/mcp_call/spec/McpCall.tla` ReplyDone with `delivered` false).
fn writeReply(stream: std.Io.net.Stream, status: wire.Status, reason: ?wire.Reason, bytes: []const u8) bool {
    return writeReplyAs(stream, .{ .status = status, .reason = reason }, bytes);
}

/// A reply's header but its length, which its bytes give.
const ReplyHead = struct {
    status: wire.Status,
    reason: ?wire.Reason = null,
    too_large: bool = false,
};

/// `writeReply` with every header field.
fn writeReplyAs(stream: std.Io.net.Stream, head: ReplyHead, bytes: []const u8) bool {
    var buffer: [256]u8 = undefined;
    var header: std.Io.Writer = .fixed(&buffer);
    wire.writeHeader(&header, .{ .status = head.status, .reason = head.reason, .too_large = head.too_large, .bytes = bytes.len }) catch return false;
    const fd = stream.socket.handle;
    // macOS can block a large `send` on a Unix socket whose client does not
    // read, even with MSG_DONTWAIT, so the stall limit needs a non-blocking socket.
    setNonBlocking(fd) catch |err| debug_trace.logf("mcp-call", "reply write may block: the socket could not be made non-blocking err={s}", .{@errorName(err)});
    const stall_ms = replyStallMs();
    return sendAll(fd, header.buffered(), stall_ms) and sendAll(fd, bytes, stall_ms);
}

fn setNonBlocking(fd: posix.socket_t) error{FileControlFailed}!void {
    const flags = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

/// Sends all of `bytes` to `fd`. Gives up when the client left, or when
/// `stall_ms` pass with no byte taken. Uses `send` and `poll` directly,
/// because a socket writer that waits on its own cannot be given a limit.
fn sendAll(fd: posix.socket_t, bytes: []const u8, stall_ms: u32) bool {
    var sent: usize = 0;
    var progress_ms = io_mod.awakeMilliTimestamp();
    while (sent < bytes.len) {
        const rc = std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, posix.MSG.NOSIGNAL | posix.MSG.DONTWAIT);
        if (rc > 0) {
            sent += @intCast(rc);
            progress_ms = io_mod.awakeMilliTimestamp();
            continue;
        }
        if (rc < 0) switch (posix.errno(rc)) {
            .AGAIN, .INTR => {},
            else => |err| {
                debug_trace.logf("mcp-call", "reply write ended after {d} of {d} bytes err={s}", .{ sent, bytes.len, @tagName(err) });
                return false;
            },
        };
        const left = @as(i64, stall_ms) - (io_mod.awakeMilliTimestamp() - progress_ms);
        if (left <= 0) {
            debug_trace.logf("mcp-call", "reply write stalled for {d} ms after {d} of {d} bytes; the client stopped reading", .{ stall_ms, sent, bytes.len });
            return false;
        }
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        _ = poll_once.pollOnce(&fds, @min(left, wake_safety_poll_ms)) catch |err| {
            debug_trace.logf("mcp-call", "reply write ended: poll failed err={s}", .{@errorName(err)});
            return false;
        };
    }
    return true;
}

fn refusalMessage(reason: wire.Reason) []const u8 {
    return switch (reason) {
        .closed => "The fx session that started this command has ended.",
        .unauthorized => "This command was not started by fx's shell tool, or it has ended.",
        .unsupported_version => "This fx mcp call is from another fx version than the running session. Run the fx that started the session, or restart the session with this one.",
        .busy => entries_full_text,
        .malformed => "The request was not an fx mcp call request. Send requests with the fx that started the session.",
        .too_large => "The request is over 1 MiB. Pass smaller arguments.",
    };
}

/// The core's busy refusal, past `max_entries` requests. Each request has its
/// connection and the bridge accepts no more than that, so a client meets it
/// only if that ever changes.
const entries_full_text = std.fmt.comptimePrint("fx already has {d} fx mcp call requests open in this process, the most it takes at once. Nothing ran; run it again when one finishes.", .{mcp_call.max_entries});

/// What a client the core refused is told.
fn refusalText(refusal: mcp_call.Refusal) []const u8 {
    return refusalMessage(wire.Reason.fromRefusal(refusal));
}

/// What a request whose check needed a person, and whose agent had no turn
/// in `wait_ms` to ask one, is told. It goes out as the wire reason
/// `unauthorized` with these words, since older clients read a reason they
/// do not know as a lost connection.
fn noTurnText(arena: Allocator, wait_ms: u32) []const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    text.writer.writeAll("This call needs a person's approval, and the agent that ran this command had no turn in ") catch return no_turn_fallback;
    capability_mod.formatWait(wait_ms, &text.writer) catch return no_turn_fallback;
    text.writer.writeAll(" to ask. Nothing ran; run it again while the agent works on a prompt.") catch return no_turn_fallback;
    return text.written();
}

const no_turn_fallback = "This call needs a person's approval, and the agent that ran this command had no turn to ask. Nothing ran.";

/// What a client socket shows after a poll.
const Peek = union(enum) {
    /// The client closed or reset its end.
    gone,
    /// Nothing to read.
    quiet,
    /// The client sent bytes after its request line.
    bytes,
    /// The peek itself failed.
    failed: posix.E,
};

/// Peeks at client socket `fd`, given the events a poll reported on it.
fn peekClient(fd: posix.socket_t, revents: i16) Peek {
    if ((revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL)) != 0) return .gone;
    if ((revents & posix.POLL.IN) == 0) return .quiet;
    var probe: [1]u8 = undefined;
    const rc = std.c.recv(fd, &probe, 1, posix.MSG.PEEK | posix.MSG.DONTWAIT);
    if (rc == 0) return .gone;
    if (rc < 0) {
        const err = posix.errno(rc);
        return if (err == .AGAIN or err == .INTR) .quiet else .{ .failed = err };
    }
    return .bytes;
}

/// Watches a served connection and reports its client leaving.
const Watch = struct {
    fd: posix.socket_t,
    id: mcp_call.RequestId,
    /// The pipe that ends `run`: read end, then write end. `serve` closes it.
    wake: [2]posix.fd_t,
    done: std.atomic.Value(bool) = .init(false),
    /// Set once the watch has logged why it cannot watch its client: bytes sent after the request line, or a failed peek. Each watch logs one such line.
    extra_logged: bool = false,

    fn run(self: *Watch) void {
        const io = io_mod.getIo();
        while (!self.done.load(.acquire)) {
            var fds = [_]posix.pollfd{
                .{ .fd = self.fd, .events = posix.POLL.IN, .revents = 0 },
                .{ .fd = self.wake[0], .events = posix.POLL.IN, .revents = 0 },
            };
            const ready = posix.poll(&fds, wake_safety_poll_ms) catch |err| {
                debug_trace.logf("mcp-call", "request={d} disconnect watch ended: poll failed err={s}", .{ @backingInt(self.id), @errorName(err) });
                return;
            };
            if (fds[1].revents != 0) return;
            if (ready == 0) continue;
            const seen = peekClient(self.fd, fds[0].revents);
            if (seen == .gone) {
                bridge.mutex.lockUncancelable(io);
                _ = step(.{ .client_gone = self.id });
                bridge.mutex.unlock(io);
                return;
            }
            // The client sent more than its one line: not ours to read. Log it once,
            // then wait on the wake byte alone, so the unread bytes do not spin this loop.
            if (!self.extra_logged and seen != .quiet) {
                self.extra_logged = true;
                switch (seen) {
                    .failed => |err| debug_trace.logf("mcp-call", "request={d} disconnect watch could not peek the client err={s}; it checks again every 100 ms", .{ @backingInt(self.id), @tagName(err) }),
                    else => debug_trace.logf("mcp-call", "request={d} client sent bytes after its request line; the watch leaves them unread", .{@backingInt(self.id)}),
                }
            }
            var wake_only = [_]posix.pollfd{.{ .fd = self.wake[0], .events = posix.POLL.IN, .revents = 0 }};
            _ = posix.poll(&wake_only, poll_ms) catch |err| {
                debug_trace.logf("mcp-call", "request={d} disconnect watch ended: poll failed err={s}", .{ @backingInt(self.id), @errorName(err) });
                return;
            };
            if (wake_only[0].revents != 0) return;
        }
    }
};

/// A request the core admitted. `admit` returns it with `bridge.mutex` held
/// and room for its entry in `bridge.live`.
const Admitted = struct {
    work: mcp_call.Work,
    registration: *Registration,
};

/// Admits `request`. Returns with `bridge.mutex` held when the core admits
/// it. Otherwise it answers the client, releases the mutex, and returns null.
fn admit(io: std.Io, stream: std.Io.net.Stream, request: wire.Request) ?Admitted {
    const token: mcp_call.Token = request.token orelse @splat(0);
    bridge.mutex.lockUncancelable(io);
    // Room for the request's entry, taken in the same lock hold as its
    // admission, so a request served meanwhile cannot take it.
    bridge.live.ensureUnusedCapacity(gpa, 1) catch {
        bridge.mutex.unlock(io);
        debug_trace.logf("mcp-call", "bridge request dropped op={s}: no memory for its entry", .{@tagName(request.operation)});
        _ = writeReply(stream, .failed, null, "fx could not take this request: out of memory.");
        return null;
    };
    const out = step(.{ .request = .{ .token = token, .version = request.version } });
    for (out.effects()) |effect| switch (effect) {
        .authorize => |work| {
            const registration = for (bridge.registrations.items) |item| {
                if (item.owner == work.owner) break item;
            } else unreachable; // the core admits only registered owners
            return .{ .work = work, .registration = registration };
        },
        .refuse => |refusal| {
            bridge.mutex.unlock(io);
            refuse(stream, request.operation, refusal);
            return null;
        },
        else => {},
    };
    bridge.mutex.unlock(io);
    debug_trace.logf("mcp-call", "bridge request dropped op={s}: the core neither admitted nor refused it", .{@tagName(request.operation)});
    return null;
}

/// Answers a request the core refused, and logs why.
fn refuse(stream: std.Io.net.Stream, operation: wire.Operation, refusal: mcp_call.Refusal) void {
    debug_trace.logf("mcp-call", "bridge refused op={s} reason={s}", .{ @tagName(operation), @tagName(refusal) });
    _ = writeReply(stream, .refused, wire.Reason.fromRefusal(refusal), refusalText(refusal));
}

// finishLocked awaits this task before closeListenerLocked closes wake_read.
fn serve(stream: std.Io.net.Stream, wake_read: posix.fd_t) void {
    const io = io_mod.getIo();
    defer finishConnection(io, stream);
    var arena_state = std.heap.ArenaAllocator.init(bridge.request_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = readRequestLine(arena, stream.socket.handle, wake_read) catch |err| {
        debug_trace.logf("mcp-call", "bridge request not read err={s}", .{@errorName(err)});
        if (err == error.TooLarge) _ = writeReply(stream, .refused, .too_large, refusalMessage(.too_large));
        if (err == error.Silent) _ = writeReply(stream, .refused, .malformed, refusalMessage(.malformed));
        return;
    };
    const request = wire.parseRequest(arena, line) catch |err| {
        debug_trace.logf("mcp-call", "bridge request malformed err={s}", .{@errorName(err)});
        _ = writeReply(stream, .refused, .malformed, refusalMessage(.malformed));
        return;
    };

    const admitted = admit(io, stream, request) orelse return;
    const registration = admitted.registration;
    const work = admitted.work;
    var live: Live = .{ .id = work.id };
    bridge.live.appendAssumeCapacity(&live);
    registration.in_use += 1;
    bridge.mutex.unlock(io);
    defer {
        bridge.mutex.lockUncancelable(io);
        for (bridge.live.items, 0..) |item, index| {
            if (item == &live) {
                _ = bridge.live.swapRemove(index);
                break;
            }
        }
        registration.in_use -= 1;
        bridge.changed.broadcast(io);
        bridge.mutex.unlock(io);
    }

    var watch: Watch = .{ .fd = stream.socket.handle, .id = work.id, .wake = undefined };
    var watcher: ?std.Io.Future(void) = null;
    if (std.Io.Threaded.pipe2(.{ .CLOEXEC = true })) |wake| {
        watch.wake = wake;
        watcher = std.Io.concurrent(io, Watch.run, .{&watch}) catch |err| blk: {
            debug_trace.logf("mcp-call", "request={d} runs without a disconnect watch err={s}", .{ @backingInt(work.id), @errorName(err) });
            closeWake(wake);
            break :blk null;
        };
    } else |err| {
        debug_trace.logf("mcp-call", "request={d} runs without a disconnect watch: no wake pipe err={s}", .{ @backingInt(work.id), @errorName(err) });
    }
    defer if (watcher) |*task| {
        watch.done.store(true, .release);
        writeWakeByte(watch.wake[1]);
        task.await(io);
        closeWake(watch.wake);
    };

    const request_id = fmt_rt.allocPrint(arena, "fx-mcp-call-{d}", .{@backingInt(work.id)}) catch "fx-mcp-call";
    var kept: ?KeptOutcome = null;
    defer if (kept) |outcome| outcome.deinit();
    const wait_ms = roomWaitMs();
    const turn_wait_limit_ms = turnWaitMs();
    // Every period the request waits for a turn counts toward its limit.
    var turn_waited_ms: i64 = 0;
    var check = Check.run(arena, registration, request_id, request.operation);
    bridge.mutex.lockUncancelable(io);
    // Each pass is one permission check, built from the agent's state now; a
    // turn of the agent that starts while the request waits for one asks for
    // it again (`applyLocked`).
    while (true) {
        live.recheck = false;
        _ = step(.{ .authorized = .{ .id = work.id, .decision = check.decision() } });
        if (check.authorization != .needs_turn) break;
        // A turn of the agent already runs: the core asked for the check again.
        if (!live.recheck) {
            // Gone: its client left during the check, so nothing ran and nothing is owed.
            if (mcp_call.stageOf(&bridge_state, work.id) != .awaiting_turn) break;
            bridge.turn_waits += 1;
            bridge.changed.broadcast(io);
            debug_trace.logf("mcp-call", "request={d} needs a person and waits for a turn of its agent agent={d}", .{ @backingInt(work.id), registration.agent.id });
            const started_ms = io_mod.awakeMilliTimestamp();
            while (!live.recheck and live.reply == null and mcp_call.stageOf(&bridge_state, work.id) != null) {
                const waited_ms = turn_waited_ms + (io_mod.awakeMilliTimestamp() - started_ms);
                if (mcp_call.turnWaitOver(waited_ms, turn_wait_limit_ms)) {
                    debug_trace.logf("mcp-call", "request={d} waited {d} ms for a turn of its agent; nothing ran", .{ @backingInt(work.id), waited_ms });
                    _ = step(.{ .turn_wait_timeout = work.id });
                    break;
                }
                const slice_ms = @min(@as(i64, turn_wait_limit_ms) - waited_ms, wake_safety_poll_ms);
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => {
                        debug_trace.logf("mcp-call", "request={d} stopped waiting for a turn: the bridge stopped; nothing ran", .{@backingInt(work.id)});
                        _ = step(.{ .client_gone = work.id });
                        break;
                    },
                };
            }
            turn_waited_ms += io_mod.awakeMilliTimestamp() - started_ms;
            if (!live.recheck) break;
        }
        bridge.mutex.unlock(io);
        check = Check.run(arena, registration, request_id, request.operation);
        bridge.mutex.lockUncancelable(io);
    }
    const capability = check.capability;
    const authorization = check.authorization;
    // A reply owed already came while the request waited for a turn.
    const waited_for: Wait = if (live.reply != null) .turn else .room;
    const queued_ms = io_mod.awakeMilliTimestamp();
    if (live.reply == null and mcp_call.stageOf(&bridge_state, work.id) == .queued) {
        debug_trace.logf("mcp-call", "request={d} waits for room", .{@backingInt(work.id)});
    }
    // The core starts the call when it has room, first in first out, or owes
    // a reply, or drops the request when its client leaves (`applyLocked`).
    while (live.reply == null) {
        if (live.call) {
            live.call = false;
            if (builtin.is_test) while (test_park_started_calls.load(.acquire)) bridge.changed.waitUncancelable(io, &bridge.mutex);
            // Another task's step started this call, and a later step let it go
            // before this task woke: nothing has run, so nothing is sent.
            if (mcp_call.stageOf(&bridge_state, work.id) != .calling) {
                debug_trace.logf("mcp-call", "request={d} call not started: its client or command ended first; nothing ran", .{@backingInt(work.id)});
                _ = step(.{ .call_finished = .{ .id = work.id, .outcome = .failed } });
                break;
            }
            bridge.mutex.unlock(io);
            kept = runKeepingOutcome(capability.?, request_id, request.operation, authorization.allow, &live.cancel);
            bridge.mutex.lockUncancelable(io);
            // A result too large holds no data, as a failed call's.
            _ = step(.{ .call_finished = .{ .id = work.id, .outcome = switch (kept.?.status) {
                .ok => .ok,
                .tool_error => .tool_error,
                .failed, .too_large => .failed,
                .busy => .busy,
            } } });
            // The core logs a dropped result unless the call ran nothing, as a
            // cancelled call does, so that drop is logged here.
            if (live.reply == null and (kept.?.status == .failed or kept.?.status == .too_large)) debug_trace.logf("mcp-call", "request={d} failed result dropped: its client or command ended first", .{@backingInt(work.id)});
            break;
        }
        // Gone: its client left while it waited, so nothing ran and nothing is owed.
        if (mcp_call.stageOf(&bridge_state, work.id) == null) {
            debug_trace.logf("mcp-call", "request={d} let go: its client left while it waited; nothing ran", .{@backingInt(work.id)});
            break;
        }
        const waited_ms = io_mod.awakeMilliTimestamp() - queued_ms;
        if (waited_ms >= wait_ms) {
            debug_trace.logf("mcp-call", "request={d} waited {d} ms for room; nothing ran", .{ @backingInt(work.id), waited_ms });
            _ = step(.{ .queue_timeout = work.id });
            continue;
        }
        const slice_ms = @min(@as(i64, wait_ms) - waited_ms, wake_safety_poll_ms);
        bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(slice_ms), .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => {},
            error.Canceled => {
                debug_trace.logf("mcp-call", "request={d} left the queue: the bridge stopped; nothing ran", .{@backingInt(work.id)});
                _ = step(.{ .client_gone = work.id });
                break;
            },
        };
    }
    const reply = live.reply;
    const reply_event = live.reply_event;
    bridge.mutex.unlock(io);
    const outcome = reply orelse return;
    const answer: struct { status: wire.Status, reason: ?wire.Reason = null, too_large: bool = false, bytes: []const u8 } = switch (outcome) {
        .ok => .{ .status = .ok, .bytes = kept.?.bytes },
        .tool_error => .{ .status = .tool_error, .bytes = kept.?.bytes },
        // A client from before `too_large` reads it as a failure with these words.
        .failed => .{ .status = .failed, .too_large = kept.?.status == .too_large, .bytes = kept.?.bytes },
        .denied => .{ .status = .denied, .bytes = authorization.deny },
        // Its server had no room (the call's own words), or the queue's wait ran out.
        .busy => .{ .status = .refused, .reason = .busy, .bytes = if (kept) |value| value.bytes else queueFullText(arena, wait_ms) },
        .ended => .{ .status = .refused, .reason = .closed, .bytes = endedText(reply_event, waited_for) },
        .no_turn => .{ .status = .refused, .reason = .unauthorized, .bytes = noTurnText(arena, turn_wait_limit_ms) },
    };
    const delivered = writeReplyAs(stream, .{ .status = answer.status, .reason = answer.reason, .too_large = answer.too_large }, answer.bytes);
    bridge.mutex.lockUncancelable(io);
    _ = step(.{ .reply_done = .{ .id = work.id, .delivery = if (delivered) .delivered else .lost } });
    bridge.mutex.unlock(io);
}

/// What a request that waited its full time in the queue is told.
fn queueFullText(arena: Allocator, wait_ms: u32) []const u8 {
    var text: std.Io.Writer.Allocating = .init(arena);
    fmt_rt.print(&text.writer, "fx already runs {d} fx mcp call requests at once in this process, and this one waited ", .{mcp_call.default_capacity}) catch return queue_full_fallback;
    capability_mod.formatWait(wait_ms, &text.writer) catch return queue_full_fallback;
    text.writer.writeAll(" for one to finish. Nothing ran; run it again when they finish.") catch return queue_full_fallback;
    return text.written();
}

const queue_full_fallback = "fx already runs as many fx mcp call requests as it takes at once, and this one waited too long for room. Nothing ran.";

/// What a request is told when the agent that ran its command has ended: an
/// ACP session that closed, or a subagent's run outside the terminal app.
const agent_ended_text = "The session or run that started this command has ended, so fx can't check this call for it. Nothing ran.";

/// What a request let go while it waited for room or for a turn is told, by
/// the core event that let it go.
fn endedText(event: []const u8, wait: Wait) []const u8 {
    if (std.mem.eql(u8, event, "agent_ended")) return switch (wait) {
        .room => "The session or run that started this command ended while the call waited for room. Nothing ran.",
        .turn => "The session or run that started this command ended while the call waited for a turn of its agent. Nothing ran.",
    };
    const command_ended = std.mem.eql(u8, event, "owner_removed");
    return switch (wait) {
        .room => if (command_ended)
            "The command that ran this call ended while the call waited for room. Nothing ran."
        else
            "fx stopped serving fx mcp call while this call waited for room. Nothing ran.",
        .turn => if (command_ended)
            "The command that ran this call ended while the call waited for a turn of its agent. Nothing ran."
        else
            "fx stopped serving fx mcp call while this call waited for a turn of its agent. Nothing ran.",
    };
}

/// What a request waited for when it was let go.
const Wait = enum { room, turn };

/// One permission check of a request: the capability its agent opened for
/// it, and what the check decided.
const Check = struct {
    /// Null when the agent could not open one; the check then denies.
    capability: ?capability_mod.Capability,
    authorization: capability_mod.Authorization,

    /// Opens the agent's capability with the rows in the follower's group, if
    /// one follows the command, and checks the call. A lookup reads tool
    /// metadata only, like the agent's own toolbox search, so it has no
    /// check to wait for.
    fn run(arena: Allocator, registration: *Registration, request_id: []const u8, operation: wire.Operation) Check {
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        const row = registration.row;
        bridge.mutex.unlock(io);
        const capability = registration.agent.open(arena, .{
            .agent_id = registration.agent.id,
            .row = row,
            .root_user_intent_context = registration.root_user_intent_context,
        }) catch |err| return .{
            .capability = null,
            .authorization = .{ .deny = if (err == error.AgentEnded)
                agent_ended_text
            else
                fmt_rt.allocPrint(arena, "fx could not check this call for its agent: {s}", .{@errorName(err)}) catch "fx could not check this call for its agent." },
        };
        return .{ .capability = capability, .authorization = switch (operation) {
            .call => |value| blk: {
                registration.prompt.lockUncancelable(io);
                defer registration.prompt.unlock(io);
                break :blk capability.authorize(arena, request_id, value.tool, value.arguments_json) catch |err|
                    .{ .deny = arena.print("The permission check for {f} failed: {s}", .{ text_utils.terminalSafe(value.tool), @errorName(err) }) catch "The permission check failed." };
            },
            .list, .search, .help => .{ .allow = .{} },
        } };
    }

    fn decision(self: Check) mcp_call.Decision {
        return switch (self.authorization) {
            .allow => .allow,
            .deny => .deny,
            .needs_turn => .needs_turn,
        };
    }
};

const KeptOutcome = struct {
    status: capability_mod.CallStatus,
    bytes: []const u8,
    /// Whether `bytes` is `bridge.request_allocator`'s, rather than a fixed message.
    owned: bool,

    fn deinit(self: KeptOutcome) void {
        if (self.owned) bridge.request_allocator.free(self.bytes);
    }
};

/// Runs an admitted request's work in an arena of its own, and keeps one
/// copy of its outcome's bytes. The arena goes before the reply is written,
/// so a reply that waits for a slow client holds the result and nothing else
/// of the call (test "a reply that waits for its client holds one copy of
/// its result, and nothing else of the call").
fn runKeepingOutcome(
    capability: capability_mod.Capability,
    request_id: []const u8,
    operation: wire.Operation,
    allowed: @FieldType(capability_mod.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) KeptOutcome {
    var work_state = std.heap.ArenaAllocator.init(bridge.request_allocator);
    defer work_state.deinit();
    const work = work_state.allocator();
    const outcome = runOperation(work, capability, request_id, operation, allowed, cancel) catch |err|
        capability_mod.CallOutcome{ .status = .failed, .bytes = fmt_rt.allocPrint(work, "The MCP call failed: {s}", .{@errorName(err)}) catch "The MCP call failed." };
    const bytes = bridge.request_allocator.dupe(u8, outcome.bytes) catch {
        debug_trace.logf("mcp-call", "request={s} dropped=result bytes={d} reason=no memory to keep it for the reply", .{ request_id, outcome.bytes.len });
        return .{ .status = .failed, .bytes = "fx could not keep the result: out of memory.", .owned = false };
    };
    return .{ .status = outcome.status, .bytes = bytes, .owned = true };
}

/// Runs an admitted request's work: its MCP call, or its lookup.
fn runOperation(
    arena: Allocator,
    capability: capability_mod.Capability,
    request_id: []const u8,
    operation: wire.Operation,
    allowed: @FieldType(capability_mod.Authorization, "allow"),
    cancel: *std.atomic.Value(bool),
) anyerror!capability_mod.CallOutcome {
    if (operation.lookup()) |question| return capability.lookup(arena, question, cancel);
    return capability.call(arena, request_id, operation.call.tool, operation.call.arguments_json, allowed, cancel);
}

/// An agent whose permission check and call the test controls.
const FakeTool = struct {
    agent_id: u32 = 1,
    allow: bool = true,
    /// While set, the permission check answers that it needs a person whom
    /// no one can ask until a turn of the agent starts.
    needs_turn: std.atomic.Value(bool) = .init(false),
    /// Permission checks run, each on a capability opened for its request.
    checks: std.atomic.Value(u32) = .init(0),
    opens: std.atomic.Value(u32) = .init(0),
    /// The permission check ends in an error instead of a decision.
    fail: bool = false,
    /// While set, the permission check waits, as for a prompt.
    gate: std.atomic.Value(bool) = .init(false),
    authorizing: std.atomic.Value(bool) = .init(false),
    calls: std.atomic.Value(u32) = .init(0),
    /// When above zero, a call answers with this many bytes, after it asks
    /// its arena for `work_bytes` more, as a real call's copies do.
    result_bytes: usize = 0,
    work_bytes: usize = 0,
    /// While set, a call runs until it is cancelled, as a long MCP call does.
    long_call: std.atomic.Value(bool) = .init(false),
    calling: std.atomic.Value(bool) = .init(false),
    /// While set, each call waits until it is cleared or the call is cancelled.
    hold: std.atomic.Value(bool) = .init(false),
    /// Calls running now, and the most that ran at once.
    running: std.atomic.Value(u32) = .init(0),
    most_running: std.atomic.Value(u32) = .init(0),
    /// Once set, the agent has ended, and every open fails.
    ended: std.atomic.Value(bool) = .init(false),
    /// What the last open was given as the user's requests, kept by the
    /// test's thread only after the request ends.
    last_intent: [64]u8 = undefined,
    last_intent_len: std.atomic.Value(usize) = .init(0),

    fn open(raw: *anyopaque, arena: Allocator, opening: capability_mod.Opening) anyerror!capability_mod.Capability {
        _ = arena;
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        _ = self.opens.fetchAdd(1, .acq_rel);
        if (self.ended.load(.acquire)) return error.AgentEnded;
        const intent = opening.root_user_intent_context[0..@min(opening.root_user_intent_context.len, self.last_intent.len)];
        @memcpy(self.last_intent[0..intent.len], intent);
        self.last_intent_len.store(intent.len, .release);
        return .{ .context = raw, .authorize_fn = authorize, .call_fn = run, .lookup_fn = lookup };
    }

    fn lookup(raw: *anyopaque, arena: Allocator, question: capability_mod.Lookup, cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = .{ raw, cancel };
        return switch (question) {
            .list, .search, .help => |text| .{ .status = .ok, .bytes = try fmt_rt.allocPrint(arena, "{s} {s}\n", .{ @tagName(question), text }) },
        };
    }

    fn authorize(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8) anyerror!capability_mod.Authorization {
        _ = .{ arena, request_id, tool, arguments_json };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        self.authorizing.store(true, .release);
        while (self.gate.load(.acquire)) io_mod.sleep(5 * std.time.ns_per_ms);
        _ = self.checks.fetchAdd(1, .acq_rel);
        if (self.fail) return error.PermissionCheckFailed;
        if (self.needs_turn.load(.acquire)) return .needs_turn;
        return if (self.allow) .{ .allow = .{} } else .{ .deny = "Denied by the test." };
    }

    fn run(raw: *anyopaque, arena: Allocator, request_id: []const u8, tool: []const u8, arguments_json: []const u8, allowed: @FieldType(capability_mod.Authorization, "allow"), cancel: *std.atomic.Value(bool)) anyerror!capability_mod.CallOutcome {
        _ = .{ request_id, allowed };
        const self: *FakeTool = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(1, .acq_rel);
        self.calling.store(true, .release);
        _ = self.most_running.fetchMax(self.running.fetchAdd(1, .acq_rel) + 1, .acq_rel);
        defer _ = self.running.fetchSub(1, .acq_rel);
        {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            // Tells a test that waits for calls that one started.
            bridge.changed.broadcast(io);
            // `releaseHold` and a cancel each wake this wait (`applyLocked`).
            while (self.hold.load(.acquire) and !cancel.load(.acquire)) {
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return err,
                };
            }
        }
        if (self.long_call.load(.acquire)) {
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            defer bridge.mutex.unlock(io);
            // A cancel sets the flag under the bridge mutex and wakes this wait (`applyLocked`).
            while (!cancel.load(.acquire)) {
                bridge.changed.waitTimeout(io, &bridge.mutex, .{ .duration = .{ .raw = .fromMilliseconds(wake_safety_poll_ms), .clock = .awake } }) catch |err| switch (err) {
                    error.Timeout => {},
                    error.Canceled => return err,
                };
            }
        }
        if (cancel.load(.acquire)) return .{ .status = .failed, .bytes = "Cancelled by the test." };
        if (self.result_bytes > 0) {
            @memset(try arena.alloc(u8, self.work_bytes), 'w');
            const result = try arena.alloc(u8, self.result_bytes);
            @memset(result, 'r');
            return .{ .status = .ok, .bytes = result };
        }
        return .{ .status = .ok, .bytes = try fmt_rt.allocPrint(arena, "{s} {s}\n", .{ tool, arguments_json }) };
    }
};

const client = @import("mcp_call_client.zig");

/// The bytes an allocator holds now, counted from every thread that uses it.
const HeldBytes = struct {
    child: Allocator,
    held: std.atomic.Value(usize) = .init(0),

    fn allocator(self: *HeldBytes) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn grew(self: *HeldBytes, from: usize, to: usize) void {
        if (to >= from) _ = self.held.fetchAdd(to - from, .acq_rel) else _ = self.held.fetchSub(from - to, .acq_rel);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.grew(0, len);
        return memory;
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.grew(memory.len, new_len);
        return true;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.grew(memory.len, new_len);
        return moved;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *HeldBytes = @ptrCast(@alignCast(context));
        self.child.rawFree(memory, alignment, ret_addr);
        self.grew(memory.len, 0);
    }
};

const PendingCall = struct {
    arena_state: std.heap.ArenaAllocator,
    socket_path: []const u8,
    token: mcp_call.Token,
    reply: ?client.Reply = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *PendingCall) void {
        defer {
            self.done.store(true, .release);
            // Wakes a test that waits on the bridge for a call to end.
            const io = io_mod.getIo();
            bridge.mutex.lockUncancelable(io);
            bridge.changed.broadcast(io);
            bridge.mutex.unlock(io);
        }
        self.reply = client.call(self.arena_state.allocator(), io_mod.getIo(), self.socket_path, self.token, .{ .call = .{ .tool = "mcp_s_t", .arguments_json = "{}" } }) catch |err| {
            self.err = err;
            return;
        };
    }
};

const Unfollower = struct {
    registration: *Registration,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *Unfollower) void {
        unfollow(self.registration);
        self.returned.store(true, .release);
    }
};

/// Calls `agentEnded` on its own thread, and says when it returned.
const AgentEnder = struct {
    agent_id: u32,
    returned: std.atomic.Value(bool) = .init(false),

    fn run(self: *AgentEnder) void {
        agentEnded(self.agent_id);
        const io = io_mod.getIo();
        bridge.mutex.lockUncancelable(io);
        defer bridge.mutex.unlock(io);
        self.returned.store(true, .release);
        bridge.changed.broadcast(io);
    }
};
