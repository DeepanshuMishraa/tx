const std = @import("std");
const builtin = @import("builtin");
const darwin_process_spawn = @import("darwin_process_spawn.zig");
const net_connect = @import("net_connect.zig");
const os_errors = @import("os_errors.zig");
const profile_paths = @import("profile_paths.zig");

pub const RawEnviron = [*:null]const ?[*:0]const u8;

// Process globals are installed before threads start and remain read-only.
var real_io: ?std.Io = null;

// The fallback is built once, by the first thread that needs it, because
// building it installs process storage: the Darwin process adapter,
// `net_connect.wrap`, and `os_errors.wrap` each write one vtable there before
// returning it, so a second builder would race with the first. The other
// threads read the finished value after `fallback_phase` turns `ready`.
var fallback_io: std.Io = undefined;

const FallbackPhase = enum(u8) { empty, building, ready };
var fallback_phase: std.atomic.Value(FallbackPhase) = .init(.empty);

var global_environ: ?*const std.process.Environ.Map = null;
var global_environ_block: ?std.process.Environ.Block = null;
var global_raw_environ: ?RawEnviron = null;
// Set when another program owns the process environment and may change it,
// as Node.js does for the N-API addon: the environment is read from libc at
// each use and no pointer to it is kept.
var global_libc_environ: bool = false;

pub fn setIo(zio: std.Io) void {
    real_io = processIo(zio);
}

/// `zio` with fx's process spawn on Darwin and fx's TCP connect, and with the
/// errno kept for `/trace` when a network read, write, receive, send, or DNS
/// lookup returns `error.Unexpected`.
fn processIo(zio: std.Io) std.Io {
    return os_errors.wrap(net_connect.wrap(process_io_for(builtin.target.os.tag, zio)));
}

/// Tests only: `getIo` returns `zio`, as given, until `restoreIoForTest`
/// puts the returned value back. Unlike `setIo`, it skips the Darwin
/// process selection, so `zio` must come from `getIo` to keep it.
pub fn replaceIoForTest(zio: std.Io) ?std.Io {
    comptime std.debug.assert(builtin.is_test);
    const previous = real_io;
    real_io = zio;
    return previous;
}

pub fn restoreIoForTest(previous: ?std.Io) void {
    comptime std.debug.assert(builtin.is_test);
    real_io = previous;
}

fn process_io_for(comptime os_tag: std.Target.Os.Tag, zio: std.Io) std.Io {
    return if (os_tag == .macos) darwin_process_spawn.wrap(zio) else zio;
}

// Thousands of call sites reach `getIo`, so it stays out of line: an inlined
// copy at each one costs more code than the call. The fallback is reached only
// before main installs the process Io and in tests.
pub noinline fn getIo() std.Io {
    if (real_io) |zio| return zio;
    return fallbackIo();
}

noinline fn fallbackIo() std.Io {
    while (true) {
        switch (fallback_phase.load(.acquire)) {
            .ready => return fallback_io,
            // Building installs one vtable and keeps no lock, so a waiter spins
            // for a few stores. It cannot wait on `std.Io.Mutex` here: the
            // fallback Io is that mutex's own `Io` parameter.
            .building => std.atomic.spinLoopHint(),
            .empty => {
                if (fallback_phase.cmpxchgStrong(.empty, .building, .acquire, .acquire) != null) continue;
                const io = buildFallbackIo();
                fallback_io = io;
                fallback_phase.store(.ready, .release);
                return io;
            },
        }
    }
}

fn buildFallbackIo() std.Io {
    if (comptime builtin.is_test) return processIo(std.testing.io);
    return processIo(std.Io.Threaded.global_single_threaded.io());
}

/// Opens an absolute directory path without following any path component.
/// The caller owns the returned directory handle.
pub fn openDirAbsoluteNoFollow(path: []const u8, options: std.Io.Dir.OpenOptions) !std.Io.Dir {
    if (!std.Io.Dir.path.isAbsolute(path)) return error.InvalidPath;
    var components = std.Io.Dir.path.componentIterator(path);
    const root = components.root() orelse return error.InvalidPath;
    var component = components.next() orelse {
        var root_options = options;
        root_options.follow_symlinks = false;
        return std.Io.Dir.openDirAbsolute(getIo(), root, root_options);
    };

    var dir = try std.Io.Dir.openDirAbsolute(getIo(), root, .{ .follow_symlinks = false });
    errdefer dir.close(getIo());
    while (components.next()) |next_component| {
        if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
            return error.InvalidPath;
        }
        const next_dir = try dir.openDir(getIo(), component.name, .{ .follow_symlinks = false });
        dir.close(getIo());
        dir = next_dir;
        component = next_component;
    }
    if (std.mem.eql(u8, component.name, ".") or std.mem.eql(u8, component.name, "..")) {
        return error.InvalidPath;
    }
    var final_options = options;
    final_options.follow_symlinks = false;
    const result = try dir.openDir(getIo(), component.name, final_options);
    dir.close(getIo());
    return result;
}

/// Stats `path` relative to `base`, returning `error.NotDir` on macOS and
/// other POSIX targets when a parent or ancestor is not a directory. Zig
/// 0.17's Linux `statFile` (`statx`) already returns `error.NotDir`, whereas
/// its POSIX `fstatat` path maps `ENOTDIR` to `error.FileNotFound`. Calling
/// `fstatat` directly on those targets avoids a second syscall on misses.
pub fn statFile(
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    return statFileWithIo(getIo(), base, path, options);
}

/// Same as `statFile`, honoring cancellation on `io`.
pub fn statFileWithIo(
    io: std.Io,
    base: std.Io.Dir,
    path: []const u8,
    options: std.Io.Dir.StatFileOptions,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    if (comptime builtin.target.os.tag != .linux and
        builtin.target.os.tag != .windows and
        builtin.target.os.tag != .wasi and
        builtin.target.os.tag != .freestanding and
        builtin.link_libc)
    {
        return posixStatFile(io, base.handle, path, options.follow_symlinks);
    }
    return base.statFile(io, path, options);
}

