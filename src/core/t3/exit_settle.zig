//! Settles the T3 thread of a Tx that is closing. Rex kills a closed pane's
//! processes about half a second after its SIGHUP, often before a settle
//! reaches T3, so Tx hands the settle to this mode in a process of its own
//! session, which the pane's hang-up and kill miss.
const std = @import("std");
const connection = @import("connection.zig");
const Session = @import("session.zig").Session;
const process_group = @import("../shared/process_group.zig");
const self_exe = @import("../shared/self_exe.zig");

pub const mode = "--tx-internal-t3-settle";

pub const Target = struct {
    thread_id: []const u8,
    origin: []const u8,
    token_file: []const u8,
};

pub fn targetFromRaw(raw_args: []const [*:0]const u8) ?Target {
    if (raw_args.len != 5 or !std.mem.eql(u8, std.mem.span(raw_args[1]), mode)) return null;
    const thread_id = std.mem.span(raw_args[2]);
    if (thread_id.len == 0) return null;
    return .{ .thread_id = thread_id, .origin = std.mem.span(raw_args[3]), .token_file = std.mem.span(raw_args[4]) };
}

/// Starts the settle in a detached process and returns without waiting.
/// Nothing waits for it: once Tx exits it belongs to init.
pub fn spawnDetached(alloc: std.mem.Allocator, io: std.Io, target: Target) !void {
    const exe = try self_exe.pathForPeerReexec(alloc);
    defer alloc.free(exe);
    var argv = [_][]const u8{ exe, mode, target.thread_id, target.origin, target.token_file };
    _ = try process_group.spawnOutliving(io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }, .t3_settle);
}

/// The detached process's entry.
pub fn run(alloc: std.mem.Allocator, io: std.Io, target: Target) !void {
    _ = std.c.setsid();
    // It must not hold the repository's directory.
    _ = std.c.chdir("/");
    try settle(alloc, io, target);
}

/// Settles `target` over the connection Tx saved, without starting T3 or
/// pairing with it.
pub fn settle(alloc: std.mem.Allocator, io: std.Io, target: Target) !void {
    var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    const endpoint = try connection.readExisting(alloc, &client, target.origin, target.token_file);
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    const session: Session = .{ .client = &client, .endpoint = endpoint, .thread_id = target.thread_id };
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    const command_id = std.fmt.bytesToHex(bytes, .lower);
    _ = try session.settle(alloc, &command_id);
}
