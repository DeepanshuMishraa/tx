//! Request lifecycle core. Each step reports one transition for the trace.
//!
//! Pure: no I/O, no clock, no allocation, no globals. The caller owns the slot
//! storage, runs the returned effects, and turns armed timers into
//! `timer_fired` events.
//!
//! A finished request leaves the table. Because ids are never reused,
//! any issued id that is no longer in the table is done, so late and
//! duplicate messages for it are recognized and ignored. Responses without an
//! id can't be correlated; the I/O layer logs them and the request still
//! ends through its timeout.
//!
//! A line the client refused that names no request has no request to end, so the requests in
//! flight when it came wait for their own timers, which can be minutes. `refused_line` gives each
//! normal one a short deadline instead, its grace (`Timeouts.refused_ms`). A line on a connection
//! that carries every request (stdio) is about all of them. A line on one request's stream (an HTTP
//! SSE event) is about that request alone, and another request keeps its own timers. One timer
//! covers the requests a line finds without a grace: it ends them one at a time as `malformed`, with a cancel
//! signal, unless an answer or progress for the request's own token came first. When the last
//! request that holds a line lets go of it, by ending or by progress, the table says
//! `disarm_refused` for that line, so the timers armed for refused lines never outnumber the
//! requests that hold one, however many lines and progress notifications come.
//!
//! TLA+ model: `tests/tla/mcp/Request.tla` (RefusedLine, GraceExpired, ProgressClears, and
//! `TimersBounded`).

const std = @import("std");
const trace = @import("../io/trace.zig");
const wire = @import("../protocol/wire.zig");

/// Request ids are allocated from 1 and never reused on a connection.
/// A request's progress token equals its id, which keeps tokens unique among
/// active requests.
pub const Id = wire.RequestId;

/// A listen (`subscriptions/listen`) has no timeouts, and a
/// server's `notifications/cancelled` ends it.
pub const Kind = enum { normal, initialize, listen };

/// The model's status of an id.
pub const Status = enum { unused, inflight, done };

pub const Outcome = enum {
    none,
    result,
    peer_error,
    cancelled,
    timed_out,
    lost,
    /// The grace of a refused line that named no request ran out with the request still silent.
    malformed,
    /// A listen the server ended with `notifications/cancelled`.
    ended,

    /// The outcome's name in the trace.
    pub fn modelName(outcome: Outcome) []const u8 {
        return switch (outcome) {
            .peer_error => "error",
            else => @tagName(outcome),
        };
    }
};

pub const PeerResponse = enum {
    result,
    peer_error,

    pub fn modelName(response: PeerResponse) []const u8 {
        return switch (response) {
            .result => "result",
            .peer_error => "error",
        };
    }
};

/// The default timeouts. The idle timer is re-armed by the request's own progress;
/// the hard timer never is.
pub const Timeouts = struct {
    idle_ms: u32 = 60_000,
    hard_ms: u32 = 600_000,
    reset_idle_on_progress: bool = true,
    /// A start, from detection to ready, gets this long: the server cuts
    /// the probe and initialize's hard timeout to what is left.
    start_ms: u32 = 30_000,
    /// A token refresh gets this long; one with no answer by then fails
    /// and keeps the tokens.
    refresh_ms: u32 = 30_000,
    /// After a refused line that names no request, a normal request still in flight gets this
    /// long to be answered, or to show progress, before it ends as malformed. An engine option
    /// only: the host's configuration does not set it, so tests and labs can shorten it.
    refused_ms: u32 = 30_000,
};

/// Reconnect delays double from 1 s up to 30 s.
pub fn reconnectDelay(attempt: u32) u32 {
    return @min(@as(u32, 30_000), @as(u32, 1000) << @intCast(@min(attempt, 5)));
}

/// A `refused` timer is not a request's: its id is 0 and its generation is the refused line's number.
pub const TimerKind = enum { idle, hard, refused };

pub const Timer = struct {
    id: Id,
    kind: TimerKind,
    /// Idle timers are re-armed on progress, and only the newest generation
    /// counts. Hard timers always have generation 0.
    generation: u32,
};

