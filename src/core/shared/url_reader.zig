//! Reads an http or https URL into its parts, and writes it for display
//! with its secrets hidden. A URL that any reader that follows the URL specs
//! (RFC 3986 and WHATWG) could read in another way is `.unreadable`, and its
//! display shows nothing of it. Pure: no I/O, no allocation.
const std = @import("std");
const text_utils = @import("text_utils.zig");

/// The parts of a readable URL. Each is a slice of the text given to `read`.
pub const Url = struct {
    /// `http` or `https`, in the case it was written.
    scheme: []const u8,
    /// The authority holds user info before its last `@`.
    has_user_info: bool,
    /// A name, or an IPv6 address with its brackets.
    host: []const u8,
    /// The digits after the host's `:`, which can be empty. Null with no `:`.
    port: ?[]const u8,
    /// The host and its `:port` as written: the authority after its user info.
    host_and_port: []const u8,
    /// The index in the text given to `read` where the authority ends and
    /// the path, query and fragment start.
    authority_end: usize,
    /// From the end of the authority to the first `?` or `#`.
    path: []const u8,
    /// After the first `?` that follows the authority, up to the first `#`.
    query: ?[]const u8,
    /// After the first `#` that follows the authority.
    fragment: ?[]const u8,
};

/// Why `read` cannot read a text: the one check in it that failed.
pub const Unreadable = enum {
    /// Nothing is left after the trim.
    empty,
    /// A byte below 0x20, or 0x7f.
    control_byte,
    /// It does not start with `http://` or `https://`, in any case.
    no_http_scheme,
    space_in_authority,
    /// WHATWG ends the authority at a `\`, and fx does not.
    backslash_in_authority,
    /// No host after the scheme or the user info, or `[]`.
    empty_host,
    /// A `[` with no `]`.
    ipv6_not_closed,
    /// A `%` in the brackets, which starts an IPv6 zone.
    ipv6_zone,
    /// A byte in the brackets that is not a hex digit, `:` or `.`.
    bad_ipv6_byte,
    /// Text after the `]` that is not a `:` and a port.
    text_after_ipv6,
    /// A `%` in a name host, which percent decoding can change.
    percent_in_host,
    /// One of `forbidden_host_bytes` in a name host.
    bad_host_byte,
    /// A byte above 0x7f in a name host, which IDNA can change.
    non_ascii_host,
    /// A port that is not all digits, or is past `max_port`.
    bad_port,
};

pub const Reading = union(enum) {
    url: Url,
    unreadable: Unreadable,
};

/// The bytes that `web_fetch` trims from a URL.
const trimmed_bytes = " \t\r\n";
/// Bytes that IDNA or percent decoding can change, or that end a host in
/// some reader, so a name host that holds one has no single reading.
const forbidden_host_bytes = " #%/:<>?@[\\]^|";
const redacted_text = "[redacted]";
const unreadable_text = "[redacted URL]";
const max_port: u32 = 65535;

/// Reads `text` as an http or https URL, or gives the reason it cannot.
pub fn read(text: []const u8) Reading {
    const lead = text.len - std.mem.trimStart(u8, text, trimmed_bytes).len;
    const url = std.mem.trim(u8, text, trimmed_bytes);
    if (url.len == 0) return .{ .unreadable = .empty };
    for (url) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .{ .unreadable = .control_byte };
    }
    const scheme = schemeOf(url) orelse return .{ .unreadable = .no_http_scheme };
    const authority_start = scheme.len + "://".len;
    const authority_end = std.mem.findAnyPos(u8, url, authority_start, "/?#") orelse url.len;
    const authority = url[authority_start..authority_end];
    if (std.mem.findAny(u8, authority, " \\")) |at| {
        return .{ .unreadable = if (authority[at] == ' ') .space_in_authority else .backslash_in_authority };
    }

    const user_info_end = std.mem.findScalarLast(u8, authority, '@');
    const host_and_port = if (user_info_end) |at| authority[at + 1 ..] else authority;
    const host_end = switch (hostEnd(host_and_port)) {
        .end => |end| end,
        .unreadable => |reason| return .{ .unreadable = reason },
    };
    const host = host_and_port[0..host_end];
    const after_host = host_and_port[host_end..];
    const port: ?[]const u8 = if (after_host.len == 0) null else after_host[1..];
    if (port) |digits| {
        if (!isPort(digits)) return .{ .unreadable = .bad_port };
    }

    const rest = url[authority_end..];
    const query_start = std.mem.findScalar(u8, rest, '?');
    const fragment_start = std.mem.findScalar(u8, rest, '#');
    const path_end = std.mem.findAny(u8, rest, "?#") orelse rest.len;
    const query: ?[]const u8 = if (query_start) |start| query: {
        if (fragment_start) |hash| {
            if (hash < start) break :query null;
        }
        break :query rest[start + 1 .. fragment_start orelse rest.len];
    } else null;

    return .{ .url = .{
        .scheme = scheme,
        .has_user_info = user_info_end != null,
        .host = host,
        .port = port,
        .host_and_port = host_and_port,
        .authority_end = lead + authority_end,
        .path = rest[0..path_end],
        .query = query,
        .fragment = if (fragment_start) |hash| rest[hash + 1 ..] else null,
    } };
}