fn posixStatFile(
    io: std.Io,
    dir_fd: std.posix.fd_t,
    path: []const u8,
    follow_symlinks: bool,
) std.Io.Dir.StatFileError!std.Io.File.Stat {
    try io.checkCancel();
    var buf: [std.posix.PATH_MAX]u8 = undefined;
    const path_z = try std.Io.Threaded.pathToPosix(path, &buf);
    const flags: u32 = if (!follow_symlinks) std.posix.AT.SYMLINK_NOFOLLOW else 0;
    const fstatat_sym = if (std.posix.lfs64_abi) std.posix.system.fstatat64 else std.posix.system.fstatat;
    while (true) {
        var st: std.posix.Stat = std.mem.zeroes(std.posix.Stat);
        switch (std.posix.errno(fstatat_sym(dir_fd, path_z, &st, flags))) {
            .SUCCESS => return std.Io.Threaded.statFromPosix(&st),
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .NOMEM => return error.SystemResources,
            .ACCES => return error.AccessDenied,
            .PERM => return error.PermissionDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .LOOP => return error.SymLinkLoop,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .ILSEQ => return error.BadPathName,
            .INVAL, .BADF, .FAULT => return error.Unexpected,
            else => |e| return std.posix.unexpectedErrno(e),
        }
    }
}

/// Opens an existing regular file without following the final symlink and
/// without waiting on a special file that races the initial metadata check.
/// The caller owns the returned file.
pub fn openExistingRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

/// Opens a regular file for appending, creating it with owner-only mode when it is missing. A symbolic
/// link at that name is refused, never followed, and every write goes to the end of the file. A FIFO or
/// other non-regular file fails with `error.DurablePathUnsafe` at once, without waiting for a reader.
pub fn openAppendNoFollow(dir: std.Io.Dir, sub_path: []const u8) !std.Io.File {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) return error.Unsupported;
    return openRegularFileForAppend(dir, sub_path, .no_follow);
}

/// Opens an existing read-only regular file according to `final_symlink`.
/// Hardlinks are accepted. Following a link does not authorize its target;
/// the caller owns that policy and the returned file.
pub fn openExistingReadOnlyRegularFile(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    return openExistingRegularFileWithPolicy(dir, sub_path, .{
        .mode = .read_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    });
}

pub const FinalSymlinkPolicy = enum {
    no_follow,
    follow,
};

const HardlinkPolicy = enum {
    reject,
    allow,
};

const RegularFileOpenPolicy = struct {
    mode: std.Io.Dir.OpenFileOptions.Mode,
    final_symlink: FinalSymlinkPolicy,
    hardlinks: HardlinkPolicy,
};

fn openExistingRegularFileWithPolicy(
    dir: std.Io.Dir,
    sub_path: []const u8,
    policy: RegularFileOpenPolicy,
) !std.Io.File {
    const initial = try statFile(dir, sub_path, .{
        .follow_symlinks = policy.final_symlink == .follow,
    });
    // A lookup that races an atomic replacement can return the replaced file
    // after its last link is gone. Apply the opened-file policy, so a
    // read-only open accepts that snapshot as the check after the open does.
    try verifyOpenedRegularFileWithPolicy(initial, policy);

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        var file = try dir.openFile(getIo(), sub_path, .{
            .mode = policy.mode,
            .allow_directory = false,
            .follow_symlinks = policy.final_symlink == .follow,
        });
        errdefer file.close(getIo());
        const stat = try file.stat(getIo());
        try verifyOpenedRegularFileWithPolicy(stat, policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = switch (policy.mode) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .NOFOLLOW = policy.final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, 0) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(getIo());
    const stat = try file.stat(getIo());
    try verifyOpenedRegularFileWithPolicy(stat, policy);
    try makeFileBlocking(&file);
    return file;
}

pub fn verifyOpenedRegularFile(
    stat: std.Io.File.Stat,
    mode: std.Io.Dir.OpenFileOptions.Mode,
) !void {
    return verifyOpenedRegularFileWithPolicy(stat, .{
        .mode = mode,
        .final_symlink = .no_follow,
        .hardlinks = .reject,
    });
}

fn verifyOpenedRegularFileWithPolicy(stat: std.Io.File.Stat, policy: RegularFileOpenPolicy) !void {
    if (stat.kind != .file) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and stat.nlink > 1) {
        return error.DurablePathUnsafe;
    }
    if (policy.hardlinks == .reject and policy.mode != .read_only and stat.nlink != 1) {
        return error.DurablePathUnsafe;
    }
}

fn makeFileBlocking(file: *std.Io.File) !void {
    const current = while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.GETFL,
            @as(usize, 0),
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    while (true) {
        const rc = std.posix.system.fcntl(
            file.handle,
            std.posix.F.SETFL,
            current & ~nonblock,
        );
        switch (std.posix.errno(rc)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    }
    file.flags.nonblocking = false;
}

/// The open system call on `path`, with EINTR retried. `std.posix.openat` has
/// no case for EROFS, and macOS reports a Unix socket as errno 102, which
/// `std.c.E` does not name: both reached `unexpectedErrno` and came back as
/// `error.Unexpected`, so this maps the errno itself (see `openErrno`). A path
/// with a NUL byte is `error.BadPathName`, where `toPosixPath` would trap.
/// Errno 102 is EOPNOTSUPP on macOS, which `open` also returns for `O_SHLOCK`
/// or `O_EXLOCK` on a file system without locks; no caller passes those flags,
/// and one that does must read `NoDevice` as that too.
pub fn openat(dir_fd: std.posix.fd_t, path: []const u8, flags: std.posix.O, mode: std.posix.mode_t) std.posix.OpenError!std.posix.fd_t {
    if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
    const path_z = try std.posix.toPosixPath(path);
    while (true) {
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.openat(dir_fd, &path_z, flags, mode);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return openErrno(err),
            }
        } else if (comptime builtin.target.os.tag == .macos) {
            const rc = std.c.openat(dir_fd, &path_z, flags, @as(c_uint, mode));
            if (rc != -1) return rc;
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return openErrno(err);
        } else {
            return std.posix.openatZ(dir_fd, &path_z, flags, mode);
        }
    }
}

