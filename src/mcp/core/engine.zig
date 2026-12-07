//! The engine's core for one server: its phase and tries in a row, the host's tool list need, and the
//! tool calls the host made to it. A call goes nowhere without the host's
//! permission. A call to a ready server goes out at once; one to any
//! other server waits, goes out the moment the server is ready, and fails
//! with the first start that fails while it waits. A server first
//! starts only when the host needs its tool list
//! or a call waits for it (LazyConnect). After a failure it starts again by
//! itself once its backoff is over, at most `max_attempts` times in a
//! row; the tries start over once it has stayed up for `stable_ms`. After
//! `lost_limit` calls lost in a row with none in flight, the core drops the
//! link, so the next call starts a new one. A step that also starts or
//! restarts the server is traced as a second record. Pure.
//!
//! TLA+ model: `tests/tla/mcp/Engine.tla`.

const std = @import("std");
const request = @import("request.zig");
const trace = @import("../io/trace.zig");

pub const Phase = enum { idle, connecting, ready, backoff, failed };
pub const Handle = u32;
/// Calls one server holds, waiting or in flight: below the server's 32
/// logical requests, so its listing, listen, and detection always find room.
pub const max_calls = 24;

pub const Config = struct {
    /// Tries in a row before the server gives up.
    max_attempts: u8 = 8,
    /// How long a server stays up before its tries start over.
    stable_ms: u32 = 60_000,
    /// How long a ready server may hold nothing before it stops; 0 never.
    idle_ms: u32 = 0,
    /// Calls lost in a row, with the link still up, before the engine drops the link.
    lost_limit: u8 = 2,
};

/// The gate's limits from the idle limit, the only one a host sets. A server
/// that may stop while idle must first stay up no longer than that, so its
/// tries start over before the stop: a shorter idle limit lowers `stable_ms`.
pub fn limitsFor(idle_ms: u32) Config {
    var config: Config = .{ .idle_ms = idle_ms };
    if (idle_ms != 0) config.stable_ms = @min(config.stable_ms, idle_ms);
    return config;
}

pub const Event = union(enum) {
    /// The host called; `allowed` is its permission's answer.
    asked: struct { call: Handle, allowed: bool },
    /// The host needs the tool list.
    need,
    /// The host cancelled a call. One in flight is the server's to end.
    cancel: Handle,
    /// The host reconnects (`keep`: what waits stays) or disconnects.
    drop: struct { keep: bool },
    /// The server is ready.
    up,
    /// The start or the link failed.
    down,
    backoff_over,
    /// The server has been ready for `stable_ms`.
    stable,
    /// The idle timer fired.
    idle_over,
    /// A tool list ended, or its failure did; `ok` says which. Until then the
    /// server is busy with the list and its idle timer waits.
    listed: bool,
    /// The server ended a call in flight, however it ended.
    answered: Handle,
    /// The server ended a call in flight without its answer while its link
    /// stays up, such as a broken HTTP stream.
    lost: Handle,
};

/// How a call ends without its server's answer.
pub const End = enum { denied, failed, cancelled, lost };

pub const Effect = union(enum) {
    /// Start the server: spawn its process, or detect.
    connect,
    /// Hand the call to the server.
    send: Handle,
    /// The call ends here; the host hears how.
    end: struct { call: Handle, end: End },
    /// Hand the tool list need to the server.
    list,
    /// The server gave up: the host hears its tool list failed.
    refuse_need,
    /// The server may start again after this long.
    arm_backoff: u32,
    /// Its tries start over if it is still ready after this long.
    arm_stable: u32,
    /// Stop the server's link. What was in flight on it ended with `end`.
    teardown,
    /// Stop the server if it still holds nothing after this long.
    arm_idle: u32,
    /// Answer the tool list need with the list kept from before an idle stop.
    list_kept,
};

/// The model's state of one server after a step, for the trace.
pub const Projection = struct {
    phase: Phase,
    attempts: u8,
    need: bool,
    waiting: u32,
    sent: u32,
    /// The state of the step's call: 0 none, 1 waiting, 2 sent, 3 done.
    state: u8,
    retry: bool,
    /// A tool list is in flight: the server is busy until it ends.
    listing: bool,
    lost: u8,
};

