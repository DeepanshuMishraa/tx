//! Streamable HTTP I/O: each request runs as its own task on
//! `std.http.Client`, the client tx already uses, reads a JSON body or an SSE
//! stream, and posts what it finds to one queue the host reads with `next`.
//! Cancelling a request cancels its task, which closes the stream.
//! Redirects aren't followed: a 3xx is an HTTP failure the host reports.
//! 2025 sessions also use GET and DELETE, the `Mcp-Session-Id` response
//! header, and SSE event ids and `retry`; 2026 ignores them. OAuth adds
//! rejected requests, with their challenge, and `fetch` for any other URL.

const std = @import("std");
const Io = std.Io;
const lines = @import("lines.zig");
const Bell = @import("bell.zig").Bell;
const sse = @import("../protocol/sse.zig");
const http_headers = @import("../protocol/http_headers.zig");
const wire = @import("../protocol/wire.zig");
const elicitation_url = @import("../protocol/elicitation_url.zig");
const Budget = @import("budget.zig").Budget;
const Read = @import("budget.zig").Read;
const host_api = @import("../host.zig");

pub const Options = struct {
    url: []const u8,
    /// Headers the host configured for every request, such as an API key.
    headers: []const std.http.Header = &.{},
    /// The proxies and the send path the host gives this server.
    proxy: host_api.Proxy = .{},
    /// The largest JSON body or SSE event.
    max_message: usize = @import("limits.zig").max_message_bytes,
    max_in_flight: usize = 32,
    /// Rung after each post, for a host that reads many clients.
    bell: ?*Bell = null,
    /// Once the client has sent nothing for this long, the connections it
    /// kept are closed rather than used again: a network can drop one that
    /// sat idle without either end hearing of it, and a request sent on it
    /// would wait out its timeout.
    max_idle_ms: u32 = 60_000,
    /// Loads the client's trusted roots before a TLS request, supplied by
    /// the host. Null uses std's system store alone.
    prepare_tls: ?PrepareTls = null,
};

pub const PrepareTls = *const fn (*std.http.Client, std.Uri) anyerror!void;

pub const Method = enum { post, get, delete };

pub const Ending = enum {
    /// The body or stream was read to its end.
    complete,
    /// 202 Accepted with no body.
    accepted,
    /// A status with no JSON-RPC message in the body.
    http_failure,
    /// A 2xx JSON body that is not a JSON-RPC message tx can read: the server answered, but what
    /// it sent is not a valid message. The request failed like `http_failure`, with other words.
    unreadable,
    /// The connection or stream broke.
    broken,
    /// A message was over `max_message`, so the rest of the stream was left
    /// unread. Asking for it again would bring the same message.
    too_large,
    /// 401, or 403 with a `WWW-Authenticate` challenge: the server
    /// didn't take the request.
    rejected,
};

/// What `next` returns. Slices stay valid until the next `next`.
pub const Incoming = union(enum) {
    /// A JSON-RPC message in the answer to request `key`, with the answer's
    /// status, and the SSE event's id and `retry` when it set them.
    message: struct { key: u64, status: u16, bytes: []const u8, message: wire.Message, event_id: ?[]const u8, retry_ms: ?u32 },
    /// An SSE event on `key`'s stream whose data `wire.decode` refused with `err`, as a client
    /// would a line a stdio server wrote: it may answer the request, or be anything else. It
    /// carries the event's id and `retry` too.
    refused: struct { key: u64, err: wire.DecodeError, bytes: []const u8, event_id: ?[]const u8, retry_ms: ?u32 },
    /// An SSE event on `key`'s stream with an id or `retry` but no JSON-RPC
    /// message, such as a priming event.
    mark: struct { key: u64, event_id: ?[]const u8, retry_ms: ?u32 },
    /// The answer to `key` carried an `Mcp-Session-Id` header.
    session: struct { key: u64, id: []const u8 },
    /// The answer to `key` is an event stream: its head arrived, so the
    /// server holds the stream open.
    opened: u64,
    /// Request `key` ended. Nothing more comes for it. A rejected one carries
    /// its `WWW-Authenticate` values, joined.
    /// `bytes` is the length of the body an `unreadable` ending could not read, 0 for any other.
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]const u8, bytes: u32 = 0 },
    /// The answer to `fetch` request `key`: status 0 when none came. `media`
    /// is its Content-Type, "" for none; `challenge` its `WWW-Authenticate`
    /// values, joined.
    fetched: struct { key: u64, status: u16, body: []const u8, location: ?[]const u8, media: []const u8, challenge: ?[]const u8 },
    timeout,
};

pub const Error = error{ InvalidUrl, TooManyInFlight, ConcurrencyUnavailable } || std.mem.Allocator.Error || Io.Cancelable;

const Posted = union(enum) {
    event: struct { key: u64, status: u16, data: ?[]u8, event_id: ?[]u8, retry_ms: ?u32 },
    session: struct { key: u64, id: []u8 },
    opened: u64,
    ended: struct { key: u64, status: u16, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 },
    fetched: struct { key: u64, status: u16 = 0, body: ?[]u8 = null, location: ?[]u8 = null, media: ?[]u8 = null, challenge: ?[]u8 = null },

    fn free(p: Posted, gpa: std.mem.Allocator) void {
        switch (p) {
            .event => |e| {
                if (e.data) |d| gpa.free(d);
                if (e.event_id) |i| gpa.free(i);
            },
            .session => |s| gpa.free(s.id),
            .ended => |e| if (e.challenge) |c| gpa.free(c),
            .fetched => |f| {
                if (f.body) |b| gpa.free(b);
                if (f.location) |l| gpa.free(l);
                if (f.media) |m| gpa.free(m);
                if (f.challenge) |c| gpa.free(c);
            },
            .opened => {},
        }
    }
};

