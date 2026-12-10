//! Resolves the terminal's saved connection and pairs with a local T3 service.
const std = @import("std");
const rpc = @import("rpc.zig");
const io_mod = @import("../shared/io.zig");
const profiles = @import("../shared/profile_paths.zig");
const bounded_process = @import("../shared/bounded_process.zig");
const secret = @import("../auth/secret.zig");

const Allocator = std.mem.Allocator;
const max_secret_bytes = 16 * 1024;

pub fn read(alloc: Allocator, client: *std.http.Client, origin_override: []const u8, token_override: []const u8) !rpc.Endpoint {
    return readWithPolicy(alloc, client, origin_override, token_override, true);
}

/// Loads the saved connection without starting a service or pairing.
pub fn readExisting(alloc: Allocator, client: *std.http.Client, origin_override: []const u8, token_override: []const u8) !rpc.Endpoint {
    return readWithPolicy(alloc, client, origin_override, token_override, false);
}

fn readWithPolicy(alloc: Allocator, client: *std.http.Client, origin_override: []const u8, token_override: []const u8, allow_start: bool) !rpc.Endpoint {
    const io = client.io;
    const home = io_mod.homeDir();
    const profile = (try profiles.activeRoot(alloc, home)) orelse return error.T3ProfileUnavailable;
    const store = try std.Io.Dir.path.join(alloc, &.{ profile, "t3" });
    const origin_path = try std.Io.Dir.path.join(alloc, &.{ store, "server-url" });
    const saved_origin = if (origin_override.len == 0)
        std.Io.Dir.cwd().readFileAlloc(io, origin_path, alloc, .limited(4096)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        }
    else
        null;
    const automatic = origin_override.len == 0 and saved_origin == null;
    const origin = if (origin_override.len != 0)
        origin_override
    else if (saved_origin) |saved|
        std.mem.trim(u8, saved, " \t\r\n")
    else
        try localOrigin(alloc, io, home);
    if (automatic and allow_start) try ensureLocalServer(alloc, io, home, origin);
    if (origin_override.len != 0 and token_override.len == 0) return error.T3SignInRequired;
    const token_path = if (token_override.len != 0)
        token_override
    else
        try std.Io.Dir.path.join(alloc, &.{ store, if (automatic) "access-token" else "remote-access-token" });
    if (!std.Io.Dir.path.isAbsolute(token_path)) return error.InvalidT3TokenPath;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, token_path, alloc, .limited(max_secret_bytes)) catch |err| switch (err) {
        error.FileNotFound => if (automatic and token_override.len == 0 and allow_start)
            try pairLocal(alloc, io, store, token_path)
        else
            return error.T3SignInRequired,
        else => return err,
    };
    return .{ .origin = origin, .bearer = std.mem.trim(u8, raw, " \t\r\n") };
}

fn localOrigin(alloc: Allocator, io: std.Io, home: ?[]const u8) ![]const u8 {
    const base = io_mod.getenv("T3CODE_HOME") orelse if (home) |user_home|
        try std.Io.Dir.path.join(alloc, &.{ user_home, ".t3" })
    else
        return "http://127.0.0.1:3773";
    if (!std.Io.Dir.path.isAbsolute(base)) return error.InvalidT3Home;
    const path = try std.Io.Dir.path.join(alloc, &.{ base, "userdata", "server-runtime.json" });
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return "http://127.0.0.1:3773",
        else => return err,
    };
    const Runtime = struct { port: u16 };
    const runtime = try std.json.parseFromSliceLeaky(Runtime, alloc, bytes, .{ .ignore_unknown_fields = true });
    if (runtime.port == 0) return error.InvalidT3Port;
    return alloc.print("http://127.0.0.1:{d}", .{runtime.port});
}

var server_start_mutex: std.Io.Mutex = .init;
const server_ready_timeout_ms = 30_000;
const server_ready_poll_ms = 250;

/// Starts `t3 serve` when nothing answers at the local `origin`, so Tx works
/// without the desktop app open. The server runs in its own process group
/// and outlives Tx, so other Tx tabs and the app can share it.
fn ensureLocalServer(alloc: Allocator, io: std.Io, home: ?[]const u8, origin: []const u8) !void {
    const uri = std.Uri.parse(origin) catch return error.InvalidT3Origin;
    const port = uri.port orelse return error.InvalidT3Origin;
    if (answers(io, port)) return;

    // Concurrent reads start one server; the rest wait for it.
    server_start_mutex.lockUncancelable(io);
    defer server_start_mutex.unlock(io);
    if (answers(io, port)) return;

    const port_text = try std.fmt.allocPrint(alloc, "{d}", .{port});
    var child = std.process.spawn(io, .{
        .argv = &.{ "nohup", "t3", "serve", "--no-browser", "--mode", "desktop", "--port", port_text, home orelse "/" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    }) catch |err| return switch (err) {
        error.FileNotFound => error.T3CliUnavailable,
        else => err,
    };
    // Reaps the server whenever it exits, so it never lingers as a zombie.
    const reaper = std.Thread.spawn(.{}, reapServer, .{ child, io }) catch {
        child.kill(io);
        return error.T3ServerStartFailed;
    };
    reaper.detach();

    var waited: u64 = 0;
    while (waited < server_ready_timeout_ms) : (waited += server_ready_poll_ms) {
        io.sleep(.fromMilliseconds(server_ready_poll_ms), .awake) catch |err| return err;
        if (answers(io, port)) return;
    }
    return error.T3ServerStartFailed;
}

fn reapServer(child: std.process.Child, io: std.Io) void {
    var owned = child;
    _ = owned.wait(io) catch {};
}

/// Whether something accepts connections on the loopback `port`.
fn answers(io: std.Io, port: u16) bool {
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(port) };
    const stream = address.connect(io, .{ .mode = .stream }) catch return false;
    stream.close(io);
    return true;
}

fn pairLocal(alloc: Allocator, io: std.Io, store: []const u8, token_path: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    const argv = &.{ "t3", "auth", "session", "issue", "--token-only", "--scope", "orchestration:read", "--scope", "orchestration:operate", "--label", "Tx terminal" };
    const result = switch (bounded_process.run(alloc, io, .{
        .argv = argv,
        .stdout_limit = 64 * 1024,
        .stderr_limit = 16 * 1024,
        .timeout_ms = 15_000,
        .scrub_abandoned_stdout = true,
    })) {
        .finished => |result| (result catch |err| switch (err) {
            error.FileNotFound => return error.T3CliUnavailable,
            else => return err,
        }),
        .cancelled => return error.Canceled,
        .unavailable => |err| return err,
    };
    defer secret.zeroAndFree(alloc, result.stdout);
    defer secret.zeroAndFree(alloc, result.stderr);
    if (result.term != .exited or result.term.exited != 0) return error.T3PairingCommandFailed;
    const value = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (!isToken(value)) return error.InvalidT3PairingResponse;
    const token = try alloc.dupe(u8, value);
    errdefer secret.zeroAndFree(alloc, token);
    try cwd.createDirPath(io, store);
    var file = try cwd.createFileAtomic(io, token_path, .{ .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, token);
    file.link(io) catch |err| switch (err) {
        error.PathAlreadyExists => {
            const existing = try cwd.readFileAlloc(io, token_path, alloc, .limited(max_secret_bytes));
            secret.zeroAndFree(alloc, token);
            return existing;
        },
        else => return err,
    };
    return token;
}

fn isToken(value: []const u8) bool {
    if (value.len == 0 or value.len > max_secret_bytes) return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '-' and byte != '_') return false;
    }
    return true;
}