/// The error for a failed open, named as `std.posix.openatZ` names it, with
/// two additions. A macOS socket (errno 102) is `NoDevice`, as Linux reports a
/// socket (ENXIO), because a socket is not a regular file. EROFS keeps its
/// cause, and EFAULT is a typed error, not `unreachable`.
fn openErrno(err: anytype) std.posix.OpenError {
    if (comptime builtin.target.os.tag == .macos) {
        if (@backingInt(err) == 102) return error.NoDevice;
    }
    return switch (err) {
        .ROFS => error.ReadOnlyFileSystem,
        .FAULT, .INVAL, .ILSEQ => error.BadPathName,
        .ACCES => error.AccessDenied,
        .FBIG, .OVERFLOW => error.FileTooBig,
        .ISDIR => error.IsDir,
        .LOOP => error.SymLinkLoop,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .NODEV, .NXIO => error.NoDevice,
        .NOENT, .SRCH => error.FileNotFound,
        .NOMEM => error.SystemResources,
        .NOSPC => error.NoSpaceLeft,
        .NOTDIR => error.NotDir,
        .PERM => error.PermissionDenied,
        .EXIST => error.PathAlreadyExists,
        .BUSY => error.DeviceBusy,
        .OPNOTSUPP => error.FileLocksUnsupported,
        .AGAIN => error.WouldBlock,
        .TXTBSY => error.FileBusy,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

/// Owner-only: a trace log can carry request details.
const append_file_mode = 0o600;

/// Opens `sub_path` for appending, creating it when missing, and returns it only
/// when it is a regular file. A relative path is taken from `dir`. The open never
/// waits: `O_NONBLOCK` makes a FIFO with no reader fail with `ENXIO`, and a FIFO
/// with a reader opens and is then refused by the descriptor check. Every other
/// non-regular file is refused by that check too.
fn openRegularFileForAppend(
    dir: std.Io.Dir,
    sub_path: []const u8,
    final_symlink: FinalSymlinkPolicy,
) !std.Io.File {
    const zio = getIo();
    const policy: RegularFileOpenPolicy = .{
        .mode = .write_only,
        .final_symlink = final_symlink,
        .hardlinks = .allow,
    };

    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
        if (final_symlink == .no_follow) {
            const link = dir.statFile(zio, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (link) |stat| {
                if (stat.kind == .sym_link) return error.DurablePathUnsafe;
            }
        }
        // Windows and WASI have no POSIX mode bits, so the default permissions apply.
        var file = try dir.createFile(zio, sub_path, .{ .truncate = false });
        errdefer file.close(zio);
        try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
        return file;
    }

    var flags: std.posix.O = .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .APPEND = true,
        .NOFOLLOW = final_symlink == .no_follow,
        .NONBLOCK = true,
    };
    if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
    if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
    if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;

    const fd = openat(dir.handle, sub_path, flags, append_file_mode) catch |err| switch (err) {
        error.NoDevice, error.SymLinkLoop, error.NotDir, error.IsDir => return error.DurablePathUnsafe,
        else => return err,
    };
    var file = std.Io.File{
        .handle = fd,
        .flags = .{ .nonblocking = true },
    };
    errdefer file.close(zio);
    try verifyOpenedRegularFileWithPolicy(try file.stat(zio), policy);
    try makeFileBlocking(&file);
    return file;
}

/// `openRegularFileForAppend` for a path taken from the current directory. The
/// path may be absolute or relative to it.
pub fn openRegularFileForAppendAbsolute(path: []const u8, final_symlink: FinalSymlinkPolicy) !std.Io.File {
    return openRegularFileForAppend(std.Io.Dir.cwd(), path, final_symlink);
}

pub fn setEnvironMap(m: *const std.process.Environ.Map) void {
    global_environ = m;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

/// Installs the environment `main` received. libc never frees that array,
/// so it stays readable even after the process changes its environment.
pub fn setRawEnviron(raw: RawEnviron) void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = raw;
    global_libc_environ = false;
}

/// Reads the environment from libc at each use, for a library loaded into a
/// process whose host can change the environment at any time. Growing the
/// environment lets libc move its array and free the old one, so no pointer
/// to it is kept between uses.
pub fn setLibcEnviron() void {
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = true;
}

/// Test-only: removes the installed environment, returning to the state a
/// test binary starts in. `getenv` then finds nothing, as with an empty map,
/// but child processes inherit the test runner's environment instead of none.
/// A fixture that installs its own environment calls this on teardown, so a
/// later test sees the same environment whichever tests ran before it.
pub fn resetEnvironForTest() void {
    if (comptime !builtin.is_test) @compileError("resetEnvironForTest is test-only");
    global_environ = null;
    global_environ_block = null;
    global_raw_environ = null;
    global_libc_environ = false;
}

pub fn getenv(key: []const u8) ?[]const u8 {
    if (global_environ) |m| return m.get(key);
    if (global_environ_block) |block| return getenvFromBlock(block, key);
    if (global_raw_environ) |raw| return getenvFromLibc(key) orelse getenvFromRaw(raw, key);
    if (global_libc_environ) {
        if (getenvFromLibc(key)) |value| return value;
        // getenvFromLibc copies the key into a 128-byte buffer.
        if (key.len < 128) return null;
        return getenvFromRaw(liveLibcEnviron() orelse return null, key);
    }
    return null;
}

/// The value of `key` when it is an absolute path, else null. A test control
/// reads its file path with this: the absolute file calls take no other kind,
/// and a relative path would crash fx or put a file in the workspace.
pub fn getenvAbsolutePath(key: []const u8) ?[]const u8 {
    return absolutePath(getenv(key));
}

/// `value` when it is an absolute path, else null.
pub fn absolutePath(value: ?[]const u8) ?[]const u8 {
    const path = value orelse return null;
    return if (std.Io.Dir.path.isAbsolute(path)) path else null;
}

/// The environment array libc holds now, valid only until the process next
/// changes its environment.
fn liveLibcEnviron() ?RawEnviron {
    if (comptime !builtin.link_libc) return null;
    return @ptrCast(std.c.environ);
}

/// What fx tells the user when `homeDir` returns null, after a prefix such as
/// `fx mcp: `.
pub const no_home_dir_reason = "HOME is not set to an absolute path";

/// The home directory fx keeps its own files under: `HOME` when it is an
/// absolute path, otherwise `FX_HOME`'s parent, or null when `FX_HOME` is
/// unset too. An empty or relative `HOME` counts as unset, so fx never builds
/// profile paths relative to the current folder. Child processes still
/// inherit `HOME` unchanged.
pub fn homeDir() ?[]const u8 {
    // With HOME unset, FX_HOME alone names fx's files, so its parent serves.
    const home = getenv("HOME") orelse return profile_paths.fxHomeParent();
    if (!std.Io.Dir.path.isAbsolute(home)) return profile_paths.fxHomeParent();
    return home;
}

pub fn e2eFailIfDurableMutationAttempted() void {
    const enabled = getenv("FX_TEST_FAIL_ON_DURABLE_MUTATION") orelse return;
    if (!std.mem.eql(u8, enabled, "1")) return;
    std.process.exit(86);
}

pub fn environMap() ?*const std.process.Environ.Map {
    return global_environ;
}

pub const CloneEnvironMapError = std.mem.Allocator.Error ||
    std.process.Environ.CreateMapError ||
    error{EnvironmentUnavailable};

pub fn cloneEnvironMap(
    alloc: std.mem.Allocator,
) CloneEnvironMapError!std.process.Environ.Map {
    if (global_environ) |map| return map.clone(alloc);
    if (global_environ_block) |block| {
        return std.process.Environ.createMap(.{ .block = block }, alloc);
    }
    if (global_raw_environ) |raw| return mapFromRaw(alloc, raw);
    if (global_libc_environ) return mapFromRaw(alloc, liveLibcEnviron() orelse return error.EnvironmentUnavailable);
    if (comptime builtin.is_test) return std.process.Environ.createMap(std.testing.environ, alloc);
    return error.EnvironmentUnavailable;
}

/// A copy of `raw`, owned by the caller.
fn mapFromRaw(alloc: std.mem.Allocator, raw: RawEnviron) CloneEnvironMapError!std.process.Environ.Map {
    var len: usize = 0;
    while (raw[len] != null) : (len += 1) {}
    const entries: []const [*:0]const u8 = @ptrCast(raw[0..len]);
    var map = std.process.Environ.Map.init(alloc);
    errdefer map.deinit();
    try map.putPosixBlock(.{ .slice = entries });
    return map;
}

fn getenvFromBlock(block: std.process.Environ.Block, key: []const u8) ?[]const u8 {
    if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .freestanding or builtin.target.os.tag == .other) {
        return null;
    }
    if (comptime (builtin.target.os.tag == .wasi or builtin.target.os.tag == .emscripten) and !builtin.link_libc) {
        return null;
    }

    const view = block.view();
    for (view.slice) |entry_z| {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromRaw(raw: RawEnviron, key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn getenvFromLibc(key: []const u8) ?[]const u8 {
    if (comptime !builtin.link_libc) return null;
    if (key.len >= 128) return null;

    var key_buf: [128]u8 = undefined;
    @memcpy(key_buf[0..key.len], key);
    key_buf[key.len] = 0;
    const value_z = std.c.getenv(key_buf[0..key.len :0].ptr) orelse return null;
    return std.mem.sliceTo(value_z, 0);
}

pub var test_after_reader_init: if (builtin.is_test) ?*const fn (*std.Io.File.Reader) void else void =
    if (builtin.is_test) null else {};

/// Bytes that `readFileToEnd` asks for in one step, which is also the size of
/// its file reader's buffer.
const read_chunk_bytes: usize = 8192;

/// Reads all of `file` into memory, owned by `alloc`. A file of `max_bytes` or
/// more bytes is `error.StreamTooLong`.
pub fn readFileToEnd(alloc: std.mem.Allocator, file: *std.Io.File, max_bytes: usize) ![]u8 {
    var reader_err: ?anyerror = null;
    return readFileToEndWithReaderErr(alloc, file, max_bytes, &reader_err);
}

/// `readFileToEnd`, and on `error.ReadFailed` it stores the file reader's own
/// error in `reader_err`. A failed read reports only `ReadFailed`, so a caller
/// that tells a revoked terminal from a read error needs the stored one.
pub fn readFileToEndWithReaderErr(
    alloc: std.mem.Allocator,
    file: *std.Io.File,
    max_bytes: usize,
    reader_err: *?anyerror,
) ![]u8 {
    const zio = getIo();
    var read_buf: [read_chunk_bytes]u8 = undefined;
    var r = file.reader(zio, &read_buf);
    if (comptime builtin.is_test) {
        if (test_after_reader_init) |hook| hook(&r);
    }
    // A file of exactly `max_bytes` is too long. The loop reads with
    // `readSliceShort`, not `appendRemaining`: that one sends through
    // `Writer.Allocating.sendFile`, which keeps one `stat` size and overflows
    // `size - pos` when the file grows during the read. A short step means the
    // stream ended, so the loop stops there.
    var content: std.ArrayList(u8) = .empty;
    defer content.deinit(alloc);
    while (true) {
        const remaining = max_bytes - content.items.len;
        if (remaining == 0) return error.StreamTooLong;
        const grow_by = @min(remaining, read_chunk_bytes);
        try content.ensureUnusedCapacity(alloc, grow_by);
        const dest = content.unusedCapacitySlice()[0..grow_by];
        const n = r.interface.readSliceShort(dest) catch |err| {
            reader_err.* = r.err;
            return err;
        };
        content.items.len += n;
        if (n < grow_by) break;
    }
    return content.toOwnedSlice(alloc);
}

/// What reading a file at a path found. `unreadable` covers a failed open or
/// read, and any path that is not a regular file, such as a FIFO, a device, or
/// a directory.
pub const FileRead = union(enum) {
    missing,
    unreadable,
    too_large,
    bytes: []const u8,
};

/// Reads the regular file at the absolute `path`, up to `max_bytes`, and returns
/// its bytes in `alloc`. A file of exactly `max_bytes` is too large, as with
/// `readFileToEnd`. The open is `openExistingReadOnlyRegularFile`, which refuses
/// a FIFO or another special file before it opens the path, and checks the
/// opened file again. A symbolic link is followed, as the crash and shutdown
/// readers did before. An allocation failure reads as unreadable.
pub fn readRegularFile(alloc: std.mem.Allocator, path: []const u8, max_bytes: usize) FileRead {
    var file = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .follow) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        else => .unreadable,
    };
    defer file.close(getIo());
    const bytes = readFileToEnd(alloc, &file, max_bytes) catch |err| return switch (err) {
        error.StreamTooLong => .too_large,
        else => .unreadable,
    };
    return .{ .bytes = bytes };
}

// Called from hundreds of sites; one out-of-line copy keeps each call small.
pub noinline fn milliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub noinline fn nanoTimestamp() i128 {
    const ts = std.Io.Timestamp.now(getIo(), .real);
    return @intCast(ts.nanoseconds);
}

/// The deadline `duration_ms` after `now_ms`, held at the largest time
/// instead of overflowing.
pub fn addMillis(now_ms: i64, duration_ms: i64) i64 {
    return std.math.add(i64, now_ms, duration_ms) catch std.math.maxInt(i64);
}

/// Milliseconds on the awake clock, which every process on the machine shares
/// and which stops while the machine sleeps (mach uptime on macOS). For
/// timeouts one process sets and another reads.
pub fn awakeMilliTimestamp() i64 {
    const ts = std.Io.Timestamp.now(getIo(), .awake);
    return @intCast(@divFloor(ts.nanoseconds, 1_000_000));
}

pub fn writeFileAtomic(alloc: std.mem.Allocator, path: []const u8, text: []const u8) !void {
    e2eFailIfDurableMutationAttempted();
    const maybe_existing_permissions = existingFilePermissions(path);
    if (maybe_existing_permissions) |existing_permissions| {
        if (existing_permissions.toMode() & 0o222 == 0) return error.AccessDenied;
    }
    const permissions = maybe_existing_permissions orelse .default_file;
    const temp_path = try alloc.print("{s}.tmp.{d}", .{ path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(getIo(), temp_path) catch {};

    {
        var file = try std.Io.Dir.createFileAbsolute(getIo(), temp_path, .{ .truncate = true, .permissions = permissions });
        defer file.close(getIo());
        try file.writeStreamingAll(getIo(), text);
        try file.sync(getIo());
    }

    try std.Io.Dir.renameAbsolute(temp_path, path, getIo());
    cleanup_temp = false;
}

const private_dir_permissions = std.Io.File.Permissions.fromMode(0o700);
const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

pub const VerifiedDir = struct {
    dir: std.Io.Dir,

    pub fn close(self: *VerifiedDir) void {
        self.dir.close(getIo());
        self.* = undefined;
    }
};

fn defaultSyncFile(_: ?*anyopaque, file: std.Io.File) anyerror!void {
    try file.sync(getIo());
}

fn defaultSyncDir(_: ?*anyopaque, dir: std.Io.Dir) anyerror!void {
    try syncVerifiedDir(dir);
}

pub const DurableOps = struct {
    ctx: ?*anyopaque = null,
    sync_file: *const fn (?*anyopaque, std.Io.File) anyerror!void = defaultSyncFile,
    sync_dir: *const fn (?*anyopaque, std.Io.Dir) anyerror!void = defaultSyncDir,
    /// When set, a replace that fails before its rename also records the
    /// error that stopped it, which `DurableReplacePreRenameFailed` omits.
    pre_rename_cause: ?*?anyerror = null,
};

fn defaultTryLock(_: ?*anyopaque, file: std.Io.File) anyerror!bool {
    return file.tryLock(getIo(), .exclusive);
}

fn defaultLockNow(_: ?*anyopaque) i64 {
    return milliTimestamp();
}

fn defaultLockSleep(_: ?*anyopaque, millis: u64) void {
    sleep(lockSleepNanos(millis));
}

fn lockSleepNanos(millis: u64) u64 {
    return millis *| std.time.ns_per_ms;
}

pub const LockOps = struct {
    ctx: ?*anyopaque = null,
    try_lock: *const fn (?*anyopaque, std.Io.File) anyerror!bool = defaultTryLock,
    now_ms: *const fn (?*anyopaque) i64 = defaultLockNow,
    sleep_ms: *const fn (?*anyopaque, u64) void = defaultLockSleep,
};

pub const TimedAdvisoryLock = struct {
    file: std.Io.File,

    pub fn release(self: *TimedAdvisoryLock) void {
        self.file.unlock(getIo());
        self.file.close(getIo());
        self.* = undefined;
    }
};

fn validateRelativeLeaf(name: []const u8) !void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        return error.DurablePathUnsafe;
    }
    if (std.mem.findAny(u8, name, "/\\") != null) return error.DurablePathUnsafe;
}

fn verifyPrivateRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o600) return error.PrivateStatePermissionsUnsupported;
}

