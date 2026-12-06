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
    if (origin_override.len != 0 and token_override.len == 0) return error.T3SignInRequired;
    const token_path = if (token_override.len != 0)
        token_override
    else
        try std.Io.Dir.path.join(alloc, &.{ store, if (automatic) "access-token" else "remote-access-token" });
    if (!std.Io.Dir.path.isAbsolute(token_path)) return error.InvalidT3TokenPath;
    const raw = std.Io.Dir.cwd().readFileAlloc(io, token_path, alloc, .limited(max_secret_bytes)) catch |err| switch (err) {
        error.FileNotFound => if (automatic and token_override.len == 0)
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

test "local credential output accepts a single token and refuses CLI prose" {
    try std.testing.expect(isToken("fixture-one.fixture_two.fixture3"));
    try std.testing.expect(!isToken("copy this token"));
    try std.testing.expect(!isToken("token\nother"));
    try std.testing.expect(!isToken(""));
}
