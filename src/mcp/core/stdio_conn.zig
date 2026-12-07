//! The stdio connection core. Events are the client side's actions, `State`
//! is the connection, and
//! effects are what the I/O layer does: spawn, close stdin, signal, arm
//! timers, deliver lines, write. Pure: no I/O, clock, allocation, or globals.
//!
//! Every process gets a new generation. Lines, timers, and exits carry the
//! generation they belong to, so anything from an earlier process is dropped
//! (NoStaleDelivery, SignalsOnTime, NoEarlyRestart).
//!
//! TLA+ model: `tests/tla/mcp/StdioConn.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");

pub const Generation = u32;

pub const State = enum { idle, starting, running, closing, terminating, killing, backoff, failed, stopped };

pub const Era = enum { unknown, modern, legacy };

pub const MessageKind = enum { request, notification, response };

pub const TimerKind = enum { grace, term, backoff };

pub const Signal = enum { term, kill };

pub const Timer = struct {
    kind: TimerKind,
    generation: Generation,
};

pub const Config = struct {
    /// Consecutive failures before the connection is failed.
    max_attempts: u8 = 8,
    /// Wait after closing stdin before SIGTERM, then before SIGKILL.
    grace_ms: u32 = 1_500,
    term_ms: u32 = 1_500,
    /// The backoff doubles from this, up to `backoff_cap_ms`. The I/O
    /// layer adds jitter.
    backoff_ms: u32 = 1_000,
    backoff_cap_ms: u32 = 30_000,
};

pub const Event = union(enum) {
    start_requested,
    spawned,
    spawn_failed,
    /// A valid message line from a process. Invalid lines never get here.
    line_received: Generation,
    /// A line over the limit from a process.
    oversized_line: Generation,
    /// Writing to the current process's stdin failed.
    write_failed,
    process_exited: Generation,
    stop_requested,
    timer_fired: Timer,
    reconnect_requested,
    era_detected: enum { modern, legacy },
    send: MessageKind,
};

pub const Effect = union(enum) {
    spawn: Generation,
    close_stdin: Generation,
    signal: struct { generation: Generation, signal: Signal },
    arm_timer: struct { timer: Timer, after_ms: u32 },
    /// Hand the line to the dispatcher.
    deliver: Generation,
    /// Write the message to the process's stdin.
    write: Generation,
    /// The process is ready for requests.
    ready: Generation,
    /// The process is gone: requests in flight on it end as lost (`transport_lost` in `core/request.zig`).
    lost: Generation,
};

/// The model's variables after a step, for the trace.
pub const Projection = struct {
    generation: Generation,
    attempts: u8,
    era: Era,
    stdin_open: bool,
    stopping: bool,
    errored: bool,
    term_sent: bool,
    kill_sent: bool,
};

