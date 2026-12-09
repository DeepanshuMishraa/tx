//! The one rule for the URL of an elicitation. The engine reads a URL question with it (`elicitation.parse`) and the host
//! reads the same question with it (`core/mcp/elicitation.zig`), so the two never differ. It is not the rule for an OAuth
//! redirect or discovery URL: those follow RFC 8252 (`auth/discovery.zig` `secureOrLoopback`). Pure; nothing allocates.
//! It may show fewer URLs than the engine's old rule (`discovery.parseUrl` and `secureOrLoopback`) did, never one more:
//! the `mcp_elicitation_url` fuzz target (`core/mcp_host/wire_tests.zig`) holds that.

const std = @import("std");

/// What tx makes of the URL a server asked the user to open.
pub const Verdict = enum {
    /// `https`, or `http` to `localhost`, `127.0.0.1` or `[::1]`: tx may show it.
    ok,
    /// A URL tx read and will not open: `http` to any other host (other `127.x`, `*.localhost` and a host written with
    /// percent escapes too), `ftp`, and every other scheme that has a host. tx declines the question and says why.
    unsafe,
    /// A string tx cannot read as a URL: no parse, userinfo, no host, a space or control character in it, or an authority
    /// that starts with `[` and is not an IPv6 literal with at most a port after it. A scheme with no host, such as `javascript:`, is one. The question is refused, with no notice.
    unreadable,
};

pub fn classify(url: []const u8) Verdict {
    if (url.len == 0) return .unreadable;
    if (hasSpaceOrControl(url)) return .unreadable;
    if (bracketedAuthorityIsBad(url)) return .unreadable;
    if (authorityPortIsBad(url)) return .unreadable;
    const uri = std.Uri.parse(url) catch return .unreadable;
    if (uri.user != null or uri.password != null) return .unreadable;
    var buffer: [std.Io.net.HostName.max_len]u8 = undefined;
    _ = hostOf(uri, &buffer) orelse return .unreadable;
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return .ok;
    return if (isLoopbackHttp(uri)) .ok else .unsafe;
}

/// Whether the authority starts with `[` and is not an IPv6 literal that only a port follows: no `]`, an empty `[]`, or
/// after the first `]` anything but a port, which is `:` and then digits that fit 16 bits (`discovery.parseUrl`'s rule). A
/// no-break space, a second `]` and a `:` with no port are among them. `std.Uri.parse` accepts them; a browser and the
/// old engine rule do not. The engine's HTTP client reads its URLs by it too (`io/http.zig` `parseUrl`). The engine
/// imports only `std`, so core and the gateway have their own copy in `core/shared/url_authority.zig`;
/// `core/mcp_host/wire_tests.zig` checks that the two agree.
pub fn bracketedAuthorityIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] != '[') return false;
    const close = std.mem.findScalar(u8, host_port, ']') orelse return true;
    if (close == 1) return true;
    const tail = host_port[close + 1 ..];
    if (tail.len == 0) return false;
    return tail[0] != ':' or !isPort(tail[1..]);
}

/// Whether `url` holds a space or an ASCII control character: a byte up to 0x20, or 0x7f. `std.Uri.parse` keeps them,
/// and `std.http` writes a path into the request line as it is, so a CR or LF there starts a header of the URL's own.
/// No URL the engine reads holds one: `classify`, `discovery.parseUrl` and `io/http.zig` `parseUrl` refuse it, and
/// `classify` refuses it because `discovery.parseUrl` does (the `mcp_elicitation_url` fuzz target). Core's copy is in
/// `core/shared/url_authority.zig`; `core/mcp_host/wire_tests.zig` checks that the two agree.
pub fn hasSpaceOrControl(url: []const u8) bool {
    for (url) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return true;
    }
    return false;
}

/// Whether `text` is one or more ASCII digits: `std.fmt.parseInt` also takes a sign and separators, which no port has.
/// `discovery.parseUrl` reads its port by this too, so the two never differ.
pub fn portDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

/// A port as `discovery.parseUrl` reads one: digits that fit a `u16`.
fn isPort(digits: []const u8) bool {
    if (!portDigits(digits)) return false;
    _ = std.fmt.parseInt(u16, digits, 10) catch return false;
    return true;
}

/// Whether `url` writes its port with anything but digits, for a host that is not bracketed: `https://x.test:+80/x`
/// and `https://x.test:8_0/x` read as a URL to `std.Uri.parse`, and `discovery.parseUrl` refuses them. Every rule that
/// reads a URL by `std.Uri.parse` asks this too, and `core/mcp_host/wire_tests.zig` checks that core's copy agrees.
pub fn authorityPortIsBad(url: []const u8) bool {
    const host_port = hostPort(url) orelse return false;
    if (host_port.len == 0 or host_port[0] == '[') return false;
    const colon = std.mem.findScalarLast(u8, host_port, ':') orelse return false;
    return !portDigits(host_port[colon + 1 ..]);
}

/// The host and port of `url`, without any `userinfo@` before them, or null
/// when `url` has no authority at all. RFC 3986: authority = [ userinfo "@" ]
/// host [ ":" port ], so a `:` in the userinfo is no port.
fn hostPort(url: []const u8) ?[]const u8 {
    const separator = std.mem.find(u8, url, "://") orelse return null;
    const after = url[separator + 3 ..];
    const authority = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    return if (std.mem.findScalarLast(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
}

/// The host of `url` as it is shown to the person, null when `url` has none. For a URL `classify` calls `ok`. The
/// bytes are `buffer`'s or `url`'s.
pub fn hostOf(uri: std.Uri, buffer: *[std.Io.net.HostName.max_len]u8) ?[]const u8 {
    const component = uri.host orelse return null;
    const host = component.toRaw(buffer) catch return null;
    return if (host.len == 0) null else host;
}

/// Loopback is decided on the host as written, never on its percent-decoded form: `%6cocalhost` is not `localhost`.
fn isLoopbackHttp(uri: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return false;
    const written = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |bytes| bytes,
    };
    return std.ascii.eqlIgnoreCase(written, "localhost") or
        std.mem.eql(u8, written, "127.0.0.1") or
        std.mem.eql(u8, written, "[::1]");
}
