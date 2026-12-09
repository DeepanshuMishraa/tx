//! Plain http to the IPv6 loopback address for `std.http.Client`, in core and the gateway. Zig 0.17.1's client reads a
//! URL's host only as a host name, letters, digits, dots and hyphens (`std.Io.net.HostName.fromUri`), so a request
//! to `http://[::1]:<port>` fails with `error.InvalidHostName` before it connects. A custom connection's `base_url`,
//! `TX_GATEWAY_BASE_URL` and the OAuth loopback overrides all take that address, so their requests open here. The
//! connection goes to `::1`, which std's lookup reads as an address, and std's pool keeps it under that name. The MCP
//! engine imports only `std`, so `src/mcp/io/http.zig` keeps its own copy of this rule.

const std = @import("std");

const Client = std.http.Client;
const HostName = std.Io.net.HostName;

/// `[::1]` as std's lookup and pool name it.
const ipv6_loopback: HostName = .{ .bytes = "::1" };

/// `client.request`, but a request to plain http `[::1]` with no connection in `options` gets a new one to `::1`,
/// which `client.request` cannot open itself. A connection made here goes back to the pool when the request fails.
pub fn request(client: *Client, method: std.http.Method, uri: std.Uri, options: Client.RequestOptions) Client.RequestError!Client.Request {
    var with = options;
    const fresh = if (options.connection == null and isIpv6Loopback(uri))
        try client.connectTcp(ipv6_loopback, uri.port orelse 80, .plain)
    else
        null;
    if (fresh) |connection| with.connection = connection;
    return client.request(method, uri, with) catch |err| {
        if (fresh) |connection| client.connection_pool.release(connection, client.io);
        return err;
    };
}

/// Where std's pool keeps a connection to `uri`'s server, `[::1]` included, or null when std can't connect to it.
/// The host's bytes are `buffer`'s or static.
pub fn poolCriteria(uri: std.Uri, buffer: *[HostName.max_len]u8) ?Client.ConnectionPool.Criteria {
    const protocol = Client.Protocol.fromUri(uri) orelse return null;
    const host = if (isIpv6Loopback(uri)) ipv6_loopback else HostName.fromUri(uri, buffer) catch return null;
    return .{
        .host = host,
        .port = uri.port orelse switch (protocol) {
            .plain => 80,
            .tls => 443,
        },
        .protocol = protocol,
    };
}

/// Whether `uri` is plain http to `[::1]` with no user name or password, its host as written, never percent-decoded.
/// That is the only IPv6 literal tx connects to itself: https to one, or any other, fails as it did. The scheme is
/// std's own spelling, since `client.request` speaks no other.
fn isIpv6Loopback(uri: std.Uri) bool {
    if (!std.mem.eql(u8, uri.scheme, "http")) return false;
    if (uri.user != null or uri.password != null) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.mem.eql(u8, written, "[::1]");
}