pub const Event = union(enum) {
    send: Kind,
    response_received: struct { id: Id, response: PeerResponse },
    cancel_requested: Id,
    timer_fired: Timer,
    transport_lost: Id,
    progress_received: struct { token: Id, value: f64 },
    server_cancel_received: Id,
    /// The host holds a question from this server, which a 2025 server
    /// asks outside the request, so the request's idle timer waits for it.
    idle_paused: Id,
    /// The questions are answered; a full idle period starts.
    idle_resumed: Id,
    /// The client refused a line that names no request: bytes that are not UTF-8, JSON nested too
    /// deep, a line whose id comes after what could not be read, or no JSON at all. The payload is
    /// the request whose stream carried the line, when it came on one request's stream, as an HTTP
    /// SSE event does: the line is about that request alone. It is null for a connection that
    /// carries every request, as stdio does: the line is about all of them.
    refused_line: ?Id,
};

pub const Effect = union(enum) {
    /// Write the request message with this id and progress token.
    write_request: struct { id: Id, kind: Kind },
    /// Signal cancellation the transport's way: `notifications/cancelled` on
    /// stdio and 2025 HTTP, closing the stream on 2026 HTTP.
    send_cancel: Id,
    /// Hand the outcome to the caller. Happens exactly once per request.
    deliver: struct { id: Id, outcome: Outcome },
    arm_timer: struct { timer: Timer, after_ms: u32 },
    disarm_timers: Id,
    /// No request in flight holds the grace of refused line `epoch` any more, so its timer is
    /// stale: drop it. Only a refused timer has this generation (`Timer.generation`).
    disarm_refused: u32,
};

/// The id's model state after a step: outcome, delivered, cancelSent, and
/// progress (the number of accepted progress notifications).
pub const Projection = struct {
    outcome: Outcome,
    delivered: u8,
    cancel_sent: bool,
    progress: u32,
};

/// One model step, written to the trace by `writeTrace`.
pub const Transition = struct {
    /// The model action, in snake_case.
    event: []const u8,
    id: Id,
    from: Status,
    to: Status,
    kind: ?Kind = null,
    response: ?PeerResponse = null,
    /// Present while the id's state is known: in flight, or finishing now.
    state: ?Projection = null,
};

pub const max_effects = 4;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    transition: ?Transition = null,

    pub fn effects(output: *const Output) []const Effect {
        return output.effect_buffer[0..output.effect_count];
    }

    fn push(output: *Output, effect: Effect) void {
        std.debug.assert(output.effect_count < max_effects);
        output.effect_buffer[output.effect_count] = effect;
        output.effect_count += 1;
    }
};

pub const Slot = struct {
    used: bool = false,
    id: Id = 0,
    kind: Kind = .normal,
    progress_count: u32 = 0,
    last_progress: f64 = 0,
    idle_generation: u32 = 0,
    /// No idle timer runs, only the hard one.
    idle_paused: bool = false,
    /// The number of the refused line that gave this request its grace; 0 when it has none.
    refused_epoch: u32 = 0,
};

pub const StepError = error{
    /// Every slot holds a request in flight.
    TooManyInFlight,
    /// The client never cancels initialize.
    InitializeNotCancellable,
    IdsExhausted,
};

