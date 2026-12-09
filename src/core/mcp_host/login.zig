//! The loopback redirect for an MCP sign-in (RFC 8252 §7.3): tx listens on
//! 127.0.0.1, the browser comes back to `GET /callback`, and the address it
//! came to goes to the engine's `finishSignIn`. Slack's app allows only a
//! `localhost` redirect, so for it the redirect and that address say
//! `localhost`, which browsers reach on 127.0.0.1.
//!
//! tx's browser callback reader reads the requests, so a connection that
//! stays silent, as a browser's spare one does, is dropped and the next one
//! served. Only a return carrying this sign-in's state ends the wait
//!: anything else, such as a request for an icon or a return with
//! another state, gets a 404 and the wait goes on.
//!
//! TLA+ model: `tests/tla/mcp_host/SignIn.tla`.

const std = @import("std");
const browser_callback = @import("../auth/browser_callback.zig");

const Allocator = std.mem.Allocator;

/// The reader's own cancellation; a login's wait is cancelled through `io`.
var never_canceled: std.atomic.Value(bool) = .init(false);

pub const Listener = struct {
    server: std.Io.net.Server,
    port: u16,
    /// The redirect says `localhost`, as Slack's app needs, not `127.0.0.1`.
    localhost: bool = false,
    /// The sign-in's state, from its authorization address (`expect`).
    /// Until it comes, every return is someone else's.
    state: struct {
        mutex: std.Io.Mutex = .init,
        buf: [64]u8 = undefined,
        len: usize = 0,
    } = .{},

    /// Listens on 127.0.0.1 at `port`, or at a free port when null.
    pub fn open(io: std.Io, port: ?u16) !Listener {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port orelse 0);
        var server = try address.listen(io, .{ .reuse_address = port != null });
        return .{ .port = server.socket.address.getPort(), .server = server };
    }

    pub fn close(l: *Listener, io: std.Io) void {
        l.server.deinit(io);
    }

    /// The redirect URI to sign in with, in `buffer`.
    pub fn redirectUri(l: *const Listener, buffer: *[64]u8) []const u8 {
        const origin = l.prefix();
        const path = "/callback";
        comptime std.debug.assert("http://127.0.0.1:".len + std.fmt.count("{d}", .{std.math.maxInt(@TypeOf(l.port))}) + path.len <= buffer.len);
        @memcpy(buffer[0..origin.len], origin);
        const port_end = origin.len + std.fmt.printInt(buffer[origin.len..], l.port, 10, .lower, .{});
        buffer[port_end..][0..path.len].* = path.*;
        return buffer[0 .. port_end + path.len];
    }

    /// The redirect's origin up to its port; both spellings are as long.
    fn prefix(l: *const Listener) []const u8 {
        return if (l.localhost) "http://localhost:" else "http://127.0.0.1:";
    }

    /// Takes the sign-in's state from `authorize`, its authorization address.
    /// Safe while `accept` waits on another thread.
    pub fn expect(l: *Listener, io: std.Io, authorize: []const u8) void {
        const query_at = std.mem.findScalar(u8, authorize, '?') orelse return;
        const state = param(authorize[query_at + 1 ..], "state") orelse return;
        if (state.len > l.state.buf.len) return;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        @memcpy(l.state.buf[0..state.len], state);
        l.state.len = state.len;
    }

    /// Whether `fields`, a query or a form, carry the sign-in's state.
    fn isOwn(l: *Listener, io: std.Io, fields: []const u8) bool {
        const state = param(fields, "state") orelse return false;
        l.state.mutex.lockUncancelable(io);
        defer l.state.mutex.unlock(io);
        return l.state.len != 0 and std.mem.eql(u8, state, l.state.buf[0..l.state.len]);
    }

    /// Waits for the browser's return of this sign-in and returns the full
    /// address it came to, owned by `alloc`. A cancellation point: cancelling
    /// the task ends the wait with error.Canceled within one poll.
    pub fn accept(l: *Listener, io: std.Io, alloc: Allocator) ![]u8 {
        var waiting: Waiting = .{ .listener = l, .io = io };
        while (true) {
            try io.checkCancel();
            const taken = try browser_callback.await(Return, takeReturn, alloc, &l.server, &waiting, &never_canceled, null);
            var got = taken orelse continue;
            defer got.deinit();
            got.respond(if (got.callback.refused) .failed else .ok) catch {};
            return got.callback.url;
        }
    }
};

const Waiting = struct { listener: *Listener, io: std.Io };

/// The browser's return: the address for the engine, and whether it refused.
const Return = struct { url: []u8, refused: bool };

/// `GET /callback` with the sign-in's state; anything else is unrelated.
fn takeReturn(context: ?*anyopaque, alloc: Allocator, target: []const u8) browser_callback.ParseResult(Return) {
    const w: *Waiting = @ptrCast(@alignCast(context.?));
    const query_at = std.mem.findScalar(u8, target, '?') orelse return .unrelated;
    const query = target[query_at + 1 ..];
    if (!std.mem.eql(u8, target[0..query_at], "/callback") or !w.listener.isOwn(w.io, query)) return .unrelated;
    const url = alloc.print("{s}{d}{s}", .{ w.listener.prefix(), w.listener.port, target }) catch |err| return .{ .failed = err };
    // A refusal comes back with an `error` (RFC 6749 §4.1.2.1); the engine reads
    // the rest from the address.
    return .{ .accepted = .{ .url = url, .refused = hasParam(query, "error") } };
}

/// The raw value of the parameter `name` in `query`, if it has one.
fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var params = std.mem.splitScalar(u8, query, '&');
    while (params.next()) |p| {
        const eq = std.mem.findScalar(u8, p, '=') orelse p.len;
        if (std.mem.eql(u8, p[0..eq], name)) return if (eq < p.len) p[eq + 1 ..] else "";
    }
    return null;
}

fn hasParam(query: []const u8, name: []const u8) bool {
    return param(query, name) != null;
}
