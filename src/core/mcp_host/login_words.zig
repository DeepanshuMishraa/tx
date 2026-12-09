//! Why an MCP server needs a login, and the words for it. Every surface that
//! says it, `tx mcp show` and its JSON, the `/mcp` status line, `/trace`,
//! the model's `capability_search` answer, and the sign-in's own report, gets
//! the words from here, so they can't drift apart.
//!
//! The reason is the server's own answer, so its text is untrusted: it is
//! made terminal-safe and cut where it is written, never earlier. Its words
//! go in double quotes inside tx's sentence, with any quote or backslash in
//! them escaped, so they can't end the sentence or begin one of tx's own, and
//! its error shows only when it is a plain token. Pure, and it imports only
//! the standard library, `text_utils`, and the bounds of the engine's
//! challenge parser.
//!
//! `tests/tla/mcp_host/SignIn.tla` says when each reason can happen.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const text_utils = @import("../shared/text_utils.zig");
const discovery = @import("../../mcp/auth/discovery.zig");

const Allocator = std.mem.Allocator;

/// The longest `error` the server names that tx keeps, and the longest
/// `error_description`: the engine's own bounds, so what the engine keeps is
/// what fits here (`src/mcp/auth/discovery.zig`).
const max_code_bytes = discovery.max_error_bytes;
const max_description_bytes = discovery.max_description_bytes;

/// The most bytes of a failed sign-in's text that a surface shows: the
/// refusal's words, which carry the server's own, with tx's sentence around
/// them.
pub const max_failure_bytes = 600;

pub const Reason = struct {
    kind: Kind = .none,
    /// `login_refused`: the `error` and `error_description` the server's
    /// 401 named, or null when it named none. `refresh_refused`: the
    /// authorization server's error. Borrowed from whoever made the reason.
    code: ?[]const u8 = null,
    description: ?[]const u8 = null,

    pub const Kind = enum {
        /// No login is held, or nothing more is known: the words say `needs login`.
        none,
        /// The server refused the login tx sent: a 401 to a request that
        /// carried its token, which no refresh could fix.
        login_refused,
        /// The authorization server refused the refresh that would have
        /// kept the login. The words stay as they were.
        refresh_refused,
        /// The server wants more scopes than the login has.
        more_scopes,
    };
};

/// A reason kept in place, so a server's flags hold it without an
/// allocation: the text is cut at the bounds.
pub const Held = struct {
    kind: Reason.Kind = .none,
    code_len: u8 = 0,
    code: [max_code_bytes]u8 = undefined,
    description_len: u16 = 0,
    description: [max_description_bytes]u8 = undefined,

    pub fn set(h: *Held, reason: Reason) void {
        h.* = .{ .kind = reason.kind };
        if (reason.code) |text| {
            h.code_len = @intCast(@min(text.len, h.code.len));
            @memcpy(h.code[0..h.code_len], text[0..h.code_len]);
        }
        if (reason.description) |text| {
            h.description_len = @intCast(@min(text.len, h.description.len));
            @memcpy(h.description[0..h.description_len], text[0..h.description_len]);
        }
    }

    pub fn clear(h: *Held) void {
        h.kind = .none;
        h.code_len = 0;
        h.description_len = 0;
    }

    /// The reason, borrowing `h`.
    pub fn view(h: *const Held) Reason {
        return .{
            .kind = h.kind,
            .code = if (h.code_len > 0) h.code[0..h.code_len] else null,
            .description = if (h.description_len > 0) h.description[0..h.description_len] else null,
        };
    }
};

/// `reason` with its text copied into `alloc`.
pub fn copy(alloc: Allocator, reason: Reason) Allocator.Error!Reason {
    return .{
        .kind = reason.kind,
        .code = if (reason.code) |text| try alloc.dupe(u8, text) else null,
        .description = if (reason.description) |text| try alloc.dupe(u8, text) else null,
    };
}

/// Which login the server refused.
const Which = enum { saved, new };

/// `NAME refused the saved login (invalid_token: "No authorization provided")`,
/// with no closing period, so a caller puts it in a sentence. Without the
/// server's words it is `NAME refused the saved login`. Null when the
/// reason isn't a refused login. The description is the server's and goes in
/// quotes, terminal-safe and cut at its bound, so it can't close the sentence.
/// The error shows only when it is a plain token (RFC 6750 allows only a few
/// characters); any other is left out.
pub fn refusal(arena: Allocator, name: []const u8, reason: Reason, which: Which) Allocator.Error!?[]const u8 {
    if (reason.kind != .login_refused) return null;
    const server = try safe(arena, name, 160);
    const what = switch (which) {
        .saved => "saved",
        .new => "new",
    };
    const code = if (reason.code) |text| (if (isLogSafeCode(text)) text else "") else "";
    const description = if (reason.description) |text| try quoted(arena, text, max_description_bytes) else "";
    if (code.len > 0 and description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s}: {s})", .{ server, what, code, description });
    if (code.len > 0 or description.len > 0) return try fmt_rt.allocPrint(arena, "{s} refused the {s} login ({s})", .{ server, what, if (code.len > 0) code else description });
    return try fmt_rt.allocPrint(arena, "{s} refused the {s} login", .{ server, what });
}

/// What a server that waits for a login is short of, in a few words, for the
/// status line and the `/trace` problem: the refusal, or `needs login`.
pub fn attention(reason: Reason) []const u8 {
    return switch (reason.kind) {
        .login_refused => "refused the saved login",
        .none, .refresh_refused, .more_scopes => "needs login",
    };
}

/// The line `tx mcp show` and its JSON `error` carry for a server that needs
/// a login: the refusal with a closing period, or null when the reason adds
/// nothing to `needs login`.
pub fn errorText(arena: Allocator, name: []const u8, reason: Reason) Allocator.Error!?[]const u8 {
    const sentence = try refusal(arena, name, reason, .saved) orelse return null;
    return try fmt_rt.allocPrint(arena, "{s}.", .{sentence});
}

fn safe(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    return (try text_utils.encodeTerminalSafeInline(arena, raw, max)).bytes;
}

/// `raw` in double quotes, terminal-safe and cut at `max` bytes. A quote or a
/// backslash in it is escaped with a backslash before it is cut, so the text
/// can't end its quotes, and a backslash at its end can't escape the closing
/// one. Empty when nothing of `raw` is visible.
fn quoted(arena: Allocator, raw: []const u8, max: usize) Allocator.Error![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (raw) |c| {
        if (c == '"' or c == '\\') try escaped.append(arena, '\\');
        try escaped.append(arena, c);
    }
    const text = try safe(arena, escaped.items, max);
    if (text.len == 0) return "";
    return try fmt_rt.allocPrint(arena, "\"{s}\"", .{text});
}

/// An `error` that is a plain token, which may go in a log; anything else is
/// not named there.
pub fn isLogSafeCode(code: []const u8) bool {
    if (code.len == 0 or code.len > max_code_bytes) return false;
    for (code) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}
