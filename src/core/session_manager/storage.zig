//! L0 (posix storage): the only code in the session manager that touches the
//! file system. It knows nothing about sessions.
//!
//! Policy owned here:
//! - every folder is created `0700` and every file `0600`;
//! - nothing under the root is reached through a symlink: existing files and
//!   folders open with `follow_symlinks = false`, and new files are created
//!   exclusively, which fails on any existing name, a symlink included;
//! - writes and reads loop until done, so callers never see partial I/O.
//!
//! With `-Dhooks=true`, every call first consults the fault injector in
//! `storage_fault.zig`, which models process and machine crashes for tests
//! and the driver. Without hooks that code does not exist in the binary.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Io = std.Io;

pub const hooks = build_options.hooks;
pub const Fault = if (hooks) @import("storage_fault.zig").Fault else void;

const folder_mode: std.posix.mode_t = 0o700;
pub const file_mode: std.posix.mode_t = 0o600;
/// A blob never changes once written, and a tool may open it by path (D49).
pub const blob_mode: std.posix.mode_t = 0o400;

pub const Error = error{
    /// No file or folder by that name.
    NotFound,
    /// An exclusive create or a folder rename hit an existing name.
    AlreadyExists,
    /// A symlink, a name of the wrong kind, or a permission denial.
    Refused,
    /// Disk full or quota exhausted.
    NoSpace,
    /// The file system is mounted read-only.
    ReadOnly,
    /// A file-size limit (RLIMIT_FSIZE) was reached.
    TooBig,
    /// Any other failure. After a failed write or sync, durability is unknown.
    Io,
    /// The calling task was canceled; the operation may be partly done.
    Canceled,
};

/// I/O failures as the API reports them (D29): the OS cause when it is
/// known, `Io` otherwise. After a failed write or sync, durability is
/// unknown whichever it is.
pub const IoFault = error{ Io, NoSpaceLeft, AccessDenied, ReadOnlyFileSystem, FileTooBig };

/// Keeps the cause of a storage failure, and of one already classified;
/// anything else is `Io`.
pub fn ioFault(err: anyerror) IoFault {
    return switch (err) {
        error.NoSpace, error.NoSpaceLeft => error.NoSpaceLeft,
        error.Refused, error.AccessDenied => error.AccessDenied,
        error.ReadOnly, error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.TooBig, error.FileTooBig => error.FileTooBig,
        else => error.Io,
    };
}

/// A folder opened for listing (`openDir`, `openRoot`). Linux opens any
/// other folder with `O_PATH`, which `syncDir` cannot sync (EBADF).
pub const Dir = struct { handle: Io.Dir };
pub const File = struct { handle: Io.File };

pub const Access = enum { read_only, read_write };

pub const Kind = enum { file, directory, other };

const Stat = struct {
    size: u64,
    kind: Kind,
    /// Permission bits only (`0o777` mask).
    mode: std.posix.mode_t,
    /// Last modification, milliseconds since the epoch.
    mtime_ms: i64,
};

pub const Entry = struct {
    /// Borrowed; valid until the next call to `Listing.next`.
    name: []const u8,
    kind: Kind,
};

