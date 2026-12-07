//! Streamable HTTP with 2025 sessions, client side, one endpoint. Each event
//! is one action, or a client action followed by the client actions it makes
//! enabled right away (posting queued requests and opening the listening
//! stream once a session is ready). Every action taken is one trace record.
//!
//! The host keeps the strings: the session id and each stream's last event
//! id. This core only decides what goes out.
//!
//! TLA+ model: `tests/tla/mcp/HttpLegacy.tla`.

const std = @import("std");
const request = @import("request.zig");
const trace = @import("../io/trace.zig");

pub const Id = request.Id;

pub const Phase = enum { start, initializing, ready, failed, closed };
pub const Listen = enum { off, open, waiting, none };
pub const State = enum { idle, posted, broken, resuming, queued, done };
pub const Outcome = enum { none, result, lost, failed, cancelled };

pub const Config = struct {
    /// Resumes per request stream.
    max_resumes: u8 = 2,
    /// The wait before resuming when the server sent no `retry`.
    default_retry_ms: u32 = 1000,
    /// Whether to open the listening GET stream.
    listen: bool = true,
    /// The listening stream reconnects after 1 s doubling to 30 s, at most
    /// this many times in a row, then waits for the host.
    max_listen_attempts: u8 = 8,
};

pub const Request = struct {
    used: bool = false,
    id: Id = 0,
    state: State = .idle,
    /// The session it went out in, 0 for none.
    session: u32 = 0,
    posts: u8 = 0,
    after_404: bool = false,
    has_event: bool = false,
    resumes: u8 = 0,
    /// The stream's `retry`, if the server sent one.
    retry_ms: ?u32 = null,
    outcome: Outcome = .none,
};

pub const Event = union(enum) {
    /// The host connects: initialize goes out.
    start,
    /// The host sends request `id`.
    send: Id,
    /// initialize was answered; `session` says whether it assigned an id.
    initialize_answered: struct { session: bool },
    /// initialize failed, a 404 included: it carried no session id.
    initialize_failed,
    /// An SSE event with an id (or a `retry`) on `id`'s stream.
    event_seen: struct { id: Id, has_id: bool, retry_ms: ?u32 },
    answered: Id,
    /// The stream broke before the answer.
    broke: Id,
    /// The answer was over the message limit (LHTTP-11).
    too_large: Id,
    /// A status without a JSON-RPC answer, other than a session 404.
    refused: Id,
    /// A 404 to a POST or resume that carried a session id.
    expired: Id,
    /// The retry wait for `id` is over.
    resume_due: Id,
    cancel: Id,
    /// The listening GET was answered 405.
    listen_refused,
    /// The listening stream broke; the server's `retry`, if it sent one.
    listen_broke: ?u32,
    /// The listening GET was answered 404 with a session id.
    listen_expired,
    /// The listening stream received an event, so reconnects start over.
    listen_event,
    listen_due,
    close,
};

pub const Effect = union(enum) {
    /// POST initialize without a session id.
    post_initialize,
    /// POST notifications/initialized in the new session.
    post_initialized,
    /// POST request `id` in the current session.
    post: Id,
    /// POST notifications/cancelled for `id`.
    post_cancel: Id,
    /// GET `id`'s stream with its Last-Event-ID.
    get_resume: Id,
    arm_resume: struct { id: Id, after_ms: u32 },
    open_listen,
    close_listen,
    arm_listen: u32,
    /// DELETE the session.
    delete,
    deliver: struct { id: Id, outcome: Outcome },
};

/// One model action, for the trace.
pub const Transition = struct {
    action: []const u8,
    id: Id = 0,
    from: Phase,
    to: Phase,
    /// Accepted where the model's action is disabled; nothing changed.
    ignored: bool = false,
};

pub const max_effects = 96;
pub const max_transitions = 72;

