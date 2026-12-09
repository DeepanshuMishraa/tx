//! The checks of a URL for the places in core and the gateway that read one with `std.Uri.parse`, for what that parser
//! takes and tx must not. It finds the last `]` and the last `:` of an authority that starts with `[`, so it takes
//! `https://[]/x` and `https://[::1]:foo]/x`, and reads `http://[::1]evil.test:8080/x` as host `[::1]` and port 8080,
//! dropping `evil.test`. It also keeps a space or a control character. The MCP engine imports only `std` and its own
//! files, so `src/mcp/protocol/elicitation_url.zig` keeps its own copy of both rules; tests in
//! `src/core/mcp_host/wire_tests.zig` hold each pair together. Pure; nothing allocates.

const std = @import("std");

/// Whether `url` holds a space or an ASCII control character: a byte up to 0x20, or 0x7f. `std.http` writes a path into
/// the request line as it is, so a CR or LF there starts a header of the URL's own. A percent escape is not one.
pub fn hasSpaceOrControl(url: []const u8) bool {
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return true;
    }
    return false;
}

/// Whether the authority of `url` starts with `[` and is not an IPv6 literal that only a port follows: no `]`, an empty
/// `[]`, or after the first `]` anything but a port, which is `:` and then digits that fit 16 bits (the way
/// `discovery.parseUrl` reads one). A URL with another kind of authority is not bad here; `authorityPortIsBad` covers
/// the port of a host that is not bracketed.
pub fn bracketedAuthorityIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] != '[') return false;
    const close = std.mem.findScalar(u8, host_port, ']') orelse return true;
    if (close == 1) return true;
    const tail = host_port[close + 1 ..];
    if (tail.len == 0) return false;
    return tail[0] != ':' or !isPort(tail[1..]);
}

/// A port is digits that fit a `u16`: `std.fmt.parseInt` also takes a sign and separators, which no port has. This is the
/// engine's rule (`src/mcp/protocol/elicitation_url.zig` `portDigits`), and `src/core/mcp_host/wire_tests.zig` checks
/// that the two answer alike.
/// Whether `url` writes its port with anything but digits, for a host that is not bracketed: `https://x.test:+80/x`
/// and `https://x.test:8_0/x` read as a URL to `std.Uri.parse`, and `discovery.parseUrl` refuses them. This is the
/// engine's rule (`src/mcp/protocol/elicitation_url.zig`), and `src/core/mcp_host/wire_tests.zig` checks that the two
/// answer alike.
pub fn authorityPortIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] == '[') return false;
    const colon = std.mem.findScalarLast(u8, host_port, ':') orelse return false;
    return !digitPort(host_port[colon + 1 ..]);
}

/// The host and port of `url`, without any `userinfo@` before them, or null
/// when `url` has no authority at all.
fn hostPort(url: []const u8) ?[]const u8 {
    const separator = std.mem.find(u8, url, "://") orelse return null;
    const after = url[separator + 3 ..];
    const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    // RFC 3986: authority = [ userinfo "@" ] host [ ":" port ]. A `:` in the
    // userinfo is no port.
    const host_port = if (std.mem.findScalarLast(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    return host_port;
}

/// One or more ASCII digits: a port never carries a sign or a separator.
fn digitPort(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn isPort(digits: []const u8) bool {
    if (!digitPort(digits)) return false;
    _ = std.fmt.parseInt(u16, digits, 10) catch return false;
    return true;
}