/// Requests that may wait for a slot past `max_in_flight`. With 32 in
/// flight that is the server's whole request table.
const waiting_room = 32;

/// One request and its copies, from `send` or `fetch` until it ends.
const Slot = struct {
    state: enum { free, waiting, running } = .free,
    key: u64 = 0,
    /// The order requests came in: the oldest waiting one starts first.
    order: u64 = 0,
    arena: std.heap.ArenaAllocator,
    future: Io.Future(void) = undefined,
    method: Method = .post,
    body: ?[]u8 = null,
    headers: []std.http.Header = &.{},
    /// A fetch's URL and content type; null for a request to the server.
    fetch: ?struct { uri: std.Uri, content_type: []u8 } = null,
};

pub const Client = struct {
    io: Io,
    gpa: std.mem.Allocator,
    options: Options,
    uri: std.Uri,
    http: std.http.Client,
    queue: Io.Queue(Posted),
    queue_buffer: [64]Posted = undefined,
    slots: []Slot,
    running: usize = 0,
    sent: u64 = 0,
    /// Rung after each post, as is the shared `bell` if any. `next` waits on
    /// this one, so a timed wait starts no task and never takes a ring meant
    /// for another server.
    own: Bell = undefined,
    /// What the last `next` returned, freed on the next one.
    held: ?Posted = null,
    /// Bytes of messages posted and not yet taken: at most one largest
    /// message, so a fast server waits instead of growing tx.
    budget: Budget,
    /// When a request last started or ended, in the awake clock's
    /// milliseconds; under `used_lock`.
    last_used_ms: i64 = 0,
    /// Why the last request could not load its trusted roots
    /// (`Options.prepare_tls`), or null when it loaded them; under `used_lock`.
    roots_error: ?anyerror = null,
    used_lock: Io.Mutex = .init,

    /// `options.url` must outlive the client.
    pub fn init(c: *Client, io: Io, gpa: std.mem.Allocator, options: Options) Error!void {
        const slots = try gpa.alloc(Slot, options.max_in_flight + waiting_room);
        for (slots) |*s| s.* = .{ .arena = .init(gpa) };
        c.* = .{
            .io = io,
            .gpa = gpa,
            .options = options,
            .uri = parseUrl(options.url) catch {
                gpa.free(slots);
                return error.InvalidUrl;
            },
            .http = .{ .allocator = gpa, .io = io, .http_proxy = options.proxy.http, .https_proxy = options.proxy.https },
            .queue = undefined,
            .slots = slots,
            .budget = .{ .max = options.max_message },
        };
        c.queue = .init(&c.queue_buffer);
        c.own.init(io);
    }

    pub fn deinit(c: *Client) void {
        for (c.slots) |*s| {
            if (s.state == .running) s.future.cancel(c.io);
            s.arena.deinit();
        }
        c.release();
        // What nobody read.
        var leftover: [1]Posted = undefined;
        while ((c.queue.get(c.io, &leftover, 0) catch 0) == 1) leftover[0].free(c.gpa);
        c.http.deinit();
        c.gpa.free(c.slots);
        c.budget.deinit(c.gpa);
    }

    /// Sends a request with `body` (POST only) and `headers`, both copied.
    /// `key` names it in what `next` returns. Past `max_in_flight` it waits
    /// for one to end, in order.
    pub fn send(c: *Client, key: u64, method: Method, body: ?[]const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer slot.state = .free;
        const a = slot.arena.allocator();
        const all = try a.alloc(std.http.Header, headers.len + c.options.headers.len);
        for (headers, 0..) |h, i| all[i] = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        @memcpy(all[headers.len..], c.options.headers);
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    /// One request to any `url` (OAuth discovery, registration, tokens), with
    /// `body` and `headers` copied and none of the server's configured headers.
    /// The status, the body up to 1 MiB, and `Location` come back as
    /// `fetched`; redirects aren't followed.
    pub fn fetch(c: *Client, key: u64, method: Method, url: []const u8, body: ?[]const u8, content_type: []const u8, headers: []const std.http.Header) Error!void {
        const slot = try c.claim(key, method);
        errdefer slot.state = .free;
        const a = slot.arena.allocator();
        const uri = try parseUrl(try a.dupe(u8, url));
        const all = try a.alloc(std.http.Header, headers.len);
        for (headers, all) |h, *o| o.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
        slot.headers = all;
        slot.body = if (body) |b| try a.dupe(u8, b) else null;
        slot.fetch = .{ .uri = uri, .content_type = try a.dupe(u8, content_type) };
        if (c.running < c.options.max_in_flight) try c.start(slot);
    }

    /// A free slot for request `key`, its arena emptied, waiting to start.
    fn claim(c: *Client, key: u64, method: Method) Error!*Slot {
        const slot = for (c.slots) |*s| {
            if (s.state == .free) break s;
        } else return error.TooManyInFlight;
        _ = slot.arena.reset(.retain_capacity);
        c.sent += 1;
        slot.* = .{ .state = .waiting, .key = key, .order = c.sent, .method = method, .arena = slot.arena };
        return slot;
    }

    fn start(c: *Client, slot: *Slot) error{ConcurrencyUnavailable}!void {
        slot.future = c.io.concurrent(task, .{ c, slot }) catch return error.ConcurrencyUnavailable;
        slot.state = .running;
        c.running += 1;
    }

    fn task(c: *Client, slot: *const Slot) void {
        if (slot.fetch) |f|
            c.fetchTask(slot.key, slot.method, f.uri, slot.body, f.content_type, slot.headers)
        else
            c.exchange(slot.key, slot.method, slot.body, slot.headers);
    }

    /// A request ended: the oldest waiting one takes its place. One that
    /// can't be started waits for the next.
    fn startWaiting(c: *Client) void {
        if (c.running >= c.options.max_in_flight) return;
        var oldest: ?*Slot = null;
        for (c.slots) |*s| {
            if (s.state == .waiting and (oldest == null or s.order < oldest.?.order)) oldest = s;
        }
        if (oldest) |s| c.start(s) catch {};
    }

    /// Closes request `key`'s stream, if it is still open. Nothing more comes for it.
    pub fn cancel(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state != .free and s.key == key) {
            // One still waiting never went out.
            if (s.state == .running) {
                s.future.cancel(c.io);
                c.running -= 1;
            }
            s.state = .free;
        };
        c.startWaiting();
    }

    /// The next message, mark, or ending, waiting at most `timeout_ms` (forever when null).
    pub fn next(c: *Client, timeout_ms: ?u32) Error!Incoming {
        const deadline = if (timeout_ms) |ms| now(c.io) + ms else null;
        while (true) {
            if (c.poll()) |incoming| return incoming;
            const left: ?u32 = if (deadline) |d| @intCast(@max(0, d - now(c.io))) else null;
            if (left == 0) return .timeout;
            try c.own.wait(left);
        }
    }

    /// What is already queued, without waiting; null when nothing is.
    pub fn poll(c: *Client) ?Incoming {
        c.release();
        var one: [1]Posted = undefined;
        while ((c.queue.get(c.io, &one, 0) catch 0) == 1) {
            c.giveBack(one[0]);
            if (c.take(one[0])) |incoming| return incoming;
        }
        return null;
    }

    /// What a posted item means to the host; null for one to skip, already freed.
    fn take(c: *Client, posted: Posted) ?Incoming {
        switch (posted) {
            .event => |e| {
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                if (e.data) |data| if (wire.decode(data)) |message| return .{ .message = .{
                    .key = e.key,
                    .status = e.status,
                    .bytes = data,
                    .message = message,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } } else |err| if (data.len > 0) return .{ .refused = .{
                    .key = e.key,
                    .err = err,
                    .bytes = data,
                    .event_id = e.event_id,
                    .retry_ms = e.retry_ms,
                } };
                if (e.event_id == null and e.retry_ms == null) {
                    c.release();
                    return null;
                }
                return .{ .mark = .{ .key = e.key, .event_id = e.event_id, .retry_ms = e.retry_ms } };
            },
            .session => |s| {
                if (!c.inFlight(s.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.held = posted;
                return .{ .session = .{ .key = s.key, .id = s.id } };
            },
            .opened => |key| {
                if (!c.inFlight(key)) return null;
                c.held = posted;
                return .{ .opened = key };
            },
            .ended => |e| {
                // A request that was cancelled may still have said it ended.
                if (!c.inFlight(e.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(e.key);
                c.held = posted;
                return .{ .ended = .{ .key = e.key, .status = e.status, .how = e.how, .challenge = e.challenge, .bytes = e.bytes } };
            },
            .fetched => |f| {
                if (!c.inFlight(f.key)) {
                    posted.free(c.gpa);
                    return null;
                }
                c.settle(f.key);
                c.held = posted;
                return .{ .fetched = .{ .key = f.key, .status = f.status, .body = f.body orelse "", .location = f.location, .media = f.media orelse "", .challenge = f.challenge } };
            },
        }
    }

    /// The task for `key` is done: its slot is free again.
    fn settle(c: *Client, key: u64) void {
        for (c.slots) |*s| if (s.state == .running and s.key == key) {
            s.future.await(c.io);
            s.state = .free;
            c.running -= 1;
        };
        c.startWaiting();
    }

    fn inFlight(c: *const Client, key: u64) bool {
        for (c.slots) |s| if (s.state == .running and s.key == key) return true;
        return false;
    }

    fn release(c: *Client) void {
        if (c.held) |held| {
            var rest = held;
            // An event's data buffer is kept for the next.
            switch (rest) {
                .event => |*e| if (e.data) |d| {
                    c.budget.recycle(c.io, c.gpa, d);
                    e.data = null;
                },
                else => {},
            }
            rest.free(c.gpa);
        }
        c.held = null;
    }

    /// The budget's share of `posted`: its message's bytes.
    fn giveBack(c: *Client, posted: Posted) void {
        switch (posted) {
            .event => |e| if (e.data) |d| c.budget.give(c.io, d.len),
            else => {},
        }
    }

    fn put(c: *Client, posted: Posted) Io.Cancelable!void {
        c.queue.putOne(c.io, posted) catch |err| {
            c.giveBack(posted);
            posted.free(c.gpa);
            return switch (err) {
                error.Canceled => error.Canceled,
                error.Closed => unreachable, // the queue is never closed
            };
        };
        c.own.ring();
        if (c.options.bell) |b| b.ring();
    }

    /// One request, start to end. Every way out says how it ended, except a cancel.
    fn exchange(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) void {
        const ending = c.run(key, method, body, headers) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .ended = .{ .key = key, .status = ending.status, .how = ending.how, .challenge = ending.challenge, .bytes = ending.bytes } }) catch {};
    }

    const Result = struct { status: u16 = 0, how: Ending, challenge: ?[]u8 = null, bytes: u32 = 0 };

    /// Bodies are read as sent, so only uncompressed ones are asked for
    /// (`std.http` asks for gzip and deflate by default) and accepted: a
    /// compressed answer fails as unsupported instead of being parsed as
    /// JSON. Asking for identity keeps decompression out of the binary.
    const identity_only = blk: {
        var accept: @FieldType(std.http.Client.Request, "accept_encoding") = @splat(false);
        accept[@backingInt(std.http.ContentEncoding.identity)] = true;
        break :blk accept;
    };

    fn run(c: *Client, key: u64, method: Method, body: ?[]u8, headers: []const std.http.Header) Io.Cancelable!Result {
        // One that can't go out as it is never does: nothing takes it.
        if (!http_headers.sendable(headers)) return .{ .how = .http_failure };
        defer _ = c.markUsed();
        var req = (try c.openSent(method, c.uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body)) orelse return .{ .how = .broken };
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return .{ .how = .broken };
        };
        const status: u16 = @backingInt(response.head.status);
        // The head's bytes don't outlive reading the body.
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        var session_seen = false;
        while (it.next()) |h| {
            if (!session_seen and std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                session_seen = true;
                const id = c.gpa.dupe(u8, h.value) catch return .{ .status = status, .how = .broken };
                try c.put(.{ .session = .{ .key = key, .id = id } });
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch return .{ .status = status, .how = .broken };
                challenge.appendSlice(c.gpa, h.value) catch return .{ .status = status, .how = .broken };
            }
        }
        if (status == 401 or (status == 403 and challenge.items.len > 0))
            return .{ .status = status, .how = .rejected, .challenge = challenge.toOwnedSlice(c.gpa) catch return .{ .status = status, .how = .broken } };
        if (status == 202) return .{ .status = status, .how = .accepted };
        const content_type = response.head.content_type orelse "";
        var transfer: [64]u8 = undefined;
        const reader = response.reader(&transfer);
        if (std.ascii.startsWithIgnoreCase(content_type, "text/event-stream")) {
            if (status / 100 == 2) try c.put(.{ .opened = key });
            return c.readEvents(key, status, reader, req.connection);
        }
        // A JSON-RPC answer comes as application/json; any other body is an
        // HTTP failure, whatever it holds.
        if (!isJson(content_type)) return .{ .status = status, .how = .http_failure };
        // The body is counted as it is read and posted as it is.
        var read: Read = .{};
        var answer: std.ArrayList(u8) = .empty;
        defer {
            c.budget.drop(c.io, &read);
            answer.deinit(c.gpa);
        }
        c.readBody(reader, &read, &answer) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.TooLong => return .{ .status = status, .how = .too_large },
            error.ReadFailed => if (req.connection != null and connectionCanceled(req.connection.?))
                return error.Canceled
            else
                return .{ .status = status, .how = .broken },
            error.OutOfMemory => return .{ .status = status, .how = .broken },
        };
        if (wire.decode(answer.items)) |message| {
            // A result says it worked, so one under an error status
            // contradicts itself. An error under one is read: a 400
            // carries a version mismatch (VER-04).
            if (status / 100 != 2 and message == .response and message.response.body == .result)
                return .{ .status = status, .how = .http_failure };
            const len = answer.items.len;
            try c.budget.post(c.io, &read, len);
            const bytes = answer.toOwnedSlice(c.gpa) catch {
                c.budget.give(c.io, len);
                return .{ .status = status, .how = .broken };
            };
            try c.put(.{ .event = .{ .key = key, .status = status, .data = bytes, .event_id = null, .retry_ms = null } });
            return .{ .status = status, .how = .complete };
        } else |_| {
            if (status / 100 != 2) return .{ .status = status, .how = .http_failure };
            return .{ .status = status, .how = .unreadable, .bytes = @intCast(@min(answer.items.len, std.math.maxInt(u32))) };
        }
    }

    /// Opens `method` on `uri`, on a connection kept for its server or a new
    /// one, and sends `body`. A send that fails never brought the server the
    /// whole request, so it is made once more, on a new connection; and the
    /// connection it failed on is closed, where `std.http` would keep it for
    /// the next request to fail on too. Null when it couldn't go out. A new
    /// connection opens only in the host's `proxy.request`, so tx's door
    /// (`net_proxy.open`) holds it once a close saved the turns.
    fn openSent(c: *Client, method: Method, uri: std.Uri, options: std.http.Client.RequestOptions, body: ?[]u8) Io.Cancelable!?std.http.Client.Request {
        // Before any kept connection is taken, so a failure leaves none to release.
        if (c.options.prepare_tls) |prepare| {
            prepare(&c.http, uri) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                c.setRootsError(err);
                return null;
            };
            c.setRootsError(null);
        }
        var fresh = false;
        while (true) {
            var with = options;
            with.connection = try c.takeKept(uri, fresh);
            var req = c.options.proxy.request(&c.http, switch (method) {
                .post => .POST,
                .get => .GET,
                .delete => .DELETE,
            }, uri, with) catch |err| {
                if (with.connection) |kept| c.http.connection_pool.release(kept, c.io);
                if (err == error.Canceled) return error.Canceled;
                return null;
            };
            req.accept_encoding = identity_only;
            const sending = if (body) |b| send: {
                req.transfer_encoding = .{ .content_length = b.len };
                break :send req.sendBodyComplete(b);
            } else req.sendBodiless();
            sending catch {
                const canceled = connectionCanceled(req.connection.?);
                req.connection.?.closing = true;
                req.deinit();
                if (canceled) return error.Canceled;
                if (fresh) return null;
                fresh = true;
                continue;
            };
            return req;
        }
    }

    /// A connection kept for `uri`'s server, taken from the pool, or null for
    /// a new one. Those kept that the server closed or reset while they sat
    /// idle are closed here, before anything is sent on them, and so is
    /// every one kept when `fresh` is set or the client sat idle past
    /// `max_idle_ms`.
    ///
    /// A proxy changes none of this. The pool keeps a connection under the
    /// host it reaches: a direct one under the server, and an HTTPS tunnel
    /// under the server too, so both are found here. Plain http through
    /// `http_proxy` is kept under the proxy's host, which this never asks
    /// for, so a request that must take the proxy never gets a direct
    /// connection here; `std.http` finds those itself.
    fn takeKept(c: *Client, uri: std.Uri, fresh: bool) Io.Cancelable!?*std.http.Client.Connection {
        var host: [Io.net.HostName.max_len]u8 = undefined;
        const criteria = criteriaOf(uri, &host) orelse return null;
        const stale = fresh or c.markUsed() > c.options.max_idle_ms;
        const pool = &c.http.connection_pool;
        while (try pool.findConnection(c.io, criteria)) |kept| {
            if (!stale and !closedByServer(kept)) return kept;
            kept.closing = true;
            pool.release(kept, c.io);
        }
        return null;
    }

    /// Why the last request never went out because its trusted roots did not
    /// load, or null when they loaded. The host shows it as the server's reason.
    pub fn rootsError(c: *Client) ?anyerror {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        return c.roots_error;
    }

    fn setRootsError(c: *Client, err: ?anyerror) void {
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        c.roots_error = err;
    }

    /// Notes that a request starts or ends now, and returns how long none
    /// had before.
    fn markUsed(c: *Client) i64 {
        const at = now(c.io);
        c.used_lock.lockUncancelable(c.io);
        defer c.used_lock.unlock(c.io);
        const idle = at - c.last_used_ms;
        c.last_used_ms = at;
        return idle;
    }

    /// Reads a JSON body into `body` a step at a time, counting each step
    /// before it is read. One past `max_message` is `TooLong`.
    fn readBody(c: *Client, reader: *Io.Reader, read: *Read, body: *std.ArrayList(u8)) (Io.Cancelable || error{ TooLong, ReadFailed, OutOfMemory })!void {
        var adopted = false;
        while (true) {
            if (body.items.len == c.options.max_message) {
                _ = reader.peekByte() catch |err| switch (err) {
                    error.EndOfStream => return,
                    error.ReadFailed => return error.ReadFailed,
                };
                return error.TooLong;
            }
            const step = @min(c.budget.allowance, c.options.max_message - body.items.len);
            try c.budget.grow(c.io, read, body.items.len + step);
            if (read.large and !adopted) {
                c.budget.adopt(c.io, c.gpa, body);
                adopted = true;
            }
            try body.ensureUnusedCapacity(c.gpa, step);
            const n = reader.readSliceShort(body.unusedCapacitySlice()[0..step]) catch return error.ReadFailed;
            body.items.len += n;
            if (n < step) return;
        }
    }

    fn fetchTask(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header) void {
        const got = c.fetchRun(key, method, uri, body, content_type, headers) catch |err| switch (err) {
            error.Canceled => return,
        };
        c.put(.{ .fetched = got }) catch {};
    }

    fn fetchRun(c: *Client, key: u64, method: Method, uri: std.Uri, body: ?[]u8, content_type: []const u8, headers: []const std.http.Header) Io.Cancelable!@FieldType(Posted, "fetched") {
        const none: @FieldType(Posted, "fetched") = .{ .key = key };
        if (!http_headers.sendable(headers)) return none;
        defer _ = c.markUsed();
        var req = (try c.openSent(method, uri, .{
            .headers = .{ .content_type = if (body != null) .{ .override = content_type } else .default, .accept_encoding = .{ .override = "identity" } },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        }, body)) orelse return none;
        defer endRequest(&req);
        var response = req.receiveHead(&.{}) catch |err| {
            const read_err = if (req.connection) |conn| conn.stream_reader.err else null;
            if (headEndsAsCancel(err, read_err)) return error.Canceled;
            return none;
        };
        var got: @FieldType(Posted, "fetched") = .{ .key = key, .status = @backingInt(response.head.status) };
        // A body that never finishes leaves the head's copies to this request.
        errdefer (Posted{ .fetched = got }).free(c.gpa);
        var challenge: std.ArrayList(u8) = .empty;
        defer challenge.deinit(c.gpa);
        var it = response.head.iterateHeaders();
        while (it.next()) |h| {
            if (got.location == null and std.ascii.eqlIgnoreCase(h.name, "location")) {
                got.location = c.gpa.dupe(u8, h.value) catch null;
            } else if (std.ascii.eqlIgnoreCase(h.name, "www-authenticate")) {
                if (challenge.items.len > 0) challenge.appendSlice(c.gpa, ", ") catch {};
                challenge.appendSlice(c.gpa, h.value) catch {};
            }
        }
        if (challenge.items.len > 0) got.challenge = challenge.toOwnedSlice(c.gpa) catch null;
        // The head's bytes don't outlive reading the body.
        if (response.head.content_type) |media| got.media = c.gpa.dupe(u8, media) catch null;
        var transfer: [64]u8 = undefined;
        got.body = response.reader(&transfer).allocRemaining(c.gpa, .limited(1 << 20)) catch |err| {
            if (err == error.ReadFailed and req.connection != null and connectionCanceled(req.connection.?)) return error.Canceled;
            return got;
        };
        return got;
    }

    /// Counts an event's buffer as it grows, a step of the allowance at a
    /// time, and gives a large one the spare.
    const Counter = struct {
        c: *Client,
        read: *Read,
        data: *std.ArrayList(u8),
        adopted: bool = false,

        pub fn grow(n: *Counter, held: usize) Io.Cancelable!void {
            if (held <= n.read.held) return;
            const step = n.c.budget.allowance;
            try n.c.budget.grow(n.c.io, n.read, @min(@divCeil(held, step) * step, n.c.options.max_message));
            if (n.read.large and !n.adopted) {
                n.c.budget.adopt(n.c.io, n.c.gpa, n.data);
                n.adopted = true;
            }
        }
    };

    fn readEvents(c: *Client, key: u64, status: u16, reader: *Io.Reader, connection: ?*std.http.Client.Connection) Io.Cancelable!Result {
        var parser: sse.Parser = .{};
        defer parser.deinit(c.gpa);
        // Each line is read onto the end of the event's buffer, which is
        // counted as it grows and posted as it is.
        var data: std.ArrayList(u8) = .empty;
        var read: Read = .{};
        var counter: Counter = .{ .c = c, .read = &read, .data = &data };
        defer {
            c.budget.drop(c.io, &read);
            data.deinit(c.gpa);
        }
        var stream: lines.SseLines = .{};
        while (true) {
            const mark = data.items.len;
            const got = stream.read(reader, c.gpa, &data, c.options.max_message, &counter) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ReadFailed => if (connection != null and connectionCanceled(connection.?))
                    return error.Canceled
                else
                    return .{ .status = status, .how = .broken },
                error.OutOfMemory => return .{ .status = status, .how = .broken },
            };
            if (got.too_long) return .{ .status = status, .how = .too_large };
            const event = parser.line(c.gpa, &data, mark) catch return .{ .status = status, .how = .broken };
            if (event) |e| {
                const event_id: ?[]u8 = if (e.id) |i| c.gpa.dupe(u8, i) catch return .{ .status = status, .how = .broken } else null;
                var posted: ?[]u8 = null;
                if (e.data != null and data.items.len > 0) {
                    const len = data.items.len;
                    c.budget.post(c.io, &read, len) catch |err| {
                        if (event_id) |i| c.gpa.free(i);
                        return err;
                    };
                    counter.adopted = false;
                    posted = data.toOwnedSlice(c.gpa) catch {
                        c.budget.give(c.io, len);
                        if (event_id) |i| c.gpa.free(i);
                        return .{ .status = status, .how = .broken };
                    };
                } else data.clearRetainingCapacity();
                if (posted != null or event_id != null or e.retry_ms != null)
                    try c.put(.{ .event = .{ .key = key, .status = status, .data = posted, .event_id = event_id, .retry_ms = e.retry_ms } });
            }
            // A buffer that holds no data doesn't keep the large read, or
            // the memory it counted.
            if (read.large and data.items.len == 0) {
                c.budget.drop(c.io, &read);
                data.clearAndFree(c.gpa);
                counter.adopted = false;
            }
            if (got.at_end) return .{ .status = status, .how = .complete };
        }
    }
};

