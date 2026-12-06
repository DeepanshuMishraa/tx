//! Connects FX to the T3 orchestration server. T3 owns thread and provider state.
const std = @import("std");
const websocket = @import("websocket.zig");
const net_proxy = @import("../shared/net_proxy.zig");
const tls_roots = @import("../shared/tls_roots.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const connect_timeout: std.Io.Duration = .fromSeconds(15);
const max_rpc_bytes = 128 * 1024 * 1024;
const rpc_path = "/ws?orchestrationProtocol=2&clientSurface=cli&clientCapabilities=settingsSecretReferences&frameParts=1";

pub const Method = enum {
    providers,
    thread,
    threads,
    thread_updates,
    project_mutation,
    command,
    persist_attachments,

    fn wireName(self: Method) []const u8 {
        return switch (self) {
            .providers => "server.getConfig",
            .thread => "orchestration.getThreadProjection",
            .threads => "orchestration.subscribeShell",
            .thread_updates => "orchestration.subscribeThread",
            .project_mutation => "projects.mutate",
            .command => "orchestration.dispatchCommand",
            .persist_attachments => "assets.persistChatAttachments",
        };
    }
};

pub const Endpoint = struct {
    origin: []const u8,
    bearer: ?[]const u8 = null,

    fn requestUri(self: Endpoint, alloc: Allocator) !struct { std.Uri, []u8 } {
        const origin = try std.Uri.parse(self.origin);
        const host = origin.host orelse return error.InvalidT3Origin;
        const plain = equal(origin.scheme, "http");
        if (!plain and !equal(origin.scheme, "https")) return error.InvalidT3Origin;
        if (origin.user != null or origin.password != null or origin.query != null or origin.fragment != null)
            return error.InvalidT3Origin;
        if (origin.path.percent_encoded.len != 0 and !equal(origin.path.percent_encoded, "/"))
            return error.InvalidT3Origin;
        if (plain and !equal(host.percent_encoded, "127.0.0.1") and
            !equal(host.percent_encoded, "[::1]") and !equal(host.percent_encoded, "localhost"))
            return error.InsecureT3Origin;
        if (self.bearer) |token| {
            if (token.len == 0 or token.len > 16 * 1024) return error.InvalidT3Credential;
            for (token) |byte| {
                if (byte <= ' ' or byte >= 0x7f) return error.InvalidT3Credential;
            }
        }
        const url = try std.fmt.allocPrint(alloc, "{s}{s}", .{ std.mem.trimEnd(u8, self.origin, "/"), rpc_path });
        errdefer alloc.free(url);
        return .{ try std.Uri.parse(url), url };
    }
};

/// Owns one upgraded socket and one active RPC. A subscription uses its own
/// connection so a command can run while the subscription waits for updates.
pub const Exchange = struct {
    socket: websocket.Socket,
    request: std.http.Client.Request,
    client: *std.http.Client,
    url: []u8,
    finished: bool = false,
    partial: std.ArrayList(u8) = .empty,

    pub fn open(client: *std.http.Client, endpoint: Endpoint, method: Method, payload: anytype) !Exchange {
        const Runner = struct {
            fn run(c: *std.http.Client, e: Endpoint, m: Method, body: @TypeOf(payload)) anyerror!Exchange {
                return openSocket(c, e, m, body);
            }
        };
        const Event = union(enum) { opened: anyerror!Exchange, timeout: std.Io.Cancelable!void };
        var buffer: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(client.io, &buffer);
        defer while (select.cancel()) |event| switch (event) {
            .opened => |result| if (result) |value| {
                var exchange = value;
                exchange.deinit();
            } else |_| {},
            .timeout => {},
        };
        try select.concurrent(.timeout, std.Io.sleep, .{ client.io, connect_timeout, .awake });
        try select.concurrent(.opened, Runner.run, .{ client, endpoint, method, payload });
        return switch (try select.await()) {
            .opened => |result| result,
            .timeout => |result| blk: {
                try result;
                break :blk error.T3ConnectTimedOut;
            },
        };
    }

    fn openSocket(client: *std.http.Client, endpoint: Endpoint, method: Method, payload: anytype) !Exchange {
        const uri, const url = try endpoint.requestUri(client.allocator);
        errdefer client.allocator.free(url);
        try tls_roots.prepareClient(client, uri);

        var nonce: [16]u8 = undefined;
        try client.io.randomSecure(&nonce);
        var encoded: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&encoded, &nonce);
        var auth_buffer: [16 * 1024 + "Bearer ".len]u8 = undefined;
        defer std.crypto.secureZero(u8, &auth_buffer);
        const authorization: std.http.Client.Request.Headers.Value = if (endpoint.bearer) |token|
            .{ .override = try std.fmt.bufPrint(&auth_buffer, "Bearer {s}", .{token}) }
        else
            .omit;
        const headers: []const std.http.Header = &.{
            .{ .name = "upgrade", .value = "websocket" },
            .{ .name = "sec-websocket-version", .value = "13" },
            .{ .name = "sec-websocket-key", .value = key },
        };
        var request = try net_proxy.open(client, .GET, uri, .{
            .headers = .{ .connection = .{ .override = "Upgrade" }, .authorization = authorization },
            .extra_headers = headers,
            .redirect_behavior = .unhandled,
        });
        errdefer closeRequest(&request);
        try request.sendBodiless();
        const response = try request.receiveHead(&.{});
        switch (response.head.status) {
            .switching_protocols => {},
            .unauthorized, .forbidden => return error.T3SignInRequired,
            .upgrade_required => return error.IncompatibleT3Protocol,
            else => return error.T3UpgradeRejected,
        }
        var proof: [28]u8 = undefined;
        const expected = websocket.acceptKey(key, &proof);
        var valid_proof = false;
        var upgrade = false;
        var upgrade_connection = false;
        var iterator = response.head.iterateHeaders();
        while (iterator.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "sec-websocket-accept"))
                valid_proof = equal(header.value, expected);
            if (std.ascii.eqlIgnoreCase(header.name, "upgrade"))
                upgrade = std.ascii.eqlIgnoreCase(header.value, "websocket");
            if (std.ascii.eqlIgnoreCase(header.name, "connection")) {
                var directives = std.mem.tokenizeScalar(u8, header.value, ',');
                while (directives.next()) |part| {
                    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), "upgrade")) upgrade_connection = true;
                }
            }
        }
        if (!valid_proof or !upgrade or !upgrade_connection) return error.InvalidT3Upgrade;
        const connection = request.connection orelse return error.InvalidT3Upgrade;
        const socket: websocket.Socket = .{ .io = client.io, .reader = connection.reader(), .writer = connection.writer() };
        const json = try std.json.Stringify.valueAlloc(client.allocator, .{
            ._tag = "Request",
            .id = "1",
            .tag = method.wireName(),
            .payload = payload,
            .headers = @as([]const Value, &.{}),
            // T3 schemas mark many fields `optional`, which rejects an explicit null.
            // A `NullOr` field is written with the untyped `null`, which this keeps.
        }, .{ .emit_null_optional_fields = false });
        defer client.allocator.free(json);
        try socket.sendText(json);

        // The upgrade headers borrowed local data only for sendBodiless.
        request.extra_headers = &.{};
        request.headers.authorization = .omit;
        return .{ .socket = socket, .request = request, .client = client, .url = url };
    }

    pub fn deinit(self: *Exchange) void {
        self.partial.deinit(self.client.allocator);
        closeRequest(&self.request);
        self.client.allocator.free(self.url);
        self.* = undefined;
    }

    /// Parsed storage belongs to `alloc`. For iterative reads, use a fresh
    /// arena per event and release it after the consumer applies that event.
    pub fn next(self: *Exchange, alloc: Allocator, timeout: std.Io.Duration) !?Reply {
        const Event = union(enum) { reply: anyerror!?Reply, timeout: std.Io.Cancelable!void };
        const io = self.client.io;
        var buffer: [2]Event = undefined;
        var select: std.Io.Select(Event) = .init(io, &buffer);
        errdefer self.finished = true;
        defer select.cancelDiscard();
        try select.concurrent(.timeout, std.Io.sleep, .{ io, timeout, .awake });
        try select.concurrent(.reply, readReply, .{ self, alloc });
        return switch (try select.await()) {
            .reply => |result| result,
            .timeout => |result| blk: {
                try result;
                break :blk error.T3ReplyTimedOut;
            },
        };
    }

    fn readReply(self: *Exchange, alloc: Allocator) anyerror!?Reply {
        if (self.finished) return null;
        const scratch = self.client.allocator;
        while (true) {
            const frame = try self.socket.receiveText(scratch);
            defer scratch.free(frame);
            if (frame.len != 0 and frame[0] == 0x1e) {
                try self.appendPart(frame[1..]);
                continue;
            }
            const data = if (self.partial.items.len != 0) blk: {
                try self.appendPart(frame);
                break :blk self.partial.items;
            } else frame;
            const value = try std.json.parseFromSliceLeaky(Value, alloc, data, .{ .allocate = .alloc_always });
            self.partial.clearRetainingCapacity();
            const kind = string(field(value, "_tag"));
            if (equal(kind, "Ping")) {
                try self.socket.sendText("{\"_tag\":\"Pong\"}");
                continue;
            }
            if (equal(kind, "Pong")) continue;
            if (!equal(string(field(value, "requestId")), "1")) return error.InvalidT3Reply;
            if (equal(kind, "Chunk")) {
                const values = field(value, "values");
                if (values != .array) return error.InvalidT3Reply;
                try self.socket.sendText("{\"_tag\":\"Ack\",\"requestId\":\"1\"}");
                return .{ .events = values.array.items };
            }
            if (!equal(kind, "Exit")) return error.InvalidT3Reply;
            self.finished = true;
            const exit = field(value, "exit");
            if (!equal(string(field(exit, "_tag")), "Success")) return .{ .rejected = field(exit, "cause") };
            return .{ .result = field(exit, "value") };
        }
    }

    fn appendPart(self: *Exchange, piece: []const u8) !void {
        if (piece.len > max_rpc_bytes - self.partial.items.len) return error.T3ReplyTooLarge;
        try self.partial.appendSlice(self.client.allocator, piece);
    }
};