fn verifyPrivateDirectory(dir: std.Io.Dir) !void {
    const stat = try dir.stat(getIo());
    if (stat.kind != .directory) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o777 != 0o700) return error.PrivateStatePermissionsUnsupported;
}

/// The handle must come from an `openDir` that requested iteration. Linux returns an
/// `O_PATH` descriptor otherwise, and `fsync` rejects those with `EBADF`.
pub fn syncVerifiedDir(dir: std.Io.Dir) !void {
    if (comptime builtin.target.os.tag == .windows) return error.OperationUnsupported;
    while (true) {
        const rc = std.c.fsync(dir.handle);
        if (rc == 0) return;
        switch (std.c.errno(rc)) {
            .INTR => continue,
            .INVAL, .OPNOTSUPP => return error.OperationUnsupported,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ROFS => return error.ReadOnlyFileSystem,
            else => return error.DirectorySyncFailed,
        }
    }
}

fn openOrCreateVerifiedPrivateChild(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    const zio = getIo();

    var created = false;
    var dir = parent.openDir(zio, name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            parent.createDir(zio, name, private_dir_permissions) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => {},
                else => return create_err,
            };
            created = true;
            break :blk try parent.openDir(zio, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
        },
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(zio);

    dir.setPermissions(zio, private_dir_permissions) catch return error.PrivateStatePermissionsUnsupported;
    try verifyPrivateDirectory(dir);
    if (created) try syncVerifiedDir(parent);
    return .{ .dir = dir };
}