pub const Table = struct {
    slots: []Slot,
    timeouts: Timeouts,
    next_id: Id = 1,
    /// Refused lines that gave a request a grace.
    refused_epoch: u32 = 0,

    /// `slots` is caller-owned storage; its length is the in-flight limit.
    pub fn init(slots: []Slot, timeouts: Timeouts) Table {
        @memset(slots, .{});
        return .{ .slots = slots, .timeouts = timeouts };
    }

    pub fn status(table: *const Table, id: Id) Status {
        if (id == 0 or id >= table.next_id) return .unused;
        return if (table.indexOf(id) != null) .inflight else .done;
    }

    /// The progress notifications accepted for `id` while it is in flight.
    pub fn progressCount(table: *const Table, id: Id) u32 {
        const index = table.indexOf(id) orelse return 0;
        return table.slots[index].progress_count;
    }

    /// How many normal requests are in flight: the ones a refused line gives a grace. A listen and initialize get none.
    pub fn normalInFlightCount(table: *const Table) usize {
        var count: usize = 0;
        for (table.slots) |slot| count += @intFromBool(slot.used and slot.kind == .normal);
        return count;
    }

    /// Applies one event. Resets `out` first. Errors leave the table unchanged.
    pub fn step(table: *Table, event: Event, out: *Output) StepError!void {
        out.* = .{};
        switch (event) {
            .send => |kind| try table.send(kind, out),
            .response_received => |r| table.respond(r.id, r.response, out),
            .cancel_requested => |id| try table.cancel(id, out),
            .timer_fired => |timer| table.timerFired(timer, out),
            .transport_lost => |id| table.lose(id, out),
            .progress_received => |p| table.progressReceived(p.token, p.value, out),
            .server_cancel_received => |id| table.serverCancel(id, out),
            .idle_paused => |id| table.pauseIdle(id, true, out),
            .idle_resumed => |id| table.pauseIdle(id, false, out),
            .refused_line => |scope| table.refusedLine(scope, out),
        }
    }

    fn indexOf(table: *const Table, id: Id) ?usize {
        for (table.slots, 0..) |slot, index| {
            if (slot.used and slot.id == id) return index;
        }
        return null;
    }

    fn send(table: *Table, kind: Kind, out: *Output) StepError!void {
        const index = for (table.slots, 0..) |slot, i| {
            if (!slot.used) break i;
        } else return error.TooManyInFlight;
        const id = table.next_id;
        if (id > wire.max_request_id) return error.IdsExhausted;
        table.next_id = id + 1;
        table.slots[index] = .{ .used = true, .id = id, .kind = kind, .idle_generation = 1 };
        out.push(.{ .write_request = .{ .id = id, .kind = kind } });
        if (kind != .listen) {
            out.push(.{ .arm_timer = .{ .timer = .{ .id = id, .kind = .idle, .generation = 1 }, .after_ms = table.timeouts.idle_ms } });
            out.push(.{ .arm_timer = .{ .timer = .{ .id = id, .kind = .hard, .generation = 0 }, .after_ms = table.timeouts.hard_ms } });
        }
        out.transition = .{
            .event = "send",
            .id = id,
            .from = .unused,
            .to = .inflight,
            .kind = kind,
            .state = projection(table.slots[index]),
        };
    }

    /// Ends the request in `index` and frees its slot.
    fn finish(table: *Table, index: usize, event: []const u8, outcome: Outcome, signal_cancel: bool, out: *Output) void {
        const slot = table.slots[index];
        table.slots[index] = .{};
        if (signal_cancel) out.push(.{ .send_cancel = slot.id });
        out.push(.{ .disarm_timers = slot.id });
        table.releaseRefusal(slot.refused_epoch, out);
        out.push(.{ .deliver = .{ .id = slot.id, .outcome = outcome } });
        out.transition = .{
            .event = event,
            .id = slot.id,
            .from = .inflight,
            .to = .done,
            .kind = slot.kind,
            .state = .{ .outcome = outcome, .delivered = 1, .cancel_sent = signal_cancel, .progress = slot.progress_count },
        };
    }

    /// Whether a request in flight still holds the grace of refused line `epoch`.
    fn holdsRefusal(table: *const Table, epoch: u32) bool {
        for (table.slots) |slot| if (slot.used and slot.refused_epoch == epoch) return true;
        return false;
    }

    /// A request let go of refused line `epoch`'s grace, by ending or by showing progress. When it
    /// was the last holder the line's timer has nothing left to end, so it is dropped now: the
    /// timers armed for refused lines never outnumber the requests that hold one.
    fn releaseRefusal(table: *const Table, epoch: u32, out: *Output) void {
        if (epoch != 0 and !table.holdsRefusal(epoch)) out.push(.{ .disarm_refused = epoch });
    }

    /// A step that changes nothing: the model's ignore branches.
    fn ignore(table: *const Table, event: []const u8, id: Id, out: *Output) void {
        const current = table.status(id);
        out.transition = .{
            .event = event,
            .id = id,
            .from = current,
            .to = current,
            .state = if (table.indexOf(id)) |index| projection(table.slots[index]) else null,
        };
    }

    /// Only a request in flight takes a response; late, duplicate,
    /// and unknown-id responses are ignored.
    fn respond(table: *Table, id: Id, response: PeerResponse, out: *Output) void {
        if (table.indexOf(id)) |index| {
            table.finish(index, "response_received", switch (response) {
                .result => .result,
                .peer_error => .peer_error,
            }, false, out);
        } else {
            table.ignore("response_received", id, out);
        }
        out.transition.?.response = response;
    }

    /// A cancel signal goes only to a request believed in flight.
    fn cancel(table: *Table, id: Id, out: *Output) StepError!void {
        const index = table.indexOf(id) orelse return table.ignore("cancel_requested", id, out);
        if (table.slots[index].kind == .initialize) return error.InitializeNotCancellable;
        table.finish(index, "cancel_requested", .cancelled, true, out);
    }

    /// A server's cancel ends only a listen in flight.
    fn serverCancel(table: *Table, id: Id, out: *Output) void {
        const index = table.indexOf(id) orelse return table.ignore("server_cancel_received", id, out);
        if (table.slots[index].kind != .listen) return table.ignore("server_cancel_received", id, out);
        table.finish(index, "server_cancel_received", .ended, false, out);
    }

    /// A current timer ends the request as a local timeout.
    /// Initialize times out without a cancel signal. A
    /// listen arms none, so any timer for it is stale.
    fn timerFired(table: *Table, timer: Timer, out: *Output) void {
        if (timer.kind == .refused) return table.graceFired(timer.generation, out);
        const index = table.indexOf(timer.id) orelse return table.ignore("timer_fired", timer.id, out);
        const slot = table.slots[index];
        if (slot.kind == .listen or (timer.kind == .idle and timer.generation != slot.idle_generation)) {
            return table.ignore("timer_fired", timer.id, out);
        }
        table.finish(index, "timer_fired", .timed_out, slot.kind != .initialize, out);
    }

    /// A line that names no request gives every normal request it is about that is in flight and
    /// has no grace one: the same deadline for all of them, behind one timer. It is about every
    /// request when `scope` is null, and about `scope` alone when it came on that request's stream:
    /// another request keeps its own timers. A request that has a grace keeps it: a later line
    /// neither extends it nor arms another timer. initialize and a listen get none, and a request
    /// sent later is not in flight yet.
    fn refusedLine(table: *Table, scope: ?Id, out: *Output) void {
        const shown = if (scope) |id| table.status(id) else Status.unused;
        out.transition = .{ .event = "refused_line", .id = scope orelse 0, .from = shown, .to = shown };
        const epoch = table.refused_epoch +| 1;
        var fresh = false;
        for (table.slots) |*slot| {
            if (!slot.used or slot.kind != .normal or slot.refused_epoch != 0) continue;
            if (scope) |id| if (slot.id != id) continue;
            slot.refused_epoch = epoch;
            fresh = true;
        }
        if (!fresh) return;
        table.refused_epoch = epoch;
        out.push(.{ .arm_timer = .{
            .timer = .{ .id = 0, .kind = .refused, .generation = epoch },
            .after_ms = table.timeouts.refused_ms,
        } });
    }

    /// The grace of refused line `epoch` ran out: the first request that still holds it ends as
    /// malformed, with a cancel signal. While others hold it the timer is armed again at once,
    /// so a step ends one request. A request that was answered, or showed progress, no longer
    /// holds it, and a timer with nothing left to end is stale.
    fn graceFired(table: *Table, epoch: u32, out: *Output) void {
        const index = for (table.slots, 0..) |slot, i| {
            if (slot.used and slot.refused_epoch == epoch) break i;
        } else return;
        table.finish(index, "grace_expired", .malformed, true, out);
        for (table.slots) |slot| {
            if (!slot.used or slot.refused_epoch != epoch) continue;
            out.push(.{ .arm_timer = .{ .timer = .{ .id = 0, .kind = .refused, .generation = epoch }, .after_ms = 0 } });
            break;
        }
    }

    /// Pausing makes the armed idle timer stale, and resuming arms a
    /// new one; the hard timer is untouched. Time is abstract in the model, so
    /// neither is a transition.
    fn pauseIdle(table: *Table, id: Id, pause: bool, out: *Output) void {
        const index = table.indexOf(id) orelse return;
        const slot = &table.slots[index];
        if (slot.kind == .listen or slot.idle_paused == pause) return;
        slot.idle_paused = pause;
        slot.idle_generation +%= 1;
        if (!pause) out.push(.{ .arm_timer = .{
            .timer = .{ .id = slot.id, .kind = .idle, .generation = slot.idle_generation },
            .after_ms = table.timeouts.idle_ms,
        } });
    }

    fn lose(table: *Table, id: Id, out: *Output) void {
        const index = table.indexOf(id) orelse return table.ignore("transport_lost", id, out);
        table.finish(index, "transport_lost", .lost, false, out);
    }

    /// Progress counts only for a request in flight and only
    /// when the value increases. Accepted progress re-arms the idle timer.
    fn progressReceived(table: *Table, token: Id, value: f64, out: *Output) void {
        const index = table.indexOf(token) orelse return table.ignore("progress_received", token, out);
        const slot = &table.slots[index];
        if (slot.progress_count > 0 and !(value > slot.last_progress)) {
            return table.ignore("progress_received", token, out);
        }
        slot.progress_count +|= 1;
        slot.last_progress = value;
        // A request that shows progress for its own token is working, so the line that gave it a
        // grace says nothing about it. Its own timers go on.
        const held = slot.refused_epoch;
        slot.refused_epoch = 0;
        table.releaseRefusal(held, out);
        if (table.timeouts.reset_idle_on_progress and slot.kind != .listen and !slot.idle_paused) {
            slot.idle_generation +%= 1;
            out.push(.{ .arm_timer = .{
                .timer = .{ .id = slot.id, .kind = .idle, .generation = slot.idle_generation },
                .after_ms = table.timeouts.idle_ms,
            } });
        }
        out.transition = .{
            .event = "progress_received",
            .id = slot.id,
            .from = .inflight,
            .to = .inflight,
            .state = projection(slot.*),
        };
    }
};