/// One model step, written to the trace by `writeTrace`.
pub const Transition = struct {
    event: []const u8,
    from: State,
    to: State,
    /// The model action's parameter: the generation of the line, exit, or timer.
    arg: ?Generation = null,
    timer: ?TimerKind = null,
    kind: ?MessageKind = null,
    /// The event isn't enabled in the model here, so nothing changed.
    ignored: bool = false,
    state: Projection,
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

pub const StepError = error{
    /// Messages can be written only while the connection is running.
    NotRunning,
    /// No responses to a 2026 server. Before detection ends they're allowed:
    /// a 2025 server can ping during `initialize` (STDIO-09).
    ResponseNotAllowed,
    GenerationsExhausted,
};

pub const Conn = struct {
    config: Config,
    state: State = .idle,
    generation: Generation = 0,
    attempts: u8 = 0,
    era: Era = .unknown,
    stdin_open: bool = false,
    stopping: bool = false,
    errored: bool = false,
    term_sent: bool = false,
    kill_sent: bool = false,

    pub fn init(config: Config) Conn {
        std.debug.assert(config.max_attempts > 0);
        return .{ .config = config };
    }

    /// Applies one event. Resets `out` first. Errors leave the connection unchanged.
    pub fn step(conn: *Conn, event: Event, out: *Output) StepError!void {
        out.* = .{};
        const from = conn.state;
        var arg: ?Generation = null;
        var ignored = false;
        switch (event) {
            .start_requested => ignored = !(try conn.start(out)),
            .spawned => ignored = !conn.spawned(out),
            .spawn_failed => ignored = !conn.spawnFailed(out),
            .line_received => |g| {
                arg = g;
                if (g == conn.generation and conn.live()) {
                    conn.attempts = 0;
                    out.push(.{ .deliver = g });
                }
            },
            .oversized_line => |g| {
                arg = g;
                if (g == conn.generation and conn.state == .running) conn.connectionError(out);
            },
            .write_failed => {
                if (conn.state == .running) conn.connectionError(out) else ignored = true;
            },
            .process_exited => |g| {
                arg = g;
                ignored = !conn.exited(g, out);
            },
            .stop_requested => ignored = !conn.stop(out),
            .timer_fired => |timer| {
                arg = timer.generation;
                conn.timerFired(timer, out);
            },
            .reconnect_requested => {
                if (conn.state == .failed) {
                    conn.state = .idle;
                    conn.attempts = 0;
                } else ignored = true;
            },
            .era_detected => |era| {
                if (conn.state == .running and conn.era == .unknown) {
                    conn.era = switch (era) {
                        .modern => .modern,
                        .legacy => .legacy,
                    };
                } else ignored = true;
            },
            .send => |kind| {
                if (conn.state != .running) return error.NotRunning;
                if (kind == .response and conn.era == .modern) return error.ResponseNotAllowed;
                out.push(.{ .write = conn.generation });
            },
        }
        out.transition = .{
            .event = @tagName(event),
            .from = from,
            .to = conn.state,
            .arg = arg,
            .timer = if (event == .timer_fired) event.timer_fired.kind else null,
            .kind = if (event == .send) event.send else null,
            .ignored = ignored,
            .state = conn.projection(),
        };
    }

    fn live(conn: *const Conn) bool {
        return switch (conn.state) {
            .running, .closing, .terminating, .killing => true,
            else => false,
        };
    }

    fn down(conn: *const Conn) bool {
        return switch (conn.state) {
            .idle, .backoff, .failed, .stopped => true,
            else => false,
        };
    }

    fn projection(conn: *const Conn) Projection {
        return .{
            .generation = conn.generation,
            .attempts = conn.attempts,
            .era = conn.era,
            .stdin_open = conn.stdin_open,
            .stopping = conn.stopping,
            .errored = conn.errored,
            .term_sent = conn.term_sent,
            .kill_sent = conn.kill_sent,
        };
    }

    /// Starts on demand, never from backoff. A start after a host stop
    /// is a fresh start, so the failure count resets.
    fn start(conn: *Conn, out: *Output) StepError!bool {
        if (conn.state != .idle and conn.state != .stopped) return false;
        const generation = std.math.add(Generation, conn.generation, 1) catch return error.GenerationsExhausted;
        if (conn.state == .stopped) conn.attempts = 0;
        conn.* = .{ .config = conn.config, .state = .starting, .generation = generation, .attempts = conn.attempts };
        out.push(.{ .spawn = generation });
        return true;
    }

    fn spawned(conn: *Conn, out: *Output) bool {
        if (conn.state != .starting) return false;
        if (conn.stopping) {
            conn.beginClose(out);
        } else {
            conn.state = .running;
            conn.stdin_open = true;
            out.push(.{ .ready = conn.generation });
        }
        return true;
    }

    fn spawnFailed(conn: *Conn, out: *Output) bool {
        if (conn.state != .starting) return false;
        if (conn.stopping) conn.state = .stopped else conn.failure(out);
        return true;
    }

    /// A failed start or an exit the client didn't ask for.
    fn failure(conn: *Conn, out: *Output) void {
        conn.attempts += 1;
        if (conn.attempts >= conn.config.max_attempts) {
            conn.state = .failed;
            return;
        }
        conn.state = .backoff;
        const doubled = @as(u64, conn.config.backoff_ms) << @min(conn.attempts - 1, 32);
        const after_ms: u32 = @intCast(@min(doubled, conn.config.backoff_cap_ms));
        out.push(.{ .arm_timer = .{ .timer = .{ .kind = .backoff, .generation = conn.generation }, .after_ms = after_ms } });
    }

    /// Close stdin first, then wait out the grace period.
    fn beginClose(conn: *Conn, out: *Output) void {
        conn.state = .closing;
        conn.stdin_open = false;
        out.push(.{ .close_stdin = conn.generation });
        out.push(.{ .arm_timer = .{ .timer = .{ .kind = .grace, .generation = conn.generation }, .after_ms = conn.config.grace_ms } });
    }

    /// Kill the process at once, without the polite steps.
    fn connectionError(conn: *Conn, out: *Output) void {
        conn.state = .killing;
        conn.stdin_open = false;
        conn.errored = true;
        conn.kill_sent = true;
        out.push(.{ .close_stdin = conn.generation });
        out.push(.{ .signal = .{ .generation = conn.generation, .signal = .kill } });
    }

    /// The process is reaped. In-flight requests are lost either way.
    fn exited(conn: *Conn, generation: Generation, out: *Output) bool {
        if (generation != conn.generation or !conn.live()) return false;
        conn.stdin_open = false;
        out.push(.{ .lost = generation });
        if (conn.stopping) conn.state = .stopped else conn.failure(out);
        return true;
    }

    fn stop(conn: *Conn, out: *Output) bool {
        if (conn.stopping or conn.state == .stopped) return false;
        conn.stopping = true;
        if (conn.state == .running) {
            conn.beginClose(out);
        } else if (conn.down()) {
            conn.state = .stopped;
        }
        return true;
    }

    /// A timer from an earlier process, or one that fires in
    /// another state, changes nothing.
    fn timerFired(conn: *Conn, timer: Timer, out: *Output) void {
        if (timer.generation != conn.generation) return;
        switch (timer.kind) {
            .grace => if (conn.state == .closing) {
                conn.state = .terminating;
                conn.term_sent = true;
                out.push(.{ .signal = .{ .generation = conn.generation, .signal = .term } });
                out.push(.{ .arm_timer = .{ .timer = .{ .kind = .term, .generation = conn.generation }, .after_ms = conn.config.term_ms } });
            },
            .term => if (conn.state == .terminating) {
                conn.state = .killing;
                conn.kill_sent = true;
                out.push(.{ .signal = .{ .generation = conn.generation, .signal = .kill } });
            },
            .backoff => if (conn.state == .backoff) {
                conn.state = .idle;
            },
        }
    }
};

/// Writes the step in `out` as one trace line for machine "stdio".
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    const t = out.transition orelse return;
    const s = t.state;
    var fields: [13]trace.Field = undefined;
    var count: usize = 0;
    if (t.arg) |g| {
        fields[count] = .{ .name = "arg", .value = .{ .int = g } };
        count += 1;
    }
    if (t.timer) |kind| {
        fields[count] = .{ .name = "timer", .value = .{ .string = @tagName(kind) } };
        count += 1;
    }
    if (t.kind) |kind| {
        fields[count] = .{ .name = "kind", .value = .{ .string = @tagName(kind) } };
        count += 1;
    }
    const projected = [_]trace.Field{
        .{ .name = "ignored", .value = .{ .boolean = t.ignored } },
        .{ .name = "gen", .value = .{ .int = s.generation } },
        .{ .name = "attempts", .value = .{ .int = s.attempts } },
        .{ .name = "era", .value = .{ .string = @tagName(s.era) } },
        .{ .name = "stdin_open", .value = .{ .boolean = s.stdin_open } },
        .{ .name = "stopping", .value = .{ .boolean = s.stopping } },
        .{ .name = "errored", .value = .{ .boolean = s.errored } },
        .{ .name = "term_sent", .value = .{ .boolean = s.term_sent } },
        .{ .name = "kill_sent", .value = .{ .boolean = s.kill_sent } },
    };
    @memcpy(fields[count..][0..projected.len], &projected);
    count += projected.len;
    var effect_names: [max_effects][]const u8 = undefined;
    for (out.effects(), 0..) |effect, index| effect_names[index] = @tagName(effect);
    try writer.write(.{
        .machine = "stdio",
        .instance = instance,
        .event = t.event,
        .from = @tagName(t.from),
        .to = @tagName(t.to),
        .effects = effect_names[0..out.effect_count],
        .data = fields[0..count],
    });
}