pub const Reply = union(enum) {
    events: []const Value,
    result: Value,
    rejected: Value,
};

fn closeRequest(request: *std.http.Client.Request) void {
    if (request.connection) |connection| connection.closing = true;
    // HTTP body handling no longer applies after an upgrade.
    request.reader.state = .ready;
    request.deinit();
}

fn field(value: Value, name: []const u8) Value {
    return if (value == .object) value.object.get(name) orelse .null else .null;
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "only permits plaintext on loopback and rejects unsafe origins and tokens" {
    const alloc = std.testing.allocator;
    const invalid = [_]Endpoint{
        .{ .origin = "http://example.org" },
        .{ .origin = "https://example.org?redirect=localhost" },
        .{ .origin = "https://other@example.org" },
        .{ .origin = "https://example.org/ws" },
        .{ .origin = "http://localhost", .bearer = "key\r\n" },
    };
    for (invalid, 0..) |endpoint, index| {
        const expected = if (index == 0) error.InsecureT3Origin else if (index == 4) error.InvalidT3Credential else error.InvalidT3Origin;
        try std.testing.expectError(expected, endpoint.requestUri(alloc));
    }
    const endpoint: Endpoint = .{ .origin = "http://127.0.0.1:3773/" };
    const uri, const url = try endpoint.requestUri(alloc);
    defer alloc.free(url);
    try std.testing.expectEqual(@as(?u16, 3773), uri.port);
    try std.testing.expectEqualStrings("/ws", uri.path.percent_encoded);
}