fn projection(slot: Slot) Projection {
    return .{ .outcome = .none, .delivered = 0, .cancel_sent = false, .progress = slot.progress_count };
}

/// Writes the step in `out` as one trace line for machine "request".
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    var fields: [7]trace.Field = undefined;
    var count: usize = 0;
    fields[count] = .{ .name = "id", .value = .{ .int = @intCast(t.id) } };
    count += 1;
    if (t.kind) |kind| {
        fields[count] = .{ .name = "kind", .value = .{ .string = @tagName(kind) } };
        count += 1;
    }
    if (t.response) |response| {
        fields[count] = .{ .name = "response", .value = .{ .string = response.modelName() } };
        count += 1;
    }
    if (t.state) |state| {
        fields[count] = .{ .name = "outcome", .value = .{ .string = state.outcome.modelName() } };
        fields[count + 1] = .{ .name = "delivered", .value = .{ .int = state.delivered } };
        fields[count + 2] = .{ .name = "cancel_sent", .value = .{ .boolean = state.cancel_sent } };
        fields[count + 3] = .{ .name = "progress", .value = .{ .int = state.progress } };
        count += 4;
    }
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "request",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}

// ---- a line the client refused that names no request: the grace ----
//
// A refused line gives every normal request it is about that is in flight and has no grace one, with
// one timer for them all (`refused_line` step, id 0, or the stream's request for an SSE event); the timer's firing ends the first request that holds its
// number as `malformed` with a cancel signal (`grace_expired` step) and, while others hold it,
// arms the same timer again at once. tests/tla/mcp/Request.tla states the rules: RefusedLine,
// GraceExpired, ProgressClears and the invariants that go with them.