/// Opens an existing private folder, checked as
/// `openOrCreateVerifiedPrivateDir` checks it, without creating it: null
/// when it is missing.
pub fn openVerifiedPrivateDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    try verifyPrivateDirectory(dir);
    return .{ .dir = dir };
}

/// Opens an existing folder that need not be private: a real folder, never
/// through a symlink, whatever its mode, as an old release left a profile's
/// folders readable by others. Null when it is missing.
pub fn openRealDirIfPresent(parent: *VerifiedDir, name: []const u8) !?VerifiedDir {
    try validateRelativeLeaf(name);
    var dir = parent.dir.openDir(getIo(), name, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer dir.close(getIo());
    if ((try dir.stat(getIo())).kind != .directory) return error.DurablePathUnsafe;
    return .{ .dir = dir };
}

pub fn openOrCreateVerifiedPrivateDir(parent: *VerifiedDir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent.dir, name);
}

pub fn openOrCreateVerifiedPrivateDirFromDir(parent: std.Io.Dir, name: []const u8) !VerifiedDir {
    return openOrCreateVerifiedPrivateChild(parent, name);
}

fn validateReplaceTarget(dir: std.Io.Dir, name: []const u8) !void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        error.SymLinkLoop, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (stat.permissions.toMode() & 0o222 == 0) return error.AccessDenied;
}