/// Writes `text` for display: a readable URL with its user info, its
/// credential values, and its path segments that hold a known token shown as
/// `[redacted]`, and anything else as `[redacted URL]`. Writing its own
/// output again gives the same output.
pub fn writeDisplay(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    const url = switch (read(text)) {
        .url => |url| url,
        .unreadable => return writer.writeAll(unreadable_text),
    };
    try writer.writeAll(url.scheme);
    try writer.writeAll("://");
    if (url.has_user_info) try writer.writeAll(redacted_text ++ "@");
    try writer.writeAll(url.host);
    if (url.port) |port| {
        try writer.writeByte(':');
        try writer.writeAll(port);
    }
    var segments = std.mem.splitScalar(u8, url.path, '/');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try writer.writeByte('/');
        first = false;
        try writer.writeAll(shownSegment(segment));
    }
    if (url.query) |query| {
        try writer.writeByte('?');
        try writePairs(writer, query);
    }
    if (url.fragment) |fragment| {
        try writer.writeByte('#');
        try writePairs(writer, fragment);
    }
}

/// A path segment, the text between two `/`, as every surface shows it:
/// `[redacted]` when it holds a known token shape, such as a GitHub token or
/// an API key in a webhook path, and as written otherwise. A secret in a path
/// with no known token shape still shows.
pub fn shownSegment(segment: []const u8) []const u8 {
    return if (text_utils.hasSecretToken(segment)) redacted_text else segment;
}

/// `writeDisplay` into memory that the caller owns.
pub fn displayAlloc(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeDisplay(&out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `text_utils.maskSecrets` over `text`, except that each http or https
/// URL in it that already reads as `writeDisplay` shows it stays as it is:
/// a second mask would cut its tail after a credential key it already
/// hides. A URL runs to whitespace, a quote, `<`, `>` or a backtick. Other
/// text keeps its mask. The result lives in `arena`, or is `text` itself.
pub fn maskSecretsKeepingShownUrls(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var masked_from: usize = 0;
    var kept_any = false;
    var index: usize = 0;
    while (index < text.len) {
        const start = nextUrlStart(text, index) orelse break;
        const end = std.mem.findAnyPos(u8, text, start, url_span_ends) orelse text.len;
        const span = text[start..end];
        index = end;
        const shown = try displayAlloc(arena, span);
        if (!std.mem.eql(u8, shown, span)) continue;
        try out.appendSlice(arena, try text_utils.maskSecrets(arena, text[masked_from..start]));
        try out.appendSlice(arena, span);
        masked_from = end;
        kept_any = true;
    }
    if (!kept_any) return text_utils.maskSecrets(arena, text);
    try out.appendSlice(arena, try text_utils.maskSecrets(arena, text[masked_from..]));
    return out.items;
}

/// The bytes that end a URL in free text.
const url_span_ends = " \t\r\n\"'<>`";

/// Where the next `http://` or `https://`, in any case, starts at or after `from`.
fn nextUrlStart(text: []const u8, from: usize) ?usize {
    var index = from;
    while (index < text.len) : (index += 1) {
        if (schemeOf(text[index..]) != null) return index;
    }
    return null;
}

/// The scheme of `url` when it starts with `http://` or `https://` in any case.
fn schemeOf(url: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) return url[0.."https".len];
    if (std.ascii.startsWithIgnoreCase(url, "http://")) return url[0.."http".len];
    return null;
}

const HostEnd = union(enum) {
    end: usize,
    unreadable: Unreadable,
};

/// The end of the host at the start of `host_and_port`. What follows it is
/// nothing or a `:`. Unreadable when the host is empty or has no single
/// reading.
fn hostEnd(host_and_port: []const u8) HostEnd {
    if (host_and_port.len > 0 and host_and_port[0] == '[') {
        const close = std.mem.findScalar(u8, host_and_port, ']') orelse return .{ .unreadable = .ipv6_not_closed };
        const address = host_and_port[1..close];
        if (address.len == 0) return .{ .unreadable = .empty_host };
        for (address) |byte| {
            if (byte == '%') return .{ .unreadable = .ipv6_zone };
            if (!std.ascii.isHex(byte) and byte != ':' and byte != '.') return .{ .unreadable = .bad_ipv6_byte };
        }
        const end = close + 1;
        if (end < host_and_port.len and host_and_port[end] != ':') return .{ .unreadable = .text_after_ipv6 };
        return .{ .end = end };
    }
    const end = std.mem.findScalar(u8, host_and_port, ':') orelse host_and_port.len;
    if (end == 0) return .{ .unreadable = .empty_host };
    for (host_and_port[0..end]) |byte| {
        if (byte == '%') return .{ .unreadable = .percent_in_host };
        if (byte > 0x7f) return .{ .unreadable = .non_ascii_host };
        if (std.mem.findScalar(u8, forbidden_host_bytes, byte) != null) return .{ .unreadable = .bad_host_byte };
    }
    return .{ .end = end };
}

/// All digits and at most `max_port`. Empty is a port, as the specs allow.
fn isPort(digits: []const u8) bool {
    var value: u32 = 0;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return false;
        value = value * 10 + (byte - '0');
        if (value > max_port) return false;
    }
    return true;
}