pub const Output = struct {
    effect_buffer: [max_calls + 4]Effect = undefined,
    effect_count: usize = 0,
    /// The model action; "" for no step at all.
    action: []const u8 = "",
    ignored: bool = false,
    /// The call the step was about, numbered from 1 in the order asked; 0 for none.
    n: u32 = 0,
    /// Set when the step also started or restarted the server: the state before that.
    mid: ?Projection = null,
    /// The model action of the second record: "connect" or "restart".
    mid_action: []const u8 = "connect",

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    fn emit(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

pub const Call = struct {
    used: bool = false,
    handle: Handle = 0,
    n: u32 = 0,
    sent: bool = false,
};

pub const Gate = struct {
    config: Config,
    phase: Phase = .idle,
    attempts: u8 = 0,
    need: bool = false,
    /// Down by a failure: it starts again by itself once its backoff is over.
    retry: bool = false,
    /// Stopped by idle: its last tool list still answers a need.
    kept: bool = false,
    /// A tool list is in flight: the server is busy until it ends, so an idle
    /// timer that fires meanwhile stops nothing.
    listing: bool = false,
    /// Calls lost in a row while the link stayed up (tests/tla/mcp/Engine.tla `lost`).
    lost: u8 = 0,
    calls: [max_calls]Call = @splat(.{}),
    /// The number of the last call asked.
    last: u32 = 0,

    pub fn init(config: Config) Gate {
        return .{ .config = config };
    }

    /// error.TooManyCalls: `max_calls` already wait or are in flight, and
    /// nothing changed.
    pub fn step(s: *Gate, event: Event, out: *Output) error{TooManyCalls}!void {
        switch (event) {
            .asked => |a| {
                const open = for (&s.calls) |*c| {
                    if (!c.used) break c;
                } else if (a.allowed and s.phase != .failed) return error.TooManyCalls else null;
                s.last += 1;
                out.action = "ask";
                out.n = s.last;
                if (!a.allowed) return out.emit(.{ .end = .{ .call = a.call, .end = .denied } });
                if (s.phase == .failed) return out.emit(.{ .end = .{ .call = a.call, .end = .failed } });
                open.?.* = .{ .used = true, .handle = a.call, .n = s.last, .sent = s.phase == .ready };
                if (s.phase == .ready) out.emit(.{ .send = a.call }) else s.connect(out);
            },
            .need => {
                out.action = "need";
                if (s.phase == .idle and s.kept) return ignoreWith(out, .list_kept);
                switch (s.phase) {
                    // The model's Need isn't enabled here; its Relist is: a
                    // list on a ready server goes out now, and the server is
                    // busy until it ends (see `quiet`).
                    .ready => {
                        s.listing = true;
                        out.emit(.list);
                        return;
                    },
                    .failed => return ignoreWith(out, .refuse_need),
                    else => if (s.need) return ignore(out),
                }
                s.need = true;
                s.connect(out);
            },
            .cancel => |handle| {
                out.action = "cancel";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (c.sent) return ignore(out);
                out.emit(.{ .end = .{ .call = handle, .end = .cancelled } });
                c.* = .{};
            },
            .drop => |d| {
                out.action = "drop";
                out.emit(.teardown);
                for (&s.calls) |*c| if (c.used and (c.sent or !d.keep)) {
                    out.emit(.{ .end = .{ .call = c.handle, .end = .cancelled } });
                    c.* = .{};
                };
                s.phase = .idle;
                s.attempts = 0;
                s.lost = 0;
                // A disconnect refuses a waiting tool list need, so the host
                // hears; a reconnect keeps it.
                if (s.need and !d.keep) out.emit(.refuse_need);
                s.need = s.need and d.keep;
                s.retry = false;
                s.kept = false;
                // The link the list was on is gone.
                s.listing = false;
                s.connect(out);
            },
            .up => {
                out.action = "up";
                if (s.phase != .connecting) return ignore(out);
                s.phase = .ready;
                s.lost = 0;
                s.retry = false;
                // One that stopped by idle lists again, so a tool list that
                // changed while it was stopped reaches the catalog.
                const relist = s.kept;
                s.kept = false;
                if (s.need or relist) {
                    out.emit(.list);
                    s.listing = true;
                }
                s.need = false;
                for (&s.calls) |*c| if (c.used and !c.sent) {
                    c.sent = true;
                    out.emit(.{ .send = c.handle });
                };
                // Its tries start over only once it stays up.
                out.emit(.{ .arm_stable = s.config.stable_ms });
                s.armIdle(out);
            },
            .down => {
                out.action = "down";
                if (s.phase != .connecting and s.phase != .ready) return ignore(out);
                s.lost = 0;
                const gave_up = s.attempts >= s.config.max_attempts;
                s.retry = !gave_up;
                s.kept = false;
                // The list went down with the link.
                s.listing = false;
                // A call waits for one start: it fails with this one, and
                // later tries are for later calls.
                for (&s.calls) |*c| if (c.used) {
                    out.emit(.{ .end = .{ .call = c.handle, .end = if (c.sent) .lost else .failed } });
                    c.* = .{};
                };
                if (gave_up) {
                    s.phase = .failed;
                    if (s.need) out.emit(.refuse_need);
                    s.need = false;
                } else {
                    s.phase = .backoff;
                    out.emit(.{ .arm_backoff = request.reconnectDelay(s.attempts -| 1) });
                }
            },
            .backoff_over => {
                out.action = "backoff_over";
                if (s.phase != .backoff) return ignore(out);
                s.phase = .idle;
                s.connect(out);
            },
            .stable => {
                out.action = "stable";
                if (s.phase != .ready or s.attempts == 0) return ignore(out);
                s.attempts = 0;
                s.armIdle(out);
            },
            // Decided at fire time, on the thread that takes the calls: a
            // call that came after the timer was armed keeps it up
            // (`tests/tla/mcp/Engine.tla` IdleEndsNothing). One that hasn't
            // stayed up keeps its tries and waits for `stable`.
            .idle_over => {
                out.action = "idle";
                if (s.phase != .ready or !s.quiet() or s.attempts != 0) return ignore(out);
                out.emit(.teardown);
                s.phase = .idle;
                s.retry = false;
                s.kept = true;
            },
            .answered => |handle| {
                out.action = "answer";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (!c.sent) return ignore(out);
                s.lost = 0;
                c.* = .{};
                if (s.phase == .ready) s.armIdle(out);
            },
            .listed => {
                out.action = "listed";
                if (!s.listing) return ignore(out);
                s.listing = false;
                // The timer arms from the end of the list, not from before it.
                if (s.phase == .ready) s.armIdle(out);
            },
            .lost => |handle| {
                out.action = "lose";
                const c = s.find(handle) orelse return ignore(out);
                out.n = c.n;
                if (!c.sent) return ignore(out);
                c.* = .{};
                if (s.lost < s.config.lost_limit) s.lost += 1;
                s.restartIfLosing(out);
            },
        }
    }

    fn quiet(s: *const Gate) bool {
        // A list in flight is work like a call: stopping the server under it
        // would lose the list, and the host's tool waiter would wait until its
        // deadline.
        if (s.need or s.listing) return false;
        for (s.calls) |c| if (c.used) return false;
        return true;
    }

    fn armIdle(s: *const Gate, out: *Output) void {
        if (s.config.idle_ms > 0 and s.quiet()) out.emit(.{ .arm_idle = s.config.idle_ms });
    }

    /// The model's Connect, when it is enabled: an idle server that something
    /// needs or that went down by a failure, with tries left.
    fn connect(s: *Gate, out: *Output) void {
        if (s.phase != .idle or !(s.demand() or s.retry) or s.attempts >= s.config.max_attempts) return;
        out.mid = s.project(out.n);
        s.phase = .connecting;
        s.attempts += 1;
        out.emit(.connect);
    }

    /// Restarts a link that lost `lost_limit` calls in a row. With no call in
    /// flight, none ends (tests/tla/mcp/Engine.tla `Restart`). A tool list in
    /// flight goes down with the link, as a drop's would; the host hears its
    /// failure from the server, so the gate stops holding it.
    fn restartIfLosing(s: *Gate, out: *Output) void {
        if (s.phase != .ready or s.lost != s.config.lost_limit or s.anySent()) return;
        out.mid = s.project(out.n);
        out.mid_action = "restart";
        out.emit(.teardown);
        s.phase = .idle;
        s.attempts = 0;
        s.lost = 0;
        s.listing = false;
    }

    fn anySent(s: *const Gate) bool {
        for (s.calls) |c| if (c.used and c.sent) return true;
        return false;
    }

    pub fn demand(s: *const Gate) bool {
        if (s.need) return true;
        for (s.calls) |c| if (c.used and !c.sent) return true;
        return false;
    }

    fn find(s: *Gate, handle: Handle) ?*Call {
        for (&s.calls) |*c| if (c.used and c.handle == handle) return c;
        return null;
    }

    pub fn project(s: *const Gate, n: u32) Projection {
        var p: Projection = .{ .phase = s.phase, .attempts = s.attempts, .need = s.need, .waiting = 0, .sent = 0, .state = if (n == 0) 0 else 3, .retry = s.retry, .listing = s.listing, .lost = s.lost };
        for (s.calls) |c| if (c.used) {
            if (c.sent) p.sent += 1 else p.waiting += 1;
            if (c.n == n) p.state = if (c.sent) 2 else 1;
        };
        return p;
    }

    fn ignore(out: *Output) void {
        out.ignored = true;
    }

    fn ignoreWith(out: *Output, effect: Effect) void {
        out.ignored = true;
        out.emit(effect);
    }
};

/// One record per model action: the event's, then "connect" or "restart" when
/// the step also started or restarted the server. Each carries the server's
/// state after it.
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, s: *const Gate, event: Event, out: *const Output) std.Io.Writer.Error!void {
    if (out.action.len == 0) return;
    if (out.mid) |mid| {
        try record(writer, instance, s, event, out, out.action, mid);
        return record(writer, instance, s, event, out, out.mid_action, s.project(out.n));
    }
    try record(writer, instance, s, event, out, out.action, s.project(out.n));
}

fn record(writer: *trace.Writer, instance: []const u8, s: *const Gate, event: Event, out: *const Output, action: []const u8, p: Projection) std.Io.Writer.Error!void {
    try writer.write(.{
        .machine = "engine",
        .instance = instance,
        .event = action,
        .from = "",
        .to = "",
        .data = &.{
            .{ .name = "ignored", .value = .{ .boolean = out.ignored } },
            // TLC's integers are 32-bit; calls stay far below.
            .{ .name = "n", .value = .{ .int = @min(out.n, 1 << 30) } },
            .{ .name = "allowed", .value = .{ .boolean = event == .asked and event.asked.allowed } },
            .{ .name = "keep", .value = .{ .boolean = event == .drop and event.drop.keep } },
            .{ .name = "phase", .value = .{ .int = @backingInt(p.phase) } },
            .{ .name = "attempts", .value = .{ .int = p.attempts } },
            .{ .name = "need", .value = .{ .boolean = p.need } },
            .{ .name = "waiting", .value = .{ .int = p.waiting } },
            .{ .name = "sent", .value = .{ .int = p.sent } },
            .{ .name = "state", .value = .{ .int = p.state } },
            .{ .name = "retry", .value = .{ .boolean = p.retry } },
            .{ .name = "listing", .value = .{ .boolean = p.listing } },
            .{ .name = "max", .value = .{ .int = s.config.max_attempts } },
            .{ .name = "lost", .value = .{ .int = p.lost } },
            .{ .name = "lost_limit", .value = .{ .int = s.config.lost_limit } },
        },
    });
}

// ---- tests ----
