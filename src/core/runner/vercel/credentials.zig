//! The Vercel login the built-in remote runner reads (R2) and its expiry
//! check (R3). Parsing and the choice of source are pure: the environment,
//! the files and the trace sink come in as values (module rule 6), so tests
//! pass fakes. Only `disk` touches the disk.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const io_mod = @import("../../shared/io.zig");

/// The largest auth.json read (R3.7). The Vercel CLI writes a few hundred bytes.
pub const max_auth_file_bytes: usize = 64 * 1024;
/// The largest token accepted from any source (R3.7).
pub const max_token_bytes: usize = 4 * 1024;
/// A token that expires within this many seconds counts as expired (R3).
pub const expiry_margin_s: i64 = 60;

/// The largest config.json read (R3.7). The disk reader applies one byte limit to every login file, so this matches `max_auth_file_bytes`.
const max_cli_config_bytes: usize = max_auth_file_bytes;
/// The longest team id accepted from config.json (R3.7).
const max_team_id_bytes: usize = 256;

const vercel_dir = "com.vercel.cli";
const auth_file = "auth.json";
const config_file = "config.json";

/// The Vercel token. Its text is reached only through `bytes`. Formatting it
/// prints a fixed label, so a stray print cannot show the value (R4.8).
pub const Token = struct {
    value: []const u8,

    pub fn bytes(self: Token) []const u8 {
        return self.value;
    }

    pub fn format(self: Token, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        _ = self;
        try writer.writeAll("Token(redacted)");
    }
};

/// `token` is usable. `missing` is E5 (no login). `expired` is E6 (the saved
/// login is too close to its end to use).
pub const AuthResult = union(enum) {
    token: Token,
    missing,
    expired,
};

/// The environment values the login reads. Null means not set.
pub const Env = struct {
    vercel_token: ?[]const u8 = null,
    home: ?[]const u8 = null,
    xdg_data_home: ?[]const u8 = null,
};

pub const FileRead = union(enum) {
    absent,
    /// The file exists but cannot be read, or is larger than `max_auth_file_bytes`.
    unreadable,
    bytes: []const u8,
};