/// Writes `pairs`, a query or a fragment, split on `&`. In each segment,
/// every `=` ends a key: the text since the segment start or the previous
/// `=`. After the first `=` whose key is a credential key, the rest of the
/// segment shows as `[redacted]`, so a credential in a nested URL such as
/// `next=https://other.example/cb?token=abc` stays hidden. A first key, or a
/// segment with no `=`, that holds a known token shows as one `[redacted]`,
/// and so does a value after the first `=` that holds one. Everything
/// else shows as written, so a search URL stays readable, and a secret under
/// another key with no known token shape shows.
fn writePairs(writer: *std.Io.Writer, pairs: []const u8) std.Io.Writer.Error!void {
    var segments = std.mem.splitScalar(u8, pairs, '&');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try writer.writeByte('&');
        first = false;
        if (redactedValueStart(segment)) |value_start| {
            try writer.writeAll(segment[0..value_start]);
            try writer.writeAll(redacted_text);
        } else {
            try writer.writeAll(segment);
        }
    }
}

/// Where the hidden part of a `&` segment starts: at its start when its first
/// key holds a known token, or after the `=` that follows a credential key or
/// comes before a known token. Null when it all shows.
fn redactedValueStart(segment: []const u8) ?usize {
    const first_equals = std.mem.findScalar(u8, segment, '=') orelse segment.len;
    if (text_utils.hasSecretToken(segment[0..first_equals])) return 0;
    if (first_equals == segment.len) return null;
    if (text_utils.hasSecretToken(segment[first_equals + 1 ..])) return first_equals + 1;
    var key_start: usize = 0;
    var equals = first_equals;
    while (true) {
        if (isCredentialKey(segment[key_start..equals])) return equals + 1;
        key_start = equals + 1;
        equals = std.mem.findScalarPos(u8, segment, key_start, '=') orelse return null;
    }
}

/// The one list of query and fragment keys whose values are credentials
/// (R1.8). A key is percent-decoded and compared in any case. It matches
/// when it holds one of `credential_key_parts` anywhere, or when its last
/// word, a run of letters and digits, is one of `credential_keys`: so
/// `api-key`, `#key`, `a?sig` and `X-Goog-Sig` match, and `monkey`,
/// `keyword` and `sigma` do not.
const credential_key_parts = [_][]const u8{
    "password",
    "passwd",
    "token",
    "api_key",
    "apikey",
    "secret",
    "signature",
    "authorization",
    "cookie",
    "credential",
    "access_key",
    "private_key",
};
/// Short keys that would match too many other keys as a part.
const credential_keys = [_][]const u8{ "key", "sig" };
/// A longer key is taken as a credential key, since it is not compared.
const max_compared_key_bytes = 256;

fn isCredentialKey(raw_key: []const u8) bool {
    var buffer: [max_compared_key_bytes]u8 = undefined;
    const key = percentDecodedLower(raw_key, &buffer) orelse return true;
    const word = lastWord(key);
    for (credential_keys) |exact| {
        if (std.mem.eql(u8, word, exact)) return true;
    }
    for (credential_key_parts) |part| {
        if (std.mem.find(u8, key, part) != null) return true;
    }
    return false;
}

/// The last run of ASCII letters and digits in `text`.
fn lastWord(text: []const u8) []const u8 {
    var end = text.len;
    while (end > 0 and !std.ascii.isAlphanumeric(text[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and std.ascii.isAlphanumeric(text[start - 1])) start -= 1;
    return text[start..end];
}

/// `text` with each `%XX` decoded and ASCII letters in lowercase, in
/// `buffer`. Null when it does not fit.
fn percentDecodedLower(text: []const u8, buffer: []u8) ?[]const u8 {
    var len: usize = 0;
    var index: usize = 0;
    while (index < text.len) : (len += 1) {
        if (len == buffer.len) return null;
        var byte = text[index];
        index += 1;
        if (byte == '%') {
            if (hexByte(text[index..])) |decoded| {
                byte = decoded;
                index += 2;
            }
        }
        buffer[len] = std.ascii.toLower(byte);
    }
    return buffer[0..len];
}

/// The byte that the two hex digits at the start of `text` encode.
fn hexByte(text: []const u8) ?u8 {
    if (text.len < 2) return null;
    const high = std.fmt.charToDigit(text[0], 16) catch return null;
    const low = std.fmt.charToDigit(text[1], 16) catch return null;
    return high * 16 + low;
}