/// Ends `req`, closing its connection when it sent a body and its answer was
/// never read. `std.http` reads such an answer to its end to keep the
/// connection, and one without a length runs until the server closes it, so
/// that read could wait forever; Zig 0.17.0 closed the connection instead.
fn endRequest(req: *std.http.Client.Request) void {
    if (req.method.requestHasBody() and req.reader.state == .received_head) {
        if (req.connection) |connection| connection.closing = true;
    }
    req.deinit();
}

fn now(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

/// Whether the server closed or reset a kept connection while it sat idle.
/// Nothing is due on one between requests, so anything to read, its end
/// included, means it can't carry another.
fn closedByServer(kept: *std.http.Client.Connection) bool {
    if (kept.reader().bufferedLen() > 0 or kept.stream_reader.interface.bufferedLen() > 0) return true;
    var ready = [_]std.posix.pollfd{.{ .fd = kept.stream_reader.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return (std.posix.poll(&ready, 0) catch return true) > 0;
}

/// `url` as `std.Uri.parse` reads it, but with no host when it starts with
/// `[` and anything but a port follows the `]` (`elicitation_url`'s rule):
/// `std.Uri.parse` drops that part, so it reads `http://[::1].evil.example/`
/// as `[::1]`. A request to a URL with no host fails before it connects.
/// A space or control character is refused: the request line holds the
/// path as written, so a CR or LF in it would add a header.
fn parseUrl(url: []const u8) error{InvalidUrl}!std.Uri {
    if (elicitation_url.hasSpaceOrControl(url)) return error.InvalidUrl;
    var uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (elicitation_url.bracketedAuthorityIsBad(url) or elicitation_url.authorityPortIsBad(url)) uri.host = null;
    return uri;
}

/// `std.http` reads a host name only as letters, digits, dots and hyphens,
/// so it refuses `[::1]`, the IPv6 loopback address as a URL writes it. Its
/// lookup takes an address as a name, so a connection to `::1` opens, and
/// is kept, under this one. The host's direct request opens it there
/// (`host.zig` directRequest).
pub const ipv6_loopback: Io.net.HostName = .{ .bytes = "::1" };

/// Whether `uri` is plain http to `[::1]` with no user name or password, its
/// host as written, never percent-decoded. That is the only IPv6 literal
/// the client connects to: https to one, or any other, fails as it did.
/// The scheme is std's own spelling, since `client.request` speaks no
/// other: a connection opened for `HTTP://[::1]` would carry no request.
pub fn isIpv6Loopback(uri: std.Uri) bool {
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.mem.eql(u8, written, "[::1]");
}

/// Where a connection to `uri`'s server goes, as `std.http`'s pool keeps
/// it, or null when `std.http` can't connect to it. The host's bytes are
/// `buffer`'s or static.
fn criteriaOf(uri: std.Uri, buffer: *[Io.net.HostName.max_len]u8) ?std.http.Client.ConnectionPool.Criteria {
    const protocol = std.http.Client.Protocol.fromUri(uri) orelse return null;
    const host = if (isIpv6Loopback(uri)) ipv6_loopback else Io.net.HostName.fromUri(uri, buffer) catch return null;
    return .{
        .host = host,
        .port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        },
        .protocol = protocol,
    };
}

/// A Content-Type naming JSON, with any parameters such as `charset`.
pub fn isJson(media: []const u8) bool {
    const end = std.mem.findScalar(u8, media, ';') orelse media.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, media[0..end], " \t"), "application/json");
}

