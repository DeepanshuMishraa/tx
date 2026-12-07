//! Streamable HTTP (2026) exchange core: one logical request and its
//! attempts. Events are its actions, and effects say what to do next. Pure: no I/O, clock,
//! allocation, or globals.
//!
//! Each `post` effect is a new attempt: a new request, so a new id.
//! The request table never reuses ids, so this core holds none.
//!
//! TLA+ model: `tests/tla/mcp/HttpModern.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");

/// A `tools/call` may change things on the server, so it is never re-sent
/// after a broken stream. Everything else is re-issued.
pub const Kind = enum { call, idempotent };
pub const Phase = enum { idle, posted, relisting, done, lost, failed, cancelled };
/// An attempt's JSON-RPC answer; `mismatch` is -32020 (HeaderMismatch).
pub const Answer = enum { result, failure, mismatch };
pub const Outcome = enum { result, failure, lost, http_failure, cancelled };

pub const Config = struct {
    /// POSTs per request after broken streams, counting the first.
    max_attempts: u8 = 2,
};

pub const Event = union(enum) {
    send,
    answer: Answer,
    /// An HTTP status without a JSON-RPC body.
    http_failure,
    /// The connection or stream broke before the answer.
    stream_broken,
    /// The answer was over the message limit (HTTP-14).
    too_large,
    /// The re-list after -32020 ended, well or not.
    relisted: bool,
    /// The host cancelled, or the request's timeout fired.
    cancel,
};

pub const Effect = union(enum) {
    /// POST a new attempt.
    post,
    /// Re-list the tools before retrying the call.
    relist,
    /// Close the attempt's stream: after its answer, which the server should
    /// have ended it with, or as the cancellation.
    close,
    /// What the caller gets. `maybe_ran`: a lost `tools/call` may have run.
    deliver: struct { outcome: Outcome, maybe_ran: bool },
};

pub const max_effects = 2;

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

pub const Transition = struct {
    event: []const u8,
    from: Phase,
    to: Phase,
    answer: ?Answer = null,
    ok: ?bool = null,
    ignored: bool = false,
    kind: Kind,
    attempts: u8,
    header_retries: u1,
    maybe_ran: bool,
};

pub const Exchange = struct {
    config: Config = .{},
    kind: Kind,
    phase: Phase = .idle,
    attempts: u8 = 0,
    header_retries: u1 = 0,
    maybe_ran: bool = false,

    pub fn init(config: Config, kind: Kind) Exchange {
        std.debug.assert(config.max_attempts > 0);
        return .{ .config = config, .kind = kind };
    }

    pub fn done(x: *const Exchange) bool {
        return switch (x.phase) {
            .done, .lost, .failed, .cancelled => true,
            else => false,
        };
    }

    /// Applies one event. Resets `out` first. An event the model can't take
    /// in this phase (such as an answer after a cancel) changes nothing.
    pub fn step(x: *Exchange, event: Event, out: *Output) void {
        out.* = .{};
        const from = x.phase;
        var ignored = false;
        switch (event) {
            .send => if (x.phase == .idle) {
                x.attempts = 1;
                x.post(out);
            } else {
                ignored = true;
            },
            .answer => |answer| if (x.phase != .posted) {
                ignored = true;
            } else {
                // Nothing more comes for an answered attempt.
                out.push(.close);
                if (answer == .mismatch and x.kind == .call and x.header_retries == 0) {
                    x.phase = .relisting;
                    x.header_retries = 1;
                    out.push(.relist);
                } else {
                    x.finish(.done, if (answer == .result) .result else .failure, out);
                }
            },
            .http_failure => if (x.phase == .posted) x.finish(.failed, .http_failure, out) else {
                ignored = true;
            },
            // Another attempt would only bring the same answer: lost at once.
            .too_large => if (x.phase != .posted) {
                ignored = true;
            } else {
                x.maybe_ran = x.kind == .call;
                x.finish(.lost, .lost, out);
            },
            .stream_broken => if (x.phase != .posted) {
                ignored = true;
            } else if (x.kind == .idempotent and x.attempts < x.config.max_attempts) {
                x.attempts += 1;
                x.post(out);
            } else {
                x.maybe_ran = x.kind == .call;
                x.finish(.lost, .lost, out);
            },
            .relisted => |ok| if (x.phase != .relisting) {
                ignored = true;
            } else if (ok) {
                x.post(out);
            } else {
                x.finish(.done, .failure, out);
            },
            .cancel => if (x.phase == .posted or x.phase == .relisting) {
                // A re-list holds no stream: its answer closed it.
                if (x.phase == .posted) out.push(.close);
                x.finish(.cancelled, .cancelled, out);
            } else {
                ignored = true;
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .from = from,
            .to = x.phase,
            .answer = if (event == .answer) event.answer else null,
            .ok = if (event == .relisted) event.relisted else null,
            .ignored = ignored,
            .kind = x.kind,
            .attempts = x.attempts,
            .header_retries = x.header_retries,
            .maybe_ran = x.maybe_ran,
        };
    }

    fn post(x: *Exchange, out: *Output) void {
        x.phase = .posted;
        out.push(.post);
    }

    fn finish(x: *Exchange, phase: Phase, outcome: Outcome, out: *Output) void {
        x.phase = phase;
        out.push(.{ .deliver = .{ .outcome = outcome, .maybe_ran = x.maybe_ran } });
    }
};

/// Writes the step in `out` as one trace line for machine "http".
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    var fields: [7]trace.Field = undefined;
    var count: usize = 0;
    if (t.answer) |a| {
        fields[count] = .{ .name = "answer", .value = .{ .string = switch (a) {
            .result => "result",
            .failure => "error",
            .mismatch => "mismatch",
        } } };
        count += 1;
    }
    if (t.ok) |ok| {
        fields[count] = .{ .name = "ok", .value = .{ .boolean = ok } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "ignored", .value = .{ .boolean = t.ignored } },
        .{ .name = "kind", .value = .{ .string = @tagName(t.kind) } },
        .{ .name = "attempts", .value = .{ .int = t.attempts } },
        .{ .name = "header_retries", .value = .{ .int = t.header_retries } },
        .{ .name = "maybe_ran", .value = .{ .boolean = t.maybe_ran } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "http",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}