fn cleanupVerifiedTemp(dir: std.Io.Dir, name: []const u8) void {
    const stat = dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch return;
    if (stat.kind != .file or stat.nlink != 1) return;
    dir.deleteFile(getIo(), name) catch {};
}

pub fn durableReplaceVerified(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
) !void {
    return durableReplaceVerifiedWithOps(alloc, dir, name, bytes, .{});
}

fn preRenameFailed(ops: DurableOps, cause: anyerror) error{DurableReplacePreRenameFailed} {
    if (ops.pre_rename_cause) |slot| slot.* = cause;
    return error.DurableReplacePreRenameFailed;
}

pub fn durableReplaceVerifiedWithOps(
    alloc: std.mem.Allocator,
    dir: *VerifiedDir,
    name: []const u8,
    bytes: []const u8,
    ops: DurableOps,
) !void {
    e2eFailIfDurableMutationAttempted();
    try validateRelativeLeaf(name);
    validateReplaceTarget(dir.dir, name) catch |err| switch (err) {
        error.DurablePathUnsafe, error.AccessDenied => return err,
        else => return preRenameFailed(ops, err),
    };

    var random_bytes: [16]u8 = undefined;
    getIo().random(&random_bytes);
    const suffix = std.fmt.bytesToHex(random_bytes, .lower);
    const temp_name = try alloc.print(".{s}.tmp.{s}", .{ name, suffix });
    defer alloc.free(temp_name);

    var temp_exists = false;
    defer if (temp_exists) cleanupVerifiedTemp(dir.dir, temp_name);

    var file = dir.dir.createFile(getIo(), temp_name, .{
        .read = true,
        .truncate = false,
        .exclusive = true,
        .permissions = private_file_permissions,
        .resolve_beneath = true,
    }) catch |err| return preRenameFailed(ops, err);
    temp_exists = true;
    defer file.close(getIo());

    file.setPermissions(getIo(), private_file_permissions) catch return error.PrivateStatePermissionsUnsupported;
    verifyPrivateRegularFile(file) catch |err| switch (err) {
        error.DurablePathUnsafe, error.PrivateStatePermissionsUnsupported => return err,
        else => return preRenameFailed(ops, err),
    };
    file.writeStreamingAll(getIo(), bytes) catch |err| return preRenameFailed(ops, err);
    ops.sync_file(ops.ctx, file) catch |err| return preRenameFailed(ops, err);
    dir.dir.rename(temp_name, dir.dir, name, getIo()) catch |err| return preRenameFailed(ops, err);
    temp_exists = false;

    const final_stat = dir.dir.statFile(getIo(), name, .{ .follow_symlinks = false }) catch {
        return error.DurableReplacePostRenameFailed;
    };
    if (final_stat.kind != .file or final_stat.nlink != 1 or
        final_stat.permissions.toMode() & 0o777 != 0o600)
    {
        return error.DurableReplacePostRenameFailed;
    }
    ops.sync_dir(ops.ctx, dir.dir) catch return error.DurableReplacePostRenameFailed;
}

/// What an existing lock file's mode must be. A missing one is always
/// created private.
const LockFileMode = enum {
    /// 0600, as fx makes every lock file.
    private,
    /// Writable by its owner only, readable by anyone: a lock an older fx
    /// release left readable by others.
    owner_writable,
};

/// The group and other write bits.
const others_write_bits = 0o022;

/// Whether a group or other write bit is set: the one rule for state an
/// older fx release left readable by others, which fx reads only while no
/// one else can change it (D61 in `tests/tla/session_manager/system-design.md`).
pub fn othersCanWrite(permissions: std.Io.File.Permissions) bool {
    return permissions.toMode() & others_write_bits != 0;
}

/// `permissions` with the bits `othersCanWrite` checks cleared.
pub fn withoutOthersWrite(permissions: std.Io.File.Permissions) std.Io.File.Permissions {
    const mode = permissions.toMode();
    return .fromMode(mode & ~@as(@TypeOf(mode), others_write_bits));
}

/// A regular file only its owner can write, though others may read it.
fn verifyOwnerWritableRegularFile(file: std.Io.File) !void {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink != 1) return error.DurablePathUnsafe;
    if (othersCanWrite(stat.permissions)) return error.PrivateStatePermissionsUnsupported;
}

fn openOrCreatePrivateLockFile(dir: *VerifiedDir, name: []const u8, existing: LockFileMode) !std.Io.File {
    try validateRelativeLeaf(name);
    const zio = getIo();

    var file = dir.dir.openFile(zio, name, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const created = dir.dir.createFile(zio, name, .{
                .read = true,
                .truncate = false,
                .exclusive = true,
                .permissions = private_file_permissions,
                .resolve_beneath = true,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => break :blk try dir.dir.openFile(zio, name, .{
                    .mode = .read_write,
                    .allow_directory = false,
                    .follow_symlinks = false,
                    .resolve_beneath = true,
                }),
                else => return create_err,
            };
            created.setPermissions(zio, private_file_permissions) catch {
                created.close(zio);
                return error.PrivateStatePermissionsUnsupported;
            };
            syncVerifiedDir(dir.dir) catch {
                created.close(zio);
                return error.DirectorySyncFailed;
            };
            break :blk created;
        },
        error.SymLinkLoop, error.IsDir, error.NotDir => return error.DurablePathUnsafe,
        else => return err,
    };
    errdefer file.close(zio);
    switch (existing) {
        .private => try verifyPrivateRegularFile(file),
        .owner_writable => try verifyOwnerWritableRegularFile(file),
    }
    return file;
}