/// Whether a failed reply head is a cancel. `receiveHead` reports a read the
/// cancel interrupted as `ReadFailed`, and the connection's reader keeps the
/// cancel it saw; a connect it makes itself returns the cancel as it is. A
/// cancel ends the request with no word (RULES.md R2.4), not as a broken
/// connection.
fn headEndsAsCancel(err: anyerror, read_err: ?Io.net.Stream.Reader.Error) bool {
    if (err != error.ReadFailed) return err == error.Canceled;
    const seen = read_err orelse return false;
    return seen == error.Canceled;
}
/// Whether a failed read or send on `connection` was a cancel: the socket's
/// reader and writer each keep the cancel they saw behind `ReadFailed` or
/// `WriteFailed`.
fn connectionCanceled(connection: *const std.http.Client.Connection) bool {
    if (connection.stream_reader.err) |err| if (err == error.Canceled) return true;
    if (connection.stream_writer.err) |err| if (err == error.Canceled) return true;
    return false;
}
const testing = std.testing;
/// How long a fake server keeps a connection that the test never uses.
const idle_server_wait_ms = 30_000;

/// Counts the bytes an allocator has live, and the most it had at once.
const Peak = struct {
    child: std.mem.Allocator,
    live: std.atomic.Value(usize) = .init(0),
    peak: std.atomic.Value(usize) = .init(0),

    fn allocator(p: *Peak) std.mem.Allocator {
        return .{ .ptr = p, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn grew(p: *Peak, old: usize, new: usize) void {
        if (new >= old) {
            const total = p.live.fetchAdd(new - old, .monotonic) + new - old;
            _ = p.peak.fetchMax(total, .monotonic);
        } else _ = p.live.fetchSub(old - new, .monotonic);
    }

    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawAlloc(len, a, ra) orelse return null;
        p.grew(0, len);
        return out;
    }

    fn resize(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        if (!p.child.rawResize(memory, a, new_len, ra)) return false;
        p.grew(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        const out = p.child.rawRemap(memory, a, new_len, ra) orelse return null;
        p.grew(memory.len, new_len);
        return out;
    }

    fn free(ctx: *anyopaque, memory: []u8, a: std.mem.Alignment, ra: usize) void {
        const p: *Peak = @ptrCast(@alignCast(ctx));
        p.child.rawFree(memory, a, ra);
        p.grew(memory.len, 0);
    }
};

/// What a test server does to each connection once it has answered on it.
const Drop = enum { keep, reset, close };

/// Reads one request on `r`, head and body, so none is left unread when the
/// connection closes: a close with unread bytes is a reset.
fn readRequest(r: *Io.Reader) !void {
    const name = "content-length:";
    var length: usize = 0;
    while (true) {
        const line = try r.takeDelimiterInclusive('\n');
        if (line.len <= 2) break;
        if (std.ascii.startsWithIgnoreCase(line, name)) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[name.len..], " \r\n"), 10);
    }
    try r.discardAll(length);
}

