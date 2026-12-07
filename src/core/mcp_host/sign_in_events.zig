//! How MCP sign-ins end, kept for `/trace` whether or not `FX_TRACE` is on:
//! a ring of the last `capacity` outcomes in this process. When it is full,
//! the oldest event goes and `dropped` counts it. The ring belongs to the
//! process, not to a host, because a reload can replace the host while the end
//! of a sign-in is still worth reading.
//!
//! An event holds the server's name from the config, a kind, a reason, and the
//! time. The kinds and reasons are closed sets, and the reasons reuse the sets
//! that already exist: `login_words.Reason.Kind` and the engine's
//! `auth.client.Failure`. No text a server sent, no token, code, address, or
//! header ever goes in (RULES.md R4.8): a reason is a fixed word.
//!
//! The runtime writes the events (`Runtime.signInEnded`) and `/trace` reads
//! them. A login has one end, the host's first: the engine's late failure after the host's
//! own end records nothing. TLA+ model: `tests/tla/mcp_host/SignIn.tla` `FailureLeavesEvent`,
//! `OneEndOneEvent` and `ProblemNamesTheEnd`.

const std = @import("std");
const mcp = @import("../../mcp/mcp.zig");
const io_mod = @import("../shared/io.zig");
const text_utils = @import("../shared/text_utils.zig");
const login_words = @import("login_words.zig");

const Allocator = std.mem.Allocator;

pub const capacity = 32;
const max_server_bytes = 64;

pub const Kind = enum {
    signed_in,
    /// The login is kept, but the request that checks it showed nothing about the token.
    signed_in_unchecked,
    sign_in_failed,
    needs_login,
    not_saved,
};

/// What the host itself ended a sign-in for, or could not do.
pub const HostReason = enum {
    browser_timeout,
    signed_out,
    config_changed,
    store_unreadable,
    store_write_failed,
};

pub const Reason = union(enum) {
    /// A login that worked: nothing went wrong.
    none,
    /// Why the server wants a login (`login_words`).
    login: login_words.Reason.Kind,
    /// Why a sign-in ended without a token (the engine's own).
    failure: mcp.auth.client.Failure,
    host: HostReason,

    /// The fixed word `/trace` shows. `login_words`' `none` is the lack of
    /// any reason, so it has its own word.
    pub fn name(reason: Reason) []const u8 {
        return switch (reason) {
            .none => "none",
            .login => |kind| if (kind == .none) "no_login" else @tagName(kind),
            .failure => |failure| @tagName(failure),
            .host => |host| @tagName(host),
        };
    }
};

pub const Event = struct {
    /// Counted from 1 over the whole process, so a gap shows what was dropped.
    sequence: u64 = 0,
    at_ms: i64 = 0,
    kind: Kind = .signed_in,
    reason: Reason = .none,
    server_len: u8 = 0,
    server_buf: [max_server_bytes]u8 = @splat(0),

    pub fn server(event: *const Event) []const u8 {
        return event.server_buf[0..event.server_len];
    }
};

/// The ring: plain data, with the time given in, so the laws hold on any input.
pub const Log = struct {
    /// Only the first `stored` slots from `head` back are read.
    events: [capacity]Event = undefined,
    head: usize = 0,
    stored: usize = 0,
    total: u64 = 0,

    pub fn push(log: *Log, server: []const u8, kind: Kind, reason: Reason, at_ms: i64) void {
        var event: Event = .{ .at_ms = at_ms, .kind = kind, .reason = reason };
        const kept = text_utils.utf8PrefixByBytes(server, max_server_bytes);
        @memcpy(event.server_buf[0..kept.len], kept);
        event.server_len = @intCast(kept.len);
        log.total +|= 1;
        event.sequence = log.total;
        log.events[log.head] = event;
        log.head = (log.head + 1) % capacity;
        log.stored = @min(log.stored + 1, capacity);
    }

    /// The events the ring let go to make room.
    pub fn dropped(log: *const Log) u64 {
        return log.total - log.stored;
    }

    /// Copies the newest events into `out`, oldest first, and returns how many.
    pub fn snapshot(log: *const Log, out: []Event) usize {
        const count = @min(log.stored, out.len);
        for (out[0..count], 0..) |*event, index| {
            event.* = log.events[(log.head + capacity - count + index) % capacity];
        }
        return count;
    }

    pub fn clear(log: *Log) void {
        log.head = 0;
        log.stored = 0;
        log.total = 0;
    }
};

/// What a reader gets: the events oldest first, owned by the allocator it gave.
pub const Snapshot = struct {
    events: []const Event,
    dropped: u64,
    capacity: usize = capacity,

    /// The newest event that says why `server` needs a login or why its
    /// sign-in failed, or null when none is kept.
    pub fn latestWhy(snap: Snapshot, server: []const u8) ?Event {
        var index = snap.events.len;
        while (index > 0) {
            index -= 1;
            const event = snap.events[index];
            if (event.kind != .needs_login and event.kind != .sign_in_failed) continue;
            if (std.mem.eql(u8, event.server(), server)) return event;
        }
        return null;
    }
};

var mutex: std.Io.Mutex = .init;
var process_log: Log = .{};

/// Keeps one event, stamped now. Any thread may call it.
pub fn record(server: []const u8, kind: Kind, reason: Reason) void {
    const at_ms = io_mod.milliTimestamp();
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    process_log.push(server, kind, reason, at_ms);
}

/// The kept events, copied into `alloc`.
pub fn snapshot(alloc: Allocator) Allocator.Error!Snapshot {
    const events = try alloc.alloc(Event, capacity);
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const count = process_log.snapshot(events);
    return .{ .events = events[0..count], .dropped = process_log.dropped() };
}

pub fn reset() void {
    const io = io_mod.getIo();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    process_log.clear();
}
