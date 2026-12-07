const std = @import("std");
const io_mod = @import("../shared/io.zig");
const child_env = @import("../child_env/child_env.zig");

const Allocator = std.mem.Allocator;
const session_id_random_bytes: usize = 9;
const session_id_encoded_bytes = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(session_id_random_bytes);
const terminal_session_id_prefix = "shell-";
const terminal_session_id_random_bytes: usize = 16;

pub fn sessionDirPath(alloc: Allocator, sessions_dir: []const u8, session_id: []const u8) ![]u8 {
    try validateSessionId(session_id);
    return std.Io.Dir.path.join(alloc, &.{ sessions_dir, session_id });
}

/// The sessions v2 root inside the v1 sessions folder. No v1 id can take
/// this name in any case (macOS folders are case-insensitive by default),
/// so every scan of the v1 folder skips it and no v1 path reaches it.
pub const sessions_v2_dir = "v2";

pub fn validateSessionId(session_id: []const u8) !void {
    if (session_id.len == 0 or session_id.len > 255 or
        std.mem.eql(u8, session_id, ".") or std.mem.eql(u8, session_id, "..") or
        std.ascii.eqlIgnoreCase(session_id, sessions_v2_dir))
    {
        return error.InvalidSessionId;
    }
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidSessionId;
        }
    }
}

/// The chat of the outer fx, when a command of another fx started this fx:
/// the `FX_SESSION_ID` that `environment` holds, if it is a session id.
/// `environment` is the one a program starts from; null means fx's own, the
/// environment this fx started with. Null for an fx that no other fx
/// started. Every program and hook of this fx gets it as
/// `FX_PARENT_SESSION_ID` (`child_env.Identity.parent_session_id`).
/// Borrows from `environment`, or from fx's own.
pub fn outerChat(environment: ?*const std.process.Environ.Map) ?[]const u8 {
    const inherited = if (environment) |map| map.get(child_env.session_id_name) else io_mod.getenv(child_env.session_id_name);
    const id = inherited orelse return null;
    validateSessionId(id) catch return null;
    return id;
}

/// The ID of the session a folder names, for `--resume <folder>`. The folder
/// must sit directly in `sessions_v2_root`. Both paths are resolved first, so
/// a symlink or `..` that leaves that folder is refused. The caller owns the ID.
pub fn sessionIdFromFolder(alloc: Allocator, sessions_v2_root: []const u8, folder: []const u8) error{ NotSessionFolder, OutOfMemory }![]u8 {
    const root = io_mod.realpathAlloc(alloc, sessions_v2_root) catch |err| return mapRealpathError(err);
    defer alloc.free(root);
    const real = io_mod.realpathAlloc(alloc, folder) catch |err| return mapRealpathError(err);
    defer alloc.free(real);
    const parent = std.Io.Dir.path.dirname(real) orelse return error.NotSessionFolder;
    if (!std.mem.eql(u8, parent, root)) return error.NotSessionFolder;
    const id = std.Io.Dir.path.basename(real);
    validateSessionId(id) catch return error.NotSessionFolder;
    return alloc.dupe(u8, id);
}

fn mapRealpathError(err: anyerror) error{ NotSessionFolder, OutOfMemory } {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.NotSessionFolder;
}

/// A fresh id: 9 random bytes as base64url. It never starts with `-`, so no
/// command reads it as a flag, as `fx session` reads an id that starts with
/// `--`. The caller owns the id.
pub fn generateSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [session_id_random_bytes]u8 = undefined;
    const id = try alloc.alloc(u8, session_id_encoded_bytes);
    while (true) {
        io_mod.getIo().random(&random_bytes);
        _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(id, &random_bytes);
        if (id[0] != '-') return id;
    }
}

pub fn generateTerminalSessionId(alloc: Allocator) ![]u8 {
    var random_bytes: [terminal_session_id_random_bytes]u8 = undefined;
    io_mod.getIo().random(&random_bytes);
    const encoded_len = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).calcSize(random_bytes.len);
    const id = try alloc.alloc(u8, terminal_session_id_prefix.len + encoded_len);
    @memcpy(id[0..terminal_session_id_prefix.len], terminal_session_id_prefix);
    _ = std.base64.Base64Encoder.init(std.base64.url_safe_alphabet_chars, null).encode(
        id[terminal_session_id_prefix.len..],
        &random_bytes,
    );
    return id;
}