pub fn acquireTimedAdvisoryLock(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, .{});
}

/// `acquireTimedAdvisoryLock` on a lock file an older fx release made,
/// which may be readable by others, as such a release left its session
/// folders (D61 in `tests/tla/session_manager/system-design.md`). The file
/// keeps its mode; one others can write is refused.
pub fn acquireTimedAdvisoryLockOnOlderFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, null, .{}, .owner_writable);
}

pub fn acquireTimedAdvisoryLockWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(dir, name, deadline_ms, null, ops);
}

pub fn acquireTimedAdvisoryLockCancellable(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        .{},
    );
}

pub fn acquireTimedAdvisoryLockCancellableWithOps(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: *const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockControlled(
        dir,
        name,
        deadline_ms,
        cancel_flag,
        ops,
    );
}

fn acquireTimedAdvisoryLockControlled(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
) !TimedAdvisoryLock {
    return acquireTimedAdvisoryLockFile(dir, name, deadline_ms, cancel_flag, ops, .private);
}

fn acquireTimedAdvisoryLockFile(
    dir: *VerifiedDir,
    name: []const u8,
    deadline_ms: u64,
    cancel_flag: ?*const std.atomic.Value(bool),
    ops: LockOps,
    existing: LockFileMode,
) !TimedAdvisoryLock {
    const file = try openOrCreatePrivateLockFile(dir, name, existing);
    errdefer file.close(getIo());

    const started = ops.now_ms(ops.ctx);
    const deadline: i64 = started + @as(i64, @intCast(deadline_ms));
    while (true) {
        if (cancel_flag) |flag| {
            if (flag.load(.acquire)) return error.Cancelled;
        }
        const locked = ops.try_lock(ops.ctx, file) catch |err| switch (err) {
            error.FileLocksUnsupported => return error.LockUnsupported,
            else => return err,
        };
        if (locked) return .{ .file = file };
        if (ops.now_ms(ops.ctx) >= deadline) return error.LockBusy;
        ops.sleep_ms(ops.ctx, @min(@as(u64, 10), deadline_ms));
    }
}

pub fn copyFileAtomic(alloc: std.mem.Allocator, source_path: []const u8, dest_path: []const u8) !void {
    const zio = getIo();
    var source = openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), source_path, .follow) catch |err| return switch (err) {
        error.DurablePathUnsafe => error.NotRegularFile,
        else => err,
    };
    defer source.close(zio);

    const stat = try source.stat(zio);
    if (existingFilePermissions(dest_path)) |existing_permissions| {
        if (existing_permissions.toMode() & 0o222 == 0) return error.AccessDenied;
    }

    const temp_path = try alloc.print("{s}.tmp.{d}", .{ dest_path, nanoTimestamp() });
    defer alloc.free(temp_path);

    var cleanup_temp = true;
    defer if (cleanup_temp) std.Io.Dir.deleteFileAbsolute(zio, temp_path) catch {};

    {
        var dest = try std.Io.Dir.createFileAbsolute(zio, temp_path, .{ .truncate = true, .permissions = stat.permissions });
        defer dest.close(zio);

        var read_buf: [8192]u8 = undefined;
        var reader = source.readerStreaming(zio, &read_buf);
        var transfer_buf: [64 * 1024]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&transfer_buf);
            try dest.writeStreamingAll(zio, transfer_buf[0..n]);
            if (n < transfer_buf.len) break;
        }
        try dest.sync(zio);
    }

    try std.Io.Dir.renameAbsolute(temp_path, dest_path, zio);
    cleanup_temp = false;
}

fn existingFilePermissions(path: []const u8) ?std.Io.File.Permissions {
    const stat = std.Io.Dir.cwd().statFile(getIo(), path, .{}) catch return null;
    if (stat.kind != .file) return null;
    return stat.permissions;
}

pub fn sleep(ns: u64) void {
    getIo().sleep(.{ .nanoseconds = @intCast(ns) }, .real) catch {};
}

/// How long a closer waits for a lock before it skips what it holds, so fx's
/// close path always reaches its exit (`session_adapter.closeOpenTurns`,
/// `request_recovery.closeActive`).
pub const close_wait_ms: u64 = 1_000;

/// Tries `mutex` until `ms` milliseconds have passed on the awake clock, polling
/// about every 5 ms, and reports whether it got the lock. The bound is that
/// clock, not a count of polls: a sleep that runs long only makes the next
/// check come later, and a sleep that fails only makes the next try come sooner.
pub fn lockWithin(mutex: *std.Io.Mutex, ms: u64) bool {
    const started_ms = awakeMilliTimestamp();
    const budget_ms: i64 = @intCast(ms);
    while (!mutex.tryLock()) {
        if (awakeMilliTimestamp() - started_ms >= budget_ms) return false;
        // Dropped on purpose: the clock check above ends the wait, so a failed
        // sleep cannot stretch it (RULES R3.1).
        getIo().sleep(.fromNanoseconds(5 * std.time.ns_per_ms), .awake) catch {};
    }
    return true;
}

/// Reads terminal attributes. Every errno is an error, including the EBADF
/// that `std.posix.tcgetattr` treats as unreachable.
pub fn tcgetattr(fd: std.posix.fd_t) std.posix.TermiosGetError!std.posix.termios {
    var term = std.mem.zeroes(std.posix.termios);
    while (true) switch (tcgetattrErrno(fd, &term)) {
        .SUCCESS => return term,
        .INTR => continue,
        else => |err| return tcgetattrError(err),
    };
}

/// Whether a failed `tcgetattr` or `tcsetattr` says the descriptor is no
/// terminal, or no terminal any more: EBADF, ENOTTY, and ENOENT, which macOS
/// answers for the terminal of a window that closed (a tmux window's kill).
fn isNoTerminal(err: std.posix.E) bool {
    return switch (err) {
        .BADF, .NOTTY, .NOENT => true,
        else => false,
    };
}

/// The error of a failed `tcgetattr`.
fn tcgetattrError(err: std.posix.E) std.posix.TermiosGetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return std.posix.unexpectedErrno(err);
}

