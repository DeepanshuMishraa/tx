//! Every tmux command tx runs, such as the pane checks and the history clear
//! that reset a tmux pane in `shell_runtime.zig`. Outside tests, tmux finds the
//! server that tx runs in from `TMUX`. A test build reaches only a server of
//! the test's own, by a socket in the test's tmp folder (`-S`), and never the
//! default server or the one `TMUX` names, so a test never touches the
//! developer's tmux. `scripts/check-tmux-door-boundary.sh` keeps every other
//! tmux call out of `src/`.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../core/shared/io.zig");
const process_group = @import("../core/shared/process_group.zig");

const Allocator = std.mem.Allocator;

/// Test builds only: the socket of the test's own tmux server, a path right in
/// the test's `std.testing.tmpDir` folder. With none, `run` starts no process.
pub var test_socket: if (builtin.is_test) ?[]const u8 else void = if (builtin.is_test) null else {};

/// Test builds only: takes each call in place of tmux. It gets the tmux
/// arguments, as `run` got them, and a call it accepts returns an empty
/// success.
pub const TestRunner = *const fn (Allocator, []const []const u8) anyerror!void;
pub var test_runner: if (builtin.is_test) ?TestRunner else void = if (builtin.is_test) null else {};

const max_argv = 16;

/// Runs `tmux` with `args` through the process door, which holds it once a
/// close saved. The caller owns the result's stdout and stderr.
pub fn run(alloc: Allocator, args: []const []const u8) !std.process.RunResult {
    if (comptime builtin.is_test) {
        if (test_runner) |runner| {
            try runner(alloc, args);
            return .{ .term = .{ .exited = 0 }, .stdout = try alloc.alloc(u8, 0), .stderr = try alloc.alloc(u8, 0) };
        }
    }
    const socket = try socketFor(builtin.is_test, if (comptime builtin.is_test) test_socket else null);
    var argv_buf: [max_argv][]const u8 = undefined;
    const argv = try argvFor(&argv_buf, socket, args);
    return process_group.runChild(alloc, io_mod.getIo(), .{ .argv = argv });
}

/// The socket a call names: none outside tests, and in a test only a socket
/// right in the test's own tmp folder.
fn socketFor(comptime is_test: bool, socket: ?[]const u8) error{TmuxServerNotPrivate}!?[]const u8 {
    if (!is_test) return null;
    const path = socket orelse return error.TmuxServerNotPrivate;
    if (!inTestTmpFolder(path)) return error.TmuxServerNotPrivate;
    return path;
}

/// Whether `path` is `.../.zig-cache/tmp/<folder>/<name>`, where
/// std.testing.tmpDir makes each test's folder, with no empty, `.`, or `..`
/// part that could lead out of it to another server's socket.
fn inTestTmpFolder(path: []const u8) bool {
    const body = if (std.mem.startsWith(u8, path, "/")) path[1..] else path;
    var parts = std.mem.splitScalar(u8, body, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var last = std.mem.splitBackwardsScalar(u8, body, '/');
    _ = last.next() orelse return false; // the socket's name
    _ = last.next() orelse return false; // the test's folder
    const tmp = last.next() orelse return false;
    const cache = last.next() orelse return false;
    return std.mem.eql(u8, tmp, "tmp") and std.mem.eql(u8, cache, ".zig-cache");
}

/// `tmux`, then `-S socket` when there is a socket, then `args`, in `buf`.
/// With a socket, `args` may not name a server of its own, which tmux would
/// reach in place of the socket's.
fn argvFor(buf: *[max_argv][]const u8, socket: ?[]const u8, args: []const []const u8) error{ TooManyTmuxArgs, TmuxServerNotPrivate }![]const []const u8 {
    if (socket != null and namesServer(args)) return error.TmuxServerNotPrivate;
    var len: usize = 0;
    buf[len] = "tmux";
    len += 1;
    if (socket) |path| {
        buf[len] = "-S";
        buf[len + 1] = path;
        len += 2;
    }
    if (args.len > buf.len - len) return error.TooManyTmuxArgs;
    @memcpy(buf[len..][0..args.len], args);
    return buf[0 .. len + args.len];
}

/// tmux's options before a command that take a value.
const options_with_value = "cfLST";

/// Whether `args` names a server, with `-L` or `-S`, in tmux's options
/// before its command, also as `-S<path>` or bundled, as in `-uS`. An option
/// after the command is the command's own, such as capture-pane's `-S -`.
fn namesServer(args: []const []const u8) bool {
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (arg.len < 2 or arg[0] != '-' or std.mem.eql(u8, arg, "--")) return false;
        for (arg[1..], 1..) |flag, at| {
            if (flag == 'L' or flag == 'S') return true;
            if (std.mem.findScalar(u8, options_with_value, flag) == null) continue;
            // The rest of the word is the option's value, or the next word is.
            if (at == arg.len - 1) index += 1;
            break;
        }
    }
    return false;
}