/// Answers each request on `stream` with a result, keeping the connection
/// for the next, until `drop` ends it after the first answer. One the client
/// ends is held open, unanswered, until the test does. `dropped` is set once
/// the connection is closed, so a test waits for that instead of a sleep.
fn answerKept(stream: Io.net.Stream, drop: Drop, requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event) !void {
    var closed = false;
    defer if (!closed) stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    const answer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}";
    while (true) {
        readRequest(&r.interface) catch return Io.sleep(testing.io, .fromMilliseconds(idle_server_wait_ms), .awake);
        _ = requests.fetchAdd(1, .monotonic);
        try w.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n", .{answer.len});
        try w.interface.writeAll(answer);
        try w.interface.flush();
        switch (drop) {
            .keep => {},
            .close => {
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
            .reset => {
                // Once the client has read the answer: a reset, not an end.
                // The test sets `answered` once it has, so nothing waits on a
                // clock (RULES.md R7.3).
                answered.wait(testing.io) catch {};
                try std.posix.setsockopt(stream.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.LINGER, std.mem.asBytes(&std.posix.linger{ .onoff = 1, .linger = 0 }));
                closed = true;
                stream.close(testing.io);
                dropped.set(testing.io);
                return;
            },
        }
    }
}

fn serveKept(server: *Io.net.Server, drop: Drop, connections: *std.atomic.Value(u32), requests: *std.atomic.Value(u32), dropped: *std.Io.Event, answered: *std.Io.Event) !void {
    var answering: [4]?Io.Future(@typeInfo(@TypeOf(answerKept)).@"fn".return_type.?) = @splat(null);
    defer for (&answering) |*a| if (a.*) |*f| f.cancel(testing.io) catch {};
    for (&answering) |*a| {
        const stream = try server.accept(testing.io);
        _ = connections.fetchAdd(1, .monotonic);
        a.* = try testing.io.concurrent(answerKept, .{ stream, drop, requests, dropped, answered });
    }
    try Io.sleep(testing.io, .fromMilliseconds(idle_server_wait_ms), .awake);
}

