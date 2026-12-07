//! Multi round-trip requests (2026): one chain of rounds for one
//! tools/call. The host keeps the strings, the requestState and the input
//! requests; this core only decides.
//! A requestState is named by the round whose answer brought it.
//!
//! TLA+ model: `tests/tla/mcp/Mrtr.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Config = struct {
    /// Requests per chain.
    max_requests: u8 = 10,
};

pub const Phase = enum { idle, sent, asking, backoff, done };

pub const Outcome = enum {
    none,
    result,
    /// A JSON-RPC error.
    failure,
    /// No answer: the stream broke after the request went out.
    lost,
    /// A status without a JSON-RPC answer.
    http_failure,
    cancelled,
    rounds_exceeded,
    /// Input requests for a capability the client didn't declare.
    unsupported_input,
    /// An input_required the client can't act on.
    malformed,
};

pub const Answer = union(enum) {
    /// The request ended: a final result, an error, or none.
    ended: Outcome,
    malformed,
    /// `requests` input requests (0 for none), whether a requestState came,
    /// and whether every request is for a declared capability.
    input_required: struct { requests: u8, state: bool, supported: bool },
};

pub const Event = union(enum) {
    start,
    answered: Answer,
    /// The host answered every input request.
    provided,
    backoff_elapsed,
    cancel,
};

pub const Effect = union(enum) {
    /// Send round `round`: echo the requestState of round `state` (0 for
    /// none) and answer `responses` input requests.
    send: struct { round: u8, state: u8, responses: u8 },
    /// Show the round's input requests to the host.
    ask_host,
    arm_backoff: u32,
    deliver: Outcome,
};

pub const Output = struct {
    effect_buffer: [2]Effect = undefined,
    effect_count: usize = 0,
    action: []const u8 = "",
    from: Phase = .idle,
    ignored: bool = false,

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    fn push(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

pub const Chain = struct {
    config: Config,
    phase: Phase = .idle,
    round: u8 = 0,
    /// The round whose answer brought the requestState in hand, 0 for none.
    last_state: u8 = 0,
    requested: u8 = 0,
    supported: bool = true,
    sent_state: u8 = 0,
    responded: u8 = 0,
    outcome: Outcome = .none,
    /// Rounds in a row that carried only a requestState, for the backoff.
    state_only: u8 = 0,

    pub fn init(config: Config) Chain {
        return .{ .config = config };
    }

    pub fn step(c: *Chain, event: Event, out: *Output) void {
        out.* = .{ .from = c.phase };
        switch (event) {
            .start => {
                out.action = "start";
                if (c.phase != .idle) return c.ignore(out);
                c.send(0, out);
            },
            .answered => |answer| {
                out.action = switch (answer) {
                    .ended => "ended",
                    .malformed => "malformed",
                    .input_required => "input_required",
                };
                if (c.phase != .sent) return c.ignore(out);
                switch (answer) {
                    .ended => |o| c.end(o, out),
                    .malformed => c.end(.malformed, out),
                    .input_required => |r| c.inputRequired(r.requests, r.state, r.supported, out),
                }
            },
            .provided => {
                out.action = "provide";
                if (c.phase != .asking) return c.ignore(out);
                c.state_only = 0;
                c.send(c.requested, out);
            },
            .backoff_elapsed => {
                out.action = "backoff_done";
                if (c.phase != .backoff) return c.ignore(out);
                c.send(0, out);
            },
            .cancel => {
                out.action = "cancel";
                if (c.phase != .sent and c.phase != .asking and c.phase != .backoff) return c.ignore(out);
                c.end(.cancelled, out);
            },
        }
    }

    fn inputRequired(c: *Chain, requests: u8, state: bool, supported: bool, out: *Output) void {
        // At least one of the two fields; the parser reports malformed
        // otherwise, but the core doesn't rely on it.
        if (requests == 0 and !state) {
            out.action = "malformed";
            return c.end(.malformed, out);
        }
        c.requested = requests;
        c.supported = supported;
        c.last_state = if (state) c.round else 0;
        if (c.round >= c.config.max_requests) return c.end(.rounds_exceeded, out);
        if (requests > 0 and !supported) return c.end(.unsupported_input, out);
        if (requests > 0) {
            c.phase = .asking;
            return out.push(.ask_host);
        }
        // 50 ms doubling to 250 ms over rounds in a row that carry only
        // a requestState, as rmcp does.
        c.phase = .backoff;
        out.push(.{ .arm_backoff = @min(@as(u32, 250), @as(u32, 50) << @intCast(@min(c.state_only, 3))) });
        c.state_only += 1;
    }

    fn send(c: *Chain, responses: u8, out: *Output) void {
        c.phase = .sent;
        c.round += 1;
        c.sent_state = c.last_state;
        c.responded = responses;
        out.push(.{ .send = .{ .round = c.round, .state = c.sent_state, .responses = responses } });
    }

    fn end(c: *Chain, outcome: Outcome, out: *Output) void {
        c.phase = .done;
        c.outcome = outcome;
        out.push(.{ .deliver = outcome });
    }

    fn ignore(_: *Chain, out: *Output) void {
        out.ignored = true;
    }
};

/// Writes the step as one trace line for machine "mrtr".
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, c: *const Chain, out: *const Output) std.Io.Writer.Error!void {
    try writer.write(.{
        .machine = "mrtr",
        .instance = instance,
        .event = out.action,
        .from = @tagName(out.from),
        .to = @tagName(c.phase),
        .data = &.{
            .{ .name = "ignored", .value = .{ .boolean = out.ignored } },
            .{ .name = "round", .value = .{ .int = c.round } },
            .{ .name = "last_state", .value = .{ .int = c.last_state } },
            .{ .name = "requested", .value = .{ .int = c.requested } },
            .{ .name = "supported", .value = .{ .boolean = c.supported } },
            .{ .name = "sent_state", .value = .{ .int = c.sent_state } },
            .{ .name = "responded", .value = .{ .int = c.responded } },
            .{ .name = "outcome", .value = .{ .string = @tagName(c.outcome) } },
        },
    });
}

// ---------------------------------------------------------------------------
// Tests. The model's invariants are checked after every step of every event
// sequence to a small depth; the ghost `brought` is kept beside the chain.