/// Reads one file for the login. The caller owns the returned bytes through `arena`.
pub const Files = struct {
    context: ?*anyopaque,
    read: *const fn (context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead,
};

/// Where one trace line goes. A line names the step and the outcome only (U12).
pub const Trace = struct {
    context: ?*anyopaque,
    line: *const fn (context: ?*anyopaque, text: []const u8) void,

    pub fn write(self: Trace, text: []const u8) void {
        self.line(self.context, text);
    }
};

/// The reader of the real disk, the only I/O in this file. A path that is not
/// absolute is unreadable, so a relative HOME cannot reach the filesystem.
pub const disk: Files = .{ .context = null, .read = readDisk };

fn readDisk(context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead {
    _ = context;
    if (!std.Io.Dir.path.isAbsolute(path)) return .unreadable;
    const io = io_mod.getIo();
    // A FIFO or other non-regular file is refused without a wait, and reads as unreadable (R3.1).
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| switch (err) {
        error.FileNotFound => return .absent,
        else => return .unreadable,
    };
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(arena, &file, max_auth_file_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    return .{ .bytes = bytes };
}

/// Reads one auth.json. Bytes over `max_auth_file_bytes`, broken JSON, a root
/// that is not an object, a token that is not a JSON string, a token that is
/// empty or not visible ASCII, and an `expiresAt` that is neither absent,
/// null, nor a JSON integer all give `missing`. An absent or null `expiresAt`
/// skips the expiry check. A token expires when `expiresAt` is not later than
/// `now_unix_s + expiry_margin_s`. The token's bytes are owned by `arena`.
pub fn parseAuthJson(arena: std.mem.Allocator, bytes: []const u8, now_unix_s: i64) std.mem.Allocator.Error!AuthResult {
    if (bytes.len > max_auth_file_bytes) return .missing;
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .missing,
    };
    const object = switch (root) {
        .object => |map| map,
        else => return .missing,
    };
    const token = switch (object.get("token") orelse return .missing) {
        .string => |text| text,
        else => return .missing,
    };
    if (!usableToken(token)) return .missing;
    const expires_at: ?i64 = switch (object.get("expiresAt") orelse .null) {
        .null => null,
        .integer => |value| value,
        else => return .missing,
    };
    if (expires_at) |value| {
        if (value <= now_unix_s +| expiry_margin_s) return .expired;
    }
    return .{ .token = .{ .value = token } };
}

/// A token that can go into an HTTP header: non-empty, short, and visible
/// ASCII with no spaces, so no header can be split by a stray byte.
fn usableToken(token: []const u8) bool {
    if (token.len == 0 or token.len > max_token_bytes) return false;
    for (token) |byte| {
        if (byte < 0x21 or byte > 0x7e) return false;
    }
    return true;
}

/// The login order of R2. A set, non-empty `VERCEL_TOKEN` wins with no expiry
/// check. Otherwise the first auth.json that exists decides, and a file that
/// exists but is broken does not fall through to the next path. The macOS path
/// is tried only on macOS.
pub fn load(
    arena: std.mem.Allocator,
    env: Env,
    os: std.Target.Os.Tag,
    files: Files,
    trace: Trace,
    now_unix_s: i64,
) std.mem.Allocator.Error!AuthResult {
    if (env.vercel_token) |value| {
        if (value.len != 0) {
            const result: AuthResult = if (usableToken(value)) .{ .token = .{ .value = value } } else .missing;
            traceOutcome(trace, "env", result);
            return result;
        }
    }

    const chosen = try chooseAuthFile(arena, env, os, files);
    switch (chosen.read) {
        .absent => {
            traceOutcome(trace, "none", .missing);
            return .missing;
        },
        .unreadable => {
            traceOutcome(trace, "auth file", .missing);
            return .missing;
        },
        .bytes => |bytes| {
            const result = try parseAuthJson(arena, bytes, now_unix_s);
            traceOutcome(trace, "auth file", result);
            return result;
        },
    }
}

/// The auth.json fx uses: the first one in login order that exists. `folder`
/// is its folder, and `read` is `absent` when no auth.json exists. `load` and
/// `loadCliTeamId` both call this, so a login and its team come from one profile.
const ChosenAuth = struct {
    folder: []const u8,
    read: FileRead,
};

fn chooseAuthFile(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag, files: Files) std.mem.Allocator.Error!ChosenAuth {
    for (try authFolders(arena, env, os)) |folder| {
        const path = try std.Io.Dir.path.join(arena, &.{ folder, auth_file });
        switch (try files.read(files.context, arena, path)) {
            .absent => continue,
            .unreadable => return .{ .folder = folder, .read = .unreadable },
            .bytes => |bytes| return .{ .folder = folder, .read = .{ .bytes = bytes } },
        }
    }
    return .{ .folder = "", .read = .absent };
}

/// The folders that may hold auth.json, in login order. The macOS folder comes
/// first on macOS only. The arena owns the returned slice.
fn authFolders(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag) std.mem.Allocator.Error![]const []const u8 {
    var folders: std.ArrayList([]const u8) = .empty;
    if (os == .macos) {
        if (env.home) |home| {
            try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ home, "Library", "Application Support", vercel_dir }));
        }
    }
    if (env.xdg_data_home) |xdg| {
        if (xdg.len != 0) {
            try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ xdg, vercel_dir }));
        }
    }
    if (env.home) |home| {
        try folders.append(arena, try std.Io.Dir.path.join(arena, &.{ home, ".local", "share", vercel_dir }));
    }
    return folders.items;
}