/// A handle to the file system. Small and copied by value; it owns nothing.
pub const Storage = struct {
    io: Io,
    /// Test-only fault injector, borrowed. Null means real behavior.
    fault: if (hooks) ?*Fault else void = if (hooks) null else {},

    /// Opens the sessions root, creating missing parents with default
    /// permissions and the root itself `0700`. The root may not be a symlink;
    /// its parents may.
    pub fn openRoot(s: Storage, path: []const u8) Error!Dir {
        try s.alive();
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        const name = std.Io.Dir.path.basename(path);
        const cwd = Io.Dir.cwd();
        // Missing parents are the manager's own folders, so private too, for
        // example `~/.tx/sessions` on a machine that never ran v1 (D19).
        // Existing ones are left as they are.
        _ = cwd.createDirPathStatus(s.io, parent_path, .fromMode(folder_mode)) catch |err| return translate(err);
        var parent = cwd.openDir(s.io, parent_path, .{}) catch |err| return translate(err);
        defer parent.close(s.io);
        return s.ensureDir(.{ .handle = parent }, name);
    }

    /// Whether the sessions root exists, creating neither it nor its parents.
    pub fn rootExists(s: Storage, path: []const u8) Error!bool {
        try s.alive();
        const parent_path = std.Io.Dir.path.dirname(path) orelse ".";
        var parent = Io.Dir.cwd().openDir(s.io, parent_path, .{}) catch |err| return switch (translate(err)) {
            error.NotFound => false,
            else => |e| e,
        };
        defer parent.close(s.io);
        _ = s.stat(.{ .handle = parent }, std.Io.Dir.path.basename(path)) catch |err| return switch (err) {
            error.NotFound => false,
            else => err,
        };
        return true;
    }

    /// Opens `name` inside `parent`, creating it `0700` if it is missing.
    pub fn ensureDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        s.makeDir(parent, name) catch |err| switch (err) {
            error.AlreadyExists => {},
            else => return err,
        };
        return s.openDir(parent, name);
    }

    pub fn openDir(s: Storage, parent: Dir, name: []const u8) Error!Dir {
        try s.alive();
        assertComponent(name);
        const handle = parent.handle.openDir(s.io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        return .{ .handle = handle };
    }

    pub fn closeDir(s: Storage, dir: Dir) void {
        dir.handle.close(s.io);
    }

    /// Creates a folder `0700`. Fails with AlreadyExists if the name exists.
    pub fn makeDir(s: Storage, parent: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        parent.handle.createDir(s.io, name, .fromMode(folder_mode)) catch |err|
            return translate(err);
        if (hooks) if (s.fault) |f| try f.noteCreate(s, parent, name);
    }

    /// Creates a new file `0600`, opened for reading and writing. Fails with
    /// AlreadyExists if the name exists, including as a symlink.
    pub fn createFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.createFileMode(dir, name, file_mode);
    }

    /// As `createFile`, but `0400`: the returned handle still writes the new
    /// file, and nothing can open it for writing afterwards (D49).
    pub fn createReadOnlyFile(s: Storage, dir: Dir, name: []const u8) Error!File {
        return s.createFileMode(dir, name, blob_mode);
    }

    fn createFileMode(s: Storage, dir: Dir, name: []const u8, mode: std.posix.mode_t) Error!File {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        const handle = dir.handle.createFile(s.io, name, .{
            .read = true,
            .truncate = false,
            .exclusive = true,
            .permissions = .fromMode(mode),
            .resolve_beneath = true,
        }) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| {
            f.noteCreate(s, dir, name) catch |err| {
                handle.close(s.io);
                return err;
            };
        };
        return .{ .handle = handle };
    }

    /// Opens an existing regular file. A symlink, a folder, or any other kind
    /// of file, such as a FIFO, is Refused. The open itself does not block: a
    /// FIFO with no writer would hold a blocking open forever (RULES.md R3.1).
    pub fn openFile(s: Storage, dir: Dir, name: []const u8, access: Access) Error!File {
        try s.alive();
        assertComponent(name);
        if (comptime builtin.target.os.tag == .windows or builtin.target.os.tag == .wasi) {
            const handle = dir.handle.openFile(s.io, name, .{
                .mode = switch (access) {
                    .read_only => .read_only,
                    .read_write => .read_write,
                },
                .allow_directory = false,
                .follow_symlinks = false,
                .resolve_beneath = true,
            }) catch |err| return translate(err);
            return .{ .handle = handle };
        }
        var flags: std.posix.O = .{
            .ACCMODE = switch (access) {
                .read_only => .RDONLY,
                .read_write => .RDWR,
            },
            .NOFOLLOW = true,
            .NONBLOCK = true,
        };
        if (@hasField(std.posix.O, "CLOEXEC")) flags.CLOEXEC = true;
        if (@hasField(std.posix.O, "NOCTTY")) flags.NOCTTY = true;
        if (@hasField(std.posix.O, "LARGEFILE")) flags.LARGEFILE = true;
        if (@hasField(std.posix.O, "RESOLVE_BENEATH")) flags.RESOLVE_BENEATH = true;
        const fd = try openAt(dir.handle.handle, name, flags);
        const handle: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        errdefer handle.close(s.io);
        const st = handle.stat(s.io) catch |err| return translate(err);
        if (st.kind != .file) return error.Refused;
        try clearNonblocking(fd);
        return .{ .handle = .{ .handle = fd, .flags = .{ .nonblocking = false } } };
    }

    pub fn closeFile(s: Storage, file: File) void {
        if (hooks) if (s.fault) |f| f.noteClose(s, file);
        file.handle.close(s.io);
    }

    /// Closes a derived file that is written without a sync on purpose (the
    /// index): a crash may lose its tail, and rebuild re-derives it.
    pub fn closeDerived(s: Storage, file: File) void {
        if (hooks) if (s.fault) |f| f.forgetWriter(file);
        file.handle.close(s.io);
    }

    pub fn length(s: Storage, file: File) Error!u64 {
        try s.alive();
        return file.handle.length(s.io) catch |err| translate(err);
    }

    /// Stats an open file's own handle, so a name that another process
    /// appends to cannot be swapped under the read. Size and modification
    /// time together are what a reader uses to tell whether what it cached
    /// from this file is still current.
    pub fn statFile(s: Storage, file: File) Error!Stat {
        try s.alive();
        const st = file.handle.stat(s.io) catch |err| return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    /// Reads into `buffer` from `offset` until it is full or the file ends.
    /// Returns the number of bytes read.
    pub fn readAt(s: Storage, file: File, buffer: []u8, offset: u64) Error!usize {
        try s.alive();
        if (hooks) if (s.fault) |f| if (f.takeReadFailure()) return f.fail_error;
        var done: usize = 0;
        while (done < buffer.len) {
            const n = file.handle.readPositional(s.io, &.{buffer[done..]}, offset + done) catch |err|
                return translate(err);
            if (n == 0) break;
            done += n;
        }
        return done;
    }

    /// Writes all of `bytes` at `offset`.
    pub fn writeAt(s: Storage, file: File, bytes: []const u8, offset: u64) Error!void {
        try s.alive();
        try s.mutate();
        var allowed = bytes.len;
        var outcome: WriteOutcome = .complete;
        if (hooks) if (s.fault) |f| {
            try f.noteBeforeWrite(s, file);
            const plan = f.planWrite(bytes.len);
            allowed = plan.allowed;
            outcome = plan.outcome;
        };
        file.handle.writePositionalAll(s.io, bytes[0..allowed], offset) catch |err|
            return translate(err);
        switch (outcome) {
            .complete => {},
            .fail => {
                if (hooks) if (s.fault) |f| return f.fail_error;
                return error.Io;
            },
            .die => {
                if (hooks) if (s.fault) |f| f.kill();
                return error.Io;
            },
        }
    }

    /// Durability point for one file: a plain `fsync` (D3).
    pub fn sync(s: Storage, file: File) Error!void {
        try s.alive();
        try s.mutate();
        if (hooks) if (s.fault) |f| if (f.takeSyncFailure()) return f.fail_error;
        file.handle.sync(s.io) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteSync(s, file);
    }

    /// Makes created, renamed and removed names inside `dir` durable.
    pub fn syncDir(s: Storage, dir: Dir) Error!void {
        try s.alive();
        try s.mutate();
        const as_file: Io.File = .{ .handle = dir.handle.handle, .flags = .{ .nonblocking = false } };
        as_file.sync(s.io) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteDirSync(s, dir);
    }

    /// Cuts the file to `new_length` bytes.
    pub fn setLength(s: Storage, file: File, new_length: u64) Error!void {
        try s.alive();
        try s.mutate();
        file.handle.setLength(s.io, new_length) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| f.noteSetLength(file, new_length);
    }

    /// Takes an exclusive `flock` without waiting. Returns false if another
    /// open file description holds it. The kernel releases it on process exit.
    pub fn tryLock(s: Storage, file: File) Error!bool {
        try s.alive();
        return file.handle.tryLock(s.io, .exclusive) catch |err| translate(err);
    }

    pub fn unlock(s: Storage, file: File) void {
        file.handle.unlock(s.io);
    }

    /// Records the writer's PID in the lock file the caller holds. Best
    /// effort: a failed write leaves the file as it was, and `readLockPid`
    /// then reports no PID. It skips `mutate`, so fault schedules see only
    /// the session's own writes.
    pub fn writeLockPid(s: Storage, file: File, pid: i64) void {
        if (pid <= 0) return;
        var buf: [lock_pid_max_bytes]u8 = undefined;
        const text = std.mem.print(&buf, "{d}\n", .{pid}) catch return;
        file.handle.writePositionalAll(s.io, text, 0) catch return;
        file.handle.setLength(s.io, text.len) catch return;
    }

    /// Empties the PID record on a clean close, so a free lock file reads as
    /// empty. Best effort, like `writeLockPid`.
    pub fn clearLockPid(s: Storage, file: File) void {
        file.handle.setLength(s.io, 0) catch return;
    }

    /// The PID the lock file's writer recorded, or null when none is readable.
    pub fn readLockPid(s: Storage, file: File) ?i64 {
        var buf: [lock_pid_max_bytes]u8 = undefined;
        var done: usize = 0;
        while (done < buf.len) {
            const n = file.handle.readPositional(s.io, &.{buf[done..]}, done) catch return null;
            if (n == 0) break;
            done += n;
        }
        return parseLockPid(buf[0..done]);
    }

    /// Renames within the root. A file rename replaces an existing file; a
    /// folder rename never replaces a non-empty folder (AlreadyExists).
    pub fn rename(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.rename(old_dir.handle, old_name, new_dir.handle, new_name, s.io) catch |err|
            return translate(err);
        if (hooks) if (s.fault) |f| try f.noteRename(s, old_dir, old_name, new_dir, new_name);
    }

    /// Hard link (fork blobs). Fails if the new name exists.
    pub fn link(s: Storage, old_dir: Dir, old_name: []const u8, new_dir: Dir, new_name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(old_name);
        assertComponent(new_name);
        Io.Dir.hardLink(old_dir.handle, old_name, new_dir.handle, new_name, s.io, .{
            .follow_symlinks = false,
        }) catch |err| return translate(err);
        if (hooks) if (s.fault) |f| try f.noteCreate(s, new_dir, new_name);
    }

    pub fn deleteFile(s: Storage, dir: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        dir.handle.deleteFile(s.io, name) catch |err| return translate(err);
    }

    /// Removes a folder and everything in it. A missing name is not an error.
    pub fn deleteTree(s: Storage, dir: Dir, name: []const u8) Error!void {
        try s.alive();
        try s.mutate();
        assertComponent(name);
        dir.handle.deleteTree(s.io, name) catch |err| return translate(err);
    }

    /// Stats a name without following a symlink.
    pub fn stat(s: Storage, dir: Dir, name: []const u8) Error!Stat {
        try s.alive();
        assertComponent(name);
        const st = dir.handle.statFile(s.io, name, .{ .follow_symlinks = false }) catch |err|
            return translate(err);
        return .{
            .size = st.size,
            .kind = switch (st.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
            .mode = st.permissions.toMode() & 0o777,
            .mtime_ms = st.mtime.toMilliseconds(),
        };
    }

    /// Lists a folder opened by this Storage.
    pub fn list(s: Storage, dir: Dir) Listing {
        return .{ .io = s.io, .iterator = dir.handle.iterate() };
    }

    fn mutate(s: Storage) Error!void {
        if (hooks) if (s.fault) |f| if (f.mutate()) return error.Io;
    }

    fn alive(s: Storage) Error!void {
        if (hooks) if (s.fault) |f| if (f.dead) return error.Io;
    }
};

/// Bytes read from a lock file to find its writer's PID. A signed 64-bit
/// number has at most 19 digits, so this leaves room for the newline.
const lock_pid_max_bytes: usize = 32;

/// The PID a lock file's writer recorded: digits only, with surrounding
/// whitespace allowed, naming a positive process. Anything else is null.
fn parseLockPid(bytes: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, bytes, " \t\r\n");
    if (trimmed.len == 0) return null;
    for (trimmed) |byte| if (!std.ascii.isDigit(byte)) return null;
    const pid = std.fmt.parseInt(i64, trimmed, 10) catch return null;
    if (pid <= 0) return null;
    return pid;
}