/// A server that keeps connections alive, counting them and the requests on
/// them. It must not move once started.
const Kept = struct {
    server: Io.net.Server,
    connections: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    /// Set each time the server closed the connection it answered on.
    dropped: std.Io.Event = .unset,
    /// Set by the test once it has read an answer, so a reset follows it.
    answered: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveKept)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(k: *Kept, drop: Drop) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        try k.serve(try address.listen(testing.io, .{ .reuse_address = true }), drop);
    }

    /// Serves on `server`, whose address the URL names as written, such as
    /// `127.0.0.1:4321` or `[::1]:4321`.
    fn serve(k: *Kept, server: Io.net.Server, drop: Drop) !void {
        k.* = .{ .server = server };
        k.url = try std.mem.print(&k.url_buffer, "http://{f}/mcp", .{k.server.socket.address});
        k.serving = try testing.io.concurrent(serveKept, .{ &k.server, drop, &k.connections, &k.requests, &k.dropped, &k.answered });
    }
};

/// Accepts one connection, reads its request head, and answers nothing until
/// the test lets it go: a server whose reply never comes.
fn serveSilent(server: *Io.net.Server, reading: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    reading.set(testing.io);
    // A cancel from `Silent.stop` ends the wait, which is how the server
    // closes once the test has its result.
    released.wait(testing.io) catch {};
}

