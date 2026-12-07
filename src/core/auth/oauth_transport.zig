const std = @import("std");
const secret = @import("secret.zig");

const Allocator = std.mem.Allocator;

pub const Method = enum {
    get,
    post_form,
    post_json,
};

/// How long a request without its own deadline may take, in milliseconds,
/// in the transport fx sends sign-in requests through (`builtins/gateway.zig`).
pub const default_request_timeout_ms: i64 = 15_000;

pub const Request = struct {
    method: Method,
    url: []const u8,
    payload: ?[]const u8 = null,
    /// Optional preformatted Authorization value, borrowed for this request.
    authorization: ?[]const u8 = null,
    /// Optional DPoP proof header value, borrowed for this request.
    dpop: ?[]const u8 = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    deadline: ?std.Io.Clock.Timestamp = null,
    /// Overrides the transport's response size limit for a request whose
    /// body is expected to be larger than an OAuth response.
    max_response_bytes: ?usize = null,
    /// Set on a refresh's requests, from its token request until it saves the
    /// new tokens. Once sent, `Cancellable` never cuts one off: an issuer
    /// that rotates refresh tokens has retired the stored one by the time it
    /// answers, so a dropped answer would sign out every fx process that
    /// shares the sign-in. Only the request's deadline ends it.
    outlives_cancel: bool = false,
    /// Set by a `Cancellable` with `cancel_until_sent` on a request that
    /// `outlives_cancel`. The transport ends the request at a cancel only
    /// until it starts to send.
    send_gate: ?*SendGate = null,
};

/// Decides, once, whether a cancel or the send of a refresh's request wins.
/// A cancel claims the gate only while no send has started, and a send claims
/// it only while no cancel has, so a request is never cut off after it starts
/// to send, and never sent after its cancel won.
pub const SendGate = struct {
    cancel_flag: *std.atomic.Value(bool),
    state: std.atomic.Value(State) = .init(.waiting),

    const State = enum(u8) { waiting, sending, cancelled };

    /// Returns true when a set cancel flag ends the request before its send.
    pub fn cancelBeforeSend(self: *SendGate) bool {
        if (!self.cancel_flag.load(.seq_cst)) return false;
        return self.state.cmpxchgStrong(.waiting, .cancelled, .seq_cst, .seq_cst) == null;
    }

    /// Called before the first byte of the request is written.
    pub fn beginSend(self: *SendGate) error{Cancelled}!void {
        if (self.state.cmpxchgStrong(.waiting, .sending, .seq_cst, .seq_cst) != null) return error.Cancelled;
    }

    /// True once a cancel ended the request before its send.
    pub fn cancelled(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .cancelled;
    }

    /// True once the request started to send.
    fn sent(self: *const SendGate) bool {
        return self.state.load(.seq_cst) == .sending;
    }
};

pub const Disposition = enum {
    accepted,
    rejected,
};

pub const Response = struct {
    /// `accepted` only for a 200.
    disposition: Disposition,
    /// Owned bytes allocated with the allocator passed to `Provider.execute`.
    body: []u8,
    /// The HTTP status, or 0 when the transport doesn't say. A caller that
    /// takes any 2xx, as an RFC 7009 revocation does, reads it.
    status: u16 = 0,
    /// Optional `DPoP-Nonce` response header, owned by `Response`.
    dpop_nonce: ?[]u8 = null,
    /// Optional `Date` response header, owned by `Response`.
    date_header: ?[]u8 = null,

    pub fn deinit(self: *Response, alloc: Allocator) void {
        secret.zeroAndFree(alloc, self.body);
        if (self.dpop_nonce) |nonce| secret.zeroAndFree(alloc, nonce);
        if (self.date_header) |date| alloc.free(date);
        self.* = .{
            .disposition = .rejected,
            .body = &.{},
        };
    }

    /// Transfers ownership of `body` to the caller.
    pub fn takeBody(self: *Response) []u8 {
        const body = self.body;
        self.body = &.{};
        return body;
    }
};

pub const ExecuteFn = *const fn (
    ?*anyopaque,
    Allocator,
    Request,
) anyerror!Response;

pub const Provider = struct {
    context: ?*anyopaque = null,
    execute_fn: ExecuteFn,

    pub fn execute(self: Provider, alloc: Allocator, request: Request) !Response {
        return self.execute_fn(self.context, alloc, request);
    }
};

/// Sends every request through `inner` with `cancel_flag` set, so the owner
/// of a background request can stop it. A request that `outlives_cancel` is
/// not sent once cancelled, and runs to the end once sent. With
/// `cancel_until_sent`, the cancel also ends such a request while it has not
/// started to send (`SendGate`). Once one such request has started to send,
/// the refresh's later ones, such as Grok's userinfo request, ignore the
/// cancel too: the issuer has already retired the stored refresh token, so
/// the refresh must run to its end and save the new one. It carries one
/// refresh, so make one for each. Must outlive the requests it sends.
pub const Cancellable = struct {
    inner: Provider,
    cancel_flag: *std.atomic.Value(bool),
    cancel_until_sent: bool = false,
    refresh_sent: std.atomic.Value(bool) = .init(false),

    pub fn provider(self: *Cancellable) Provider {
        return .{ .context = self, .execute_fn = execute };
    }

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *Cancellable = @ptrCast(@alignCast(raw.?));
        if (request.outlives_cancel) return self.executeRefresh(alloc, request);
        var bounded = request;
        bounded.cancel_flag = self.cancel_flag;
        return self.inner.execute(alloc, bounded);
    }

    fn executeRefresh(self: *Cancellable, alloc: Allocator, request: Request) !Response {
        if (self.refresh_sent.load(.seq_cst)) return self.inner.execute(alloc, request);
        if (self.cancel_flag.load(.seq_cst)) return error.Cancelled;
        if (!self.cancel_until_sent) {
            self.refresh_sent.store(true, .seq_cst);
            return self.inner.execute(alloc, request);
        }
        var gate: SendGate = .{ .cancel_flag = self.cancel_flag };
        defer if (gate.sent()) self.refresh_sent.store(true, .seq_cst);
        var gated = request;
        gated.send_gate = &gate;
        return self.inner.execute(alloc, gated);
    }
};

fn unavailable(
    _: ?*anyopaque,
    _: Allocator,
    _: Request,
) !Response {
    return error.OAuthTransportUnavailable;
}

/// Stands in for an issuer whose refresh sends two requests, as Grok's token
/// and userinfo requests do. The cancel comes during the first request,
/// before or after it starts to send. Like the real transport, a gate or a
/// cancel flag on a request ends it at a cancel.
const TwoRequestRefresh = struct {
    cancel: *std.atomic.Value(bool),
    cancel_before_send: bool = false,
    calls: usize = 0,

    fn execute(raw: ?*anyopaque, alloc: Allocator, request: Request) !Response {
        const self: *TwoRequestRefresh = @ptrCast(@alignCast(raw.?));
        self.calls += 1;
        if (self.calls == 1 and self.cancel_before_send) self.cancel.store(true, .seq_cst);
        if (request.send_gate) |gate| {
            if (gate.cancelBeforeSend()) return error.Cancelled;
            try gate.beginSend();
        }
        if (request.cancel_flag) |flag| if (flag.load(.seq_cst)) return error.Cancelled;
        if (self.calls == 1) self.cancel.store(true, .seq_cst);
        return .{ .disposition = .accepted, .body = try alloc.dupe(u8, if (self.calls == 1) "tokens" else "account") };
    }
};

pub const unavailable_provider = Provider{
    .execute_fn = unavailable,
};