pub const Output = struct {
    effect_buffer: [max_effects]Effect = undefined,
    effect_count: usize = 0,
    transition_buffer: [max_transitions]Transition = undefined,
    transition_count: usize = 0,
    /// Each transition's state after it, for the trace.
    after: [max_transitions]Snapshot = undefined,

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    pub fn transitions(out: *const Output) []const Transition {
        return out.transition_buffer[0..out.transition_count];
    }

    fn push(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

/// The state a trace record shows: the session, and the stepped request.
pub const Snapshot = struct {
    sid: u32,
    listen: Listen,
    deleted: bool,
    request: ?Request,
};

pub const StepError = error{ TooManyRequests, UnknownRequest, AlreadySent };

pub const Session = struct {
    config: Config,
    requests: []Request,
    phase: Phase = .start,
    sid: u32 = 0,
    next_sid: u32 = 1,
    listen: Listen = .off,
    deleted: bool = false,
    listen_attempts: u8 = 0,

    pub fn init(requests: []Request, config: Config) Session {
        for (requests) |*r| r.* = .{};
        return .{ .config = config, .requests = requests };
    }

    pub fn find(s: *Session, id: Id) ?*Request {
        for (s.requests) |*r| if (r.used and r.id == id) return r;
        return null;
    }

    pub fn step(s: *Session, event: Event, out: *Output) StepError!void {
        out.* = .{};
        switch (event) {
            .start => {
                if (s.phase != .start) return s.ignore("start", 0, out);
                const from = s.phase;
                s.phase = .initializing;
                out.push(.post_initialize);
                s.record("start", 0, from, out);
            },
            .send => |id| {
                if (s.find(id) != null) return error.AlreadySent;
                if (s.phase == .failed or s.phase == .closed) {
                    out.push(.{ .deliver = .{ .id = id, .outcome = .failed } });
                    return s.ignore("post", id, out);
                }
                const r = for (s.requests) |*r| {
                    if (!r.used) break r;
                } else return error.TooManyRequests;
                r.* = .{ .used = true, .id = id };
                if (s.phase == .ready) s.post(r, out) else {
                    r.state = .queued;
                    s.record("hold", id, s.phase, out);
                }
            },
            .initialize_answered => |a| {
                if (s.phase != .initializing) return s.ignore("init_answered", 0, out);
                const from = s.phase;
                s.phase = .ready;
                if (a.session) {
                    s.sid = s.next_sid;
                    s.next_sid += 1;
                } else s.sid = 0;
                if (s.listen == .open or s.listen == .waiting) out.push(.close_listen);
                if (s.listen != .none) s.listen = .off;
                out.push(.post_initialized);
                s.record(if (a.session) "init_answered_with_id" else "init_answered_without_id", 0, from, out);
                // The client actions this enables, taken at once.
                for (s.requests) |*r| if (r.used and r.state == .queued) s.post(r, out);
                s.openListen(out);
            },
            .initialize_failed => {
                if (s.phase != .initializing) return s.ignore("init_failed", 0, out);
                const from = s.phase;
                s.phase = .failed;
                s.endAll(.failed, out);
                if (s.listen == .open or s.listen == .waiting) out.push(.close_listen);
                if (s.listen != .none) s.listen = .off;
                s.record("init_failed", 0, from, out);
            },
            .event_seen => |e| {
                const r = s.find(e.id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("event", e.id, out);
                if (e.retry_ms) |ms| r.retry_ms = ms;
                // A `retry` alone is no event id: nothing the model sees changes.
                if (!e.has_id) return;
                r.has_event = true;
                s.record("event", e.id, s.phase, out);
            },
            .answered => |id| {
                const r = s.find(id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("answer", id, out);
                s.end(r, .result, out);
                s.record("answer", id, s.phase, out);
            },
            .broke => |id| {
                const r = s.find(id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("break", id, out);
                if (r.has_event and r.resumes < s.config.max_resumes) {
                    r.state = .broken;
                    out.push(.{ .arm_resume = .{ .id = id, .after_ms = r.retry_ms orelse s.config.default_retry_ms } });
                } else s.end(r, .lost, out);
                s.record("break", id, s.phase, out);
            },
            // Resuming would only bring the same answer: lost at once.
            .too_large => |id| {
                const r = s.find(id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("too_large", id, out);
                s.end(r, .lost, out);
                s.record("too_large", id, s.phase, out);
            },
            .refused => |id| {
                const r = s.find(id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("refused", id, out);
                s.end(r, if (r.state == .posted) .failed else .lost, out);
                s.record("refused", id, s.phase, out);
            },
            .expired => |id| {
                const r = s.find(id) orelse return error.UnknownRequest;
                if (r.state != .posted and r.state != .resuming) return s.ignore("expired", id, out);
                // A 404 without a session id is a plain failure.
                if (r.session == 0) {
                    s.end(r, if (r.state == .posted) .failed else .lost, out);
                    return s.record("refused", id, s.phase, out);
                }
                s.inferEnd(r.session, out);
                const from = s.phase;
                if (r.state == .resuming or r.after_404) {
                    s.end(r, if (r.state == .resuming) .lost else .failed, out);
                } else {
                    r.state = .queued;
                    r.after_404 = true;
                }
                s.sawEnd(r.session, out);
                s.record("expired", id, from, out);
                // A 404 for an older session starts no new one, so the request
                // goes out again in the current session right away.
                if (r.state == .queued and s.phase == .ready) s.post(r, out);
            },
            .resume_due => |id| {
                const r = s.find(id) orelse return s.ignore("resume_due", id, out);
                if (r.state != .broken) return s.ignore("resume_due", id, out);
                if (s.phase == .ready and r.session == s.sid) {
                    r.state = .resuming;
                    r.resumes += 1;
                    out.push(.{ .get_resume = id });
                } else s.end(r, .lost, out);
                s.record("resume_due", id, s.phase, out);
            },
            .cancel => |id| {
                const r = s.find(id) orelse return s.ignore("cancel", id, out);
                if (r.state == .idle or r.state == .done) return s.ignore("cancel", id, out);
                if (r.state != .queued and s.phase == .ready and r.session == s.sid) out.push(.{ .post_cancel = id });
                s.end(r, .cancelled, out);
                s.record("cancel", id, s.phase, out);
            },
            .listen_refused => {
                if (s.listen != .open) return s.ignore("listen_refused", 0, out);
                s.listen = .none;
                s.record("listen_refused", 0, s.phase, out);
            },
            .listen_broke => |retry| {
                if (s.listen != .open) return s.ignore("listen_broke", 0, out);
                s.listen = .waiting;
                s.record("listen_broke", 0, s.phase, out);
                // Give up after too many reconnects in a row; the model
                // never forces ListenDue.
                if (s.listen_attempts < s.config.max_listen_attempts) {
                    const backoff = request.reconnectDelay(s.listen_attempts);
                    out.push(.{ .arm_listen = retry orelse backoff });
                    s.listen_attempts += 1;
                }
            },
            .listen_expired => {
                if (s.listen != .open or s.sid == 0) return s.ignore("listen_expired", 0, out);
                s.inferEnd(s.sid, out);
                const from = s.phase;
                s.listen = .off;
                s.sawEnd(s.sid, out);
                s.record("listen_expired", 0, from, out);
            },
            .listen_event => s.listen_attempts = 0,
            .listen_due => {
                if (s.listen != .waiting) return s.ignore("listen_due", 0, out);
                s.listen = .off;
                s.record("listen_due", 0, s.phase, out);
                s.openListen(out);
            },
            .close => {
                if (s.phase != .start and s.phase != .initializing and s.phase != .ready) return s.ignore("close", 0, out);
                const from = s.phase;
                // A 404 for the current session always starts a new one, so a
                // ready session's id is live.
                s.deleted = s.phase == .ready and s.sid != 0;
                if (s.deleted) out.push(.delete);
                s.phase = .closed;
                s.endAll(.cancelled, out);
                if (s.listen == .open or s.listen == .waiting) out.push(.close_listen);
                if (s.listen != .none) s.listen = .off;
                s.record("close", 0, from, out);
            },
        }
    }

    fn post(s: *Session, r: *Request, out: *Output) void {
        const from = s.phase;
        r.state = .posted;
        r.session = s.sid;
        r.posts += 1;
        r.has_event = false;
        r.resumes = 0;
        r.retry_ms = null;
        out.push(.{ .post = r.id });
        s.record("post", r.id, from, out);
    }

    fn openListen(s: *Session, out: *Output) void {
        if (!s.config.listen or s.phase != .ready or s.listen != .off) return;
        s.listen = .open;
        out.push(.open_listen);
        s.record("listen_open", 0, s.phase, out);
    }

    /// For the trace: the server ended `session` before the 404 that shows it,
    /// which is the model's EndSession. A 404 for the ready session is the
    /// first sign; an older session's end was seen before, and while a new
    /// session starts, so was the current one's.
    fn inferEnd(s: *Session, session: u32, out: *Output) void {
        if (session == s.sid and s.phase == .ready) s.record("end_session", 0, s.phase, out);
    }

    /// A 404 carrying session `session`: re-initialize when it is the current
    /// one and no re-initialize is under way.
    fn sawEnd(s: *Session, session: u32, out: *Output) void {
        if (session != s.sid or s.phase != .ready) return;
        s.phase = .initializing;
        out.push(.post_initialize);
    }

    fn end(_: *Session, r: *Request, outcome: Outcome, out: *Output) void {
        r.state = .done;
        r.outcome = outcome;
        out.push(.{ .deliver = .{ .id = r.id, .outcome = outcome } });
    }

    fn endAll(s: *Session, outcome: Outcome, out: *Output) void {
        for (s.requests) |*r| switch (r.state) {
            .posted, .broken, .resuming, .queued => s.end(r, outcome, out),
            else => {},
        };
    }

    /// Frees the slots of requests that ended, after the host read their outcomes.
    pub fn sweep(s: *Session) void {
        for (s.requests) |*r| if (r.used and r.state == .done) {
            r.* = .{};
        };
    }

    fn record(s: *Session, action: []const u8, id: Id, from: Phase, out: *Output) void {
        out.transition_buffer[out.transition_count] = .{ .action = action, .id = id, .from = from, .to = s.phase };
        out.after[out.transition_count] = .{ .sid = s.sid, .listen = s.listen, .deleted = s.deleted, .request = if (id == 0) null else if (s.find(id)) |r| r.* else null };
        out.transition_count += 1;
    }

    fn ignore(s: *Session, action: []const u8, id: Id, out: *Output) void {
        s.record(action, id, s.phase, out);
        out.transition_buffer[out.transition_count - 1].ignored = true;
    }
};

/// Writes each action in `out` as a trace line for machine "http_legacy".
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, out: *const Output) std.Io.Writer.Error!void {
    for (out.transitions(), 0..) |t, i| {
        const a = out.after[i];
        var fields: [11]trace.Field = undefined;
        var n: usize = 0;
        fields[n] = .{ .name = "id", .value = .{ .int = @intCast(t.id) } };
        n += 1;
        fields[n] = .{ .name = "ignored", .value = .{ .boolean = t.ignored } };
        n += 1;
        fields[n] = .{ .name = "sid", .value = .{ .int = a.sid } };
        n += 1;
        fields[n] = .{ .name = "listen", .value = .{ .string = @tagName(a.listen) } };
        n += 1;
        fields[n] = .{ .name = "deleted", .value = .{ .boolean = a.deleted } };
        n += 1;
        if (a.request) |r| {
            fields[n] = .{ .name = "st", .value = .{ .string = @tagName(r.state) } };
            fields[n + 1] = .{ .name = "req_sid", .value = .{ .int = r.session } };
            fields[n + 2] = .{ .name = "posts", .value = .{ .int = r.posts } };
            fields[n + 3] = .{ .name = "after404", .value = .{ .boolean = r.after_404 } };
            fields[n + 4] = .{ .name = "ev", .value = .{ .boolean = r.has_event } };
            fields[n + 5] = .{ .name = "resumes", .value = .{ .int = r.resumes } };
            n += 6;
        }
        try writer.write(.{
            .machine = "http_legacy",
            .instance = instance,
            .event = t.action,
            .from = @tagName(t.from),
            .to = @tagName(t.to),
            .data = fields[0..n],
        });
    }
}

// ---------------------------------------------------------------------------
// Tests. Each property of the model is checked after every step of every
// event sequence to a small depth, against a test server that only does what
// the model's server may do.