/// A server that takes the request and never answers it. It must not move
/// once started.
const Silent = struct {
    server: Io.net.Server,
    /// Set once the server has read a request head.
    reading: std.Io.Event = .unset,
    /// Set by the test to let the server close.
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(serveSilent)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(s: *Silent) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        s.url = try std.mem.print(&s.url_buffer, "http://{f}/mcp", .{s.server.socket.address});
        s.serving = try testing.io.concurrent(serveSilent, .{ &s.server, &s.reading, &s.released });
    }
};

/// Accepts one connection, answers its request with `head` and whatever body
/// that head announces but does not send, and holds the connection open: a
/// body that never finishes. It must not move once started.
const PartialBody = struct {
    server: Io.net.Server,
    /// Set once the head is on its way.
    answered: std.Io.Event = .unset,
    /// Set by the test to let the server close.
    released: std.Io.Event = .unset,
    serving: ?Io.Future(@typeInfo(@TypeOf(servePartialBody)).@"fn".return_type.?) = null,
    url_buffer: [64]u8 = undefined,
    url: []const u8 = "",

    fn start(b: *PartialBody, head: []const u8) !void {
        var address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        b.* = .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
        b.url = try std.mem.print(&b.url_buffer, "http://{f}/mcp", .{b.server.socket.address});
        b.serving = try testing.io.concurrent(servePartialBody, .{ &b.server, head, &b.answered, &b.released });
    }
};

fn servePartialBody(server: *Io.net.Server, head: []const u8, answered: *std.Io.Event, released: *std.Io.Event) !void {
    const stream = try server.accept(testing.io);
    defer stream.close(testing.io);
    var in: [4096]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    readRequest(&r.interface) catch return;
    var out: [1024]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll(head);
    try w.interface.flush();
    answered.set(testing.io);
    // The body's rest never comes: the client waits for it until it is canceled.
    released.wait(testing.io) catch {};
}
