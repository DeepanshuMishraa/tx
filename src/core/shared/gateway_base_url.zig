//! What `FX_GATEWAY_BASE_URL` means: unset, accepted, or refused with a reason. Every reader of the variable asks
//! `decide`. The startup warning names the value and the reason through `warningText`. Pure: `decide` allocates
//! nothing, and `warningText` allocates only the text it returns.

const std = @import("std");
const fmt_rt = @import("fmt_rt.zig");
const text_utils = @import("text_utils.zig");
const url_authority = @import("url_authority.zig");
const url_reader = @import("url_reader.zig");

const Allocator = std.mem.Allocator;

pub const env_name = "FX_GATEWAY_BASE_URL";

/// The most bytes of the value the warning shows before `…`.
pub const max_shown_bytes = 200;

pub const Refusal = enum {
    invalid_url,
    not_http,
    has_credentials,
    no_port,
    host_not_loopback,

    fn reason(self: Refusal) []const u8 {
        return switch (self) {
            .invalid_url => "it is not a valid URL",
            .not_http => "it is not an http:// address",
            .has_credentials => "it has a user name or password",
            .no_port => "it has no port",
            .host_not_loopback => "its host is not a loopback address",
        };
    }
};

pub const Decision = union(enum) {
    unset,
    accepted: []const u8,
    refused: Refusal,
};

/// An empty or all-space value is unset. An accepted value is returned exactly as given, never trimmed.
pub fn decide(value: ?[]const u8) Decision {
    const raw = value orelse return .unset;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return .unset;
    if (refusalOf(raw)) |refusal| return .{ .refused = refusal };
    return .{ .accepted = raw };
}

/// The first rule `url` breaks, or null when it is a loopback http URL with a port. The gateway client trusts a
/// base URL only when this is null, because the base URL carries the bearer token.
fn refusalOf(url: []const u8) ?Refusal {
    // std.http writes the path into the request line as it is, so a CR or LF there would start a header.
    if (url_authority.hasSpaceOrControl(url)) return .invalid_url;
    if (url_authority.bracketedAuthorityIsBad(url) or url_authority.authorityPortIsBad(url)) return .invalid_url;
    const uri = std.Uri.parse(url) catch return .invalid_url;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return .not_http;
    if (uri.user != null or uri.password != null) return .has_credentials;
    if (uri.port == null) return .no_port;
    const host_component = uri.host orelse return .invalid_url;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = host_component.toRaw(&host_buf) catch return .invalid_url;
    if (isLoopbackHost(host)) return null;
    return .host_not_loopback;
}

fn isLoopbackHost(host: []const u8) bool {
    return std.mem.eql(u8, host, "127.0.0.1") or
        std.ascii.eqlIgnoreCase(host, "localhost") or
        std.mem.eql(u8, host, "[::1]");
}

/// The one-line warning for a refused value. The value is shown as `url_reader.writeDisplay` shows it, with its
/// control and invalid bytes escaped, and at most `max_shown_bytes` bytes. Caller owns the result.
pub fn warningText(alloc: Allocator, value: []const u8, refusal: Refusal) error{OutOfMemory}![]u8 {
    const displayed = try url_reader.displayAlloc(alloc, value);
    defer alloc.free(displayed);

    const shown = try alloc.print("{f}", .{text_utils.terminalSafeTextLine(displayed)});
    defer alloc.free(shown);

    // `shown` is valid UTF-8, because `terminalSafeTextLine` escapes every invalid byte.
    const cut = text_utils.utf8BackwardBoundary(shown, max_shown_bytes);
    const ellipsis: []const u8 = if (cut < shown.len) "…" else "";
    return fmt_rt.allocPrint(
        alloc,
        "{s}={s}{s} is ignored: {s}. fx uses the default gateway; this variable takes only a loopback http:// address with a port, such as http://127.0.0.1:8080.",
        .{ env_name, shown[0..cut], ellipsis, refusal.reason() },
    );
}