const Listing = struct {
    io: Io,
    iterator: Io.Dir.Iterator,

    pub fn next(l: *Listing) Error!?Entry {
        const entry = (l.iterator.next(l.io) catch |err| return translate(err)) orelse return null;
        return .{
            .name = entry.name,
            .kind = switch (entry.kind) {
                .file => .file,
                .directory => .directory,
                else => .other,
            },
        };
    }
};

pub const WriteOutcome = enum { complete, fail, die };

/// A name must be one path component: the manager builds every path from
/// validated ids and fixed names, so anything else is a programming error.
fn assertComponent(name: []const u8) void {
    std.debug.assert(name.len > 0);
    std.debug.assert(std.mem.findScalar(u8, name, '/') == null);
    std.debug.assert(!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, ".."));
}

/// The open system call, with EINTR retried. `std.posix.openat` has no case
/// for EROFS, and macOS reports a socket with errno 102, which `std.c.E` does
/// not name: both reached `unexpectedErrno` and came back as Io, so this maps
/// the errno itself.
fn openAt(dir_fd: std.posix.fd_t, name: []const u8, flags: std.posix.O) Error!std.posix.fd_t {
    const path = std.posix.toPosixPath(name) catch return error.Io;
    while (true) {
        if (comptime builtin.target.os.tag == .linux) {
            const rc = std.os.linux.openat(dir_fd, &path, flags, 0);
            switch (std.os.linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                else => |err| return openErrno(err),
            }
        } else {
            const rc = std.c.openat(dir_fd, &path, flags, @as(c_uint, 0));
            if (rc != -1) return rc;
            const err = std.c.errno(rc);
            if (err == .INTR) continue;
            return openErrno(err);
        }
    }
}