/// The Vercel CLI's active team id: the `currentTeam` of config.json in the
/// folder of the auth.json that `load` uses. It is `null` when fx used
/// VERCEL_TOKEN, when no auth.json exists, or when config.json is missing or
/// unusable. The id is owned by `arena`, so it lives until the arena is freed.
pub fn loadCliTeamId(arena: std.mem.Allocator, env: Env, os: std.Target.Os.Tag, files: Files, trace: Trace) std.mem.Allocator.Error!?[]const u8 {
    if (env.vercel_token) |value| {
        if (value.len != 0) return null;
    }
    const chosen = try chooseAuthFile(arena, env, os, files);
    if (chosen.read == .absent) return null;

    const path = try std.Io.Dir.path.join(arena, &.{ chosen.folder, config_file });
    const bytes = switch (try files.read(files.context, arena, path)) {
        .absent => return null,
        .unreadable => {
            traceTeamRejection(trace, .unreadable);
            return null;
        },
        .bytes => |content| content,
    };
    switch (try parseCliConfig(arena, bytes)) {
        .team => |team| return team,
        .rejected => |reason| {
            traceTeamRejection(trace, reason);
            return null;
        },
    }
}

const TeamRejection = enum {
    unreadable,
    not_json,
    no_current_team,
    not_string,
    empty,
    too_long,
    control_character,
};

const TeamParse = union(enum) {
    team: []const u8,
    rejected: TeamRejection,
};

/// Reads the `currentTeam` string from config.json bytes. The team's bytes
/// are owned by `arena`. Control bytes are refused, so the id stays one clean line.
fn parseCliConfig(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!TeamParse {
    if (bytes.len > max_cli_config_bytes) return .{ .rejected = .too_long };
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .rejected = .not_json },
    };
    const object = switch (root) {
        .object => |map| map,
        else => return .{ .rejected = .no_current_team },
    };
    const value = object.get("currentTeam") orelse return .{ .rejected = .no_current_team };
    const team = switch (value) {
        .string => |text| text,
        else => return .{ .rejected = .not_string },
    };
    if (team.len == 0) return .{ .rejected = .empty };
    if (team.len > max_team_id_bytes) return .{ .rejected = .too_long };
    for (team) |byte| {
        if (byte < 0x20 or byte == 0x7f) return .{ .rejected = .control_character };
    }
    return .{ .team = team };
}

/// One trace line for a config.json that exists but is not used. It names the
/// reason, never the file's value or path (R4.8).
fn traceTeamRejection(trace: Trace, reason: TeamRejection) void {
    var buffer: [128]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel cli team: config.json rejected, reason {s}", .{@tagName(reason)}) catch return;
    trace.write(text);
}

/// One trace line: the source and the outcome. Never the token or a path.
fn traceOutcome(trace: Trace, source: []const u8, result: AuthResult) void {
    var buffer: [128]u8 = undefined;
    const text = fmt_rt.bufPrint(&buffer, "vercel login: source {s}, result {s}", .{ source, @tagName(result) }) catch return;
    trace.write(text);
}

const FakeFiles = struct {
    entries: []const Entry,
    requested: [4][]const u8 = undefined,
    requested_count: usize = 0,

    const Entry = struct { path: []const u8, read: FileRead };

    fn read(context: ?*anyopaque, arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error!FileRead {
        _ = arena;
        const self: *FakeFiles = @ptrCast(@alignCast(context.?));
        self.requested[self.requested_count] = path;
        self.requested_count += 1;
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.path, path)) return entry.read;
        }
        return .absent;
    }

    fn files(self: *FakeFiles) Files {
        return .{ .context = self, .read = read };
    }
};

/// A trace sink that keeps every line, for tests that check what was written.
pub const CaptureTrace = struct {
    buffer: [2048]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn record(context: ?*anyopaque, text: []const u8) void {
        const self: *CaptureTrace = @ptrCast(@alignCast(context.?));
        if (self.len + text.len + 1 > self.buffer.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
        self.buffer[self.len] = '\n';
        self.len += 1;
    }

    pub fn trace(self: *CaptureTrace) Trace {
        return .{ .context = self, .line = record };
    }

    pub fn captured(self: *const CaptureTrace) []const u8 {
        return self.buffer[0..self.len];
    }
};