/// Linux issues the kernel ioctl: libc there writes a larger termios than Zig's.
fn tcgetattrErrno(fd: std.posix.fd_t, term: *std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcgetattr(fd, term));
    return std.posix.errno(std.c.tcgetattr(fd, term));
}

/// Sets terminal attributes. Like `tcgetattr`, every failure is an error,
/// including the EBADF and EINVAL that `std.posix` treats as unreachable.
pub fn tcsetattr(
    fd: std.posix.fd_t,
    action: std.posix.TCSA,
    term: std.posix.termios,
) std.posix.TermiosSetError!void {
    while (true) switch (tcsetattrErrno(fd, action, &term)) {
        .SUCCESS => return,
        .INTR => continue,
        else => |err| return tcsetattrError(err),
    };
}

/// The error of a failed `tcsetattr`.
fn tcsetattrError(err: std.posix.E) std.posix.TermiosSetError {
    if (isNoTerminal(err)) return error.NotATerminal;
    return switch (err) {
        .IO => error.ProcessOrphaned,
        .INVAL => error.Unexpected,
        else => std.posix.unexpectedErrno(err),
    };
}

fn tcsetattrErrno(fd: std.posix.fd_t, action: std.posix.TCSA, term: *const std.posix.termios) std.posix.E {
    if (builtin.target.os.tag == .linux) return std.os.linux.errno(std.os.linux.tcsetattr(fd, action, term));
    return std.posix.errno(std.c.tcsetattr(fd, action, term));
}

pub fn makeDirRecursive(path: []const u8) !void {
    const zio = getIo();
    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => {
                if (std.Io.Dir.path.dirname(path)) |parent| try makeDirRecursive(parent);
                // Another thread or process may have created it since the first attempt.
                std.Io.Dir.createDirAbsolute(zio, path, .default_dir) catch |retry_err| switch (retry_err) {
                    error.PathAlreadyExists => {},
                    else => return retry_err,
                };
            },
        };
    } else {
        std.Io.Dir.cwd().createDirPath(zio, path) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
    }
}

pub fn realpathAlloc(alloc: std.mem.Allocator, path: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&buf, "{s}", .{path}, 0) catch return error.NameTooLong;
    var result_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const ptr = std.c.realpath(path_z, &result_buf) orelse {
        return switch (std.posix.errno(-1)) {
            .NOENT => error.FileNotFound,
            .NOTDIR => error.NotDir,
            .LOOP => error.SymLinkLoop,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NAMETOOLONG => error.NameTooLong,
            .INVAL => error.BadPathName,
            .IO => error.InputOutput,
            .NOMEM => error.OutOfMemory,
            else => |err| std.posix.unexpectedErrno(err),
        };
    };
    const resolved = std.mem.sliceTo(ptr, 0);
    return alloc.dupe(u8, resolved);
}

fn handlePathAlloc(alloc: std.mem.Allocator, handle: std.Io.File.Handle) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        // F_GETPATH (macOS fcntl command 50): resolve filesystem path for an fd.
        var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const rc = std.c.fcntl(handle, @as(c_int, 50), @intFromPtr(&path_buf));
        if (rc == -1) return error.HandlePathUnavailable;
        return alloc.dupe(u8, std.mem.sliceTo(&path_buf, 0));
    } else if (comptime builtin.target.os.tag == .linux) {
        var fd_path_buf: [64:0]u8 = undefined;
        _ = std.mem.printSentinel(&fd_path_buf, "/proc/self/fd/{d}", .{handle}, 0) catch return error.HandlePathUnavailable;
        var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const rc = std.c.readlink(&fd_path_buf, &link_buf, link_buf.len);
        if (rc < 0) return error.HandlePathUnavailable;
        return alloc.dupe(u8, link_buf[0..@intCast(rc)]);
    } else {
        return error.HandlePathUnavailable;
    }
}

/// Returns absolute path evidence reported by an already-open regular file
/// handle. The caller owns the returned path. Deleted or otherwise
/// unresolvable handles fail closed.
pub fn openedFilePathAlloc(alloc: std.mem.Allocator, file: std.Io.File) ![]u8 {
    const stat = try file.stat(getIo());
    if (stat.kind != .file or stat.nlink == 0) return error.HandlePathUnavailable;
    const path = try handlePathAlloc(alloc, file.handle);
    errdefer alloc.free(path);
    if (!std.Io.Dir.path.isAbsolute(path)) return error.HandlePathUnavailable;
    if (comptime builtin.target.os.tag == .linux) {
        if (std.mem.endsWith(u8, path, " (deleted)")) return error.HandlePathUnavailable;
    }
    return path;
}

pub fn dirRealpathAlloc(alloc: std.mem.Allocator, dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    if (comptime builtin.target.os.tag == .macos or builtin.target.os.tag == .ios) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .linux) {
        const dir_path = handlePathAlloc(alloc, dir.handle) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.FileNotFound,
        };
        if (sub_path.len == 0) return dir_path;
        defer alloc.free(dir_path);
        const joined = try std.Io.Dir.path.join(alloc, &.{ dir_path, sub_path });
        defer alloc.free(joined);
        return realpathAlloc(alloc, joined);
    } else if (comptime builtin.target.os.tag == .wasi) {
        if (std.Io.Dir.path.isAbsolute(sub_path)) return alloc.dupe(u8, sub_path);
        return std.Io.Dir.path.resolveAlloc(alloc, &.{sub_path});
    } else {
        @compileError("dirRealpathAlloc not implemented for this OS");
    }
}

/// Holds each standard stream the parent left closed open on /dev/null,
/// read-only, so no file fx opens later takes its number. A write meant for a
/// closed stdout then fails, instead of landing in that file, such as the
/// session store's lock, and a read of a closed stdin ends at once. Call it
/// before fx opens anything.
pub fn reserveClosedStandardStreams() void {
    if (comptime !builtin.link_libc or builtin.target.os.tag == .windows) return;
    for ([_]std.c.fd_t{ 0, 1, 2 }) |fd| {
        if (std.c.fcntl(fd, std.c.F.GETFD) != -1) continue;
        // `open` returns the lowest free number, which is `fd` once the
        // closed streams below it are held.
        const held = std.c.open("/dev/null", .{ .ACCMODE = .RDONLY });
        if (held < 0) return;
        if (held != fd) {
            _ = std.c.dup2(held, fd);
            _ = std.c.close(held);
        }
    }
}