/// What a failed open means: the same as `translate` gives for the error
/// `std.posix.openat` names, except that EROFS keeps its cause (D29) and a
/// socket or device, which is not a regular file, is Refused.
fn openErrno(err: anytype) Error {
    if (comptime builtin.target.os.tag.isDarwin()) {
        if (@backingInt(err) == 102) return error.Refused;
    }
    return switch (err) {
        .NOENT, .SRCH => error.NotFound,
        .EXIST => error.AlreadyExists,
        .LOOP, .ISDIR, .NOTDIR, .ACCES, .PERM, .INVAL, .ILSEQ, .NXIO, .NODEV => error.Refused,
        .NOSPC => error.NoSpace,
        .ROFS => error.ReadOnly,
        .FBIG, .OVERFLOW => error.TooBig,
        else => error.Io,
    };
}

/// Makes reads and writes on `fd` wait again, once `openFile` knows it is a
/// regular file.
fn clearNonblocking(fd: std.posix.fd_t) Error!void {
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    const current: usize = while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
        switch (std.posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            else => return error.Io,
        }
    };
    while (true) {
        const rc = std.posix.system.fcntl(fd, std.posix.F.SETFL, current & ~nonblock);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return,
            .INTR => continue,
            else => return error.Io,
        }
    }
}

fn translate(err: anyerror) Error {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists, error.DirNotEmpty => error.AlreadyExists,
        error.SymLinkLoop,
        error.NotDir,
        error.IsDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.BadPathName,
        => error.Refused,
        error.NoSpaceLeft, error.DiskQuota => error.NoSpace,
        error.ReadOnlyFileSystem => error.ReadOnly,
        error.FileTooBig => error.TooBig,
        error.Canceled => error.Canceled,
        else => error.Io,
    };
}

// ---------------------------------------------------------------------------
// Tests
