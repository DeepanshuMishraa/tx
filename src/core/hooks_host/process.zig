//! Runs one hook process for the hooks engine: a real process with a bounded
//! read loop, a deadline, and a kill that reaches everything it started.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const builtin = @import("builtin");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const live_groups = @import("live_groups.zig");
const process_group = @import("../shared/process_group.zig");
const child_env = @import("../child_env/child_env.zig");
const session_layout = @import("../session/session_layout.zig");
const self_exe = @import("../shared/self_exe.zig");

/// Why the read loop stopped before both streams ended.
const Stop = enum { none, cancelled, timed_out, too_much_output };

/// How much input tx writes in the calling task when it cannot start one.
const inline_stdin_bytes = 16 * 1024;

/// How long the read loop waits for data before it looks at the deadline and the cancel flag.
const poll_ms = 50;
/// Room the reader keeps free for each read of hook output, in bytes.
const read_room_bytes = 256;

/// Runs one hook process to its end: writes `request.stdin`, reads stdout and
/// stderr up to their limits, and stops the whole process group on timeout,
/// cancel, or too much output. Buffers in the result are allocated with `alloc`.
/// `base_env` is the environment the hook starts from; null means tx's own. `owner` is the runtime that starts
/// the hook, so its group is stopped with that runtime and no other.
pub fn run(
    alloc: std.mem.Allocator,
    io: std.Io,
    base_env: ?*const std.process.Environ.Map,
    owner: live_groups.Owner,
    request: hooks.host.ProcessRequest,
) std.mem.Allocator.Error!hooks.host.ProcessResult {
    if (builtin.target.os.tag == .wasi or builtin.single_threaded) {
        return .{ .spawn_failed = try alloc.dupe(u8, "this tx build cannot run hook processes") };
    }
    if (request.cancel) |flag| {
        if (flag.load(.acquire)) return .cancelled;
    }

    // A hook that would be past the list's size does not start. The check is only a hint: the door decides below.
    if (!process_group.hasRoom()) return refuseFull(alloc, request.argv);

    var env = if (base_env) |map|
        try map.clone(alloc)
    else
        io_mod.cloneEnvironMap(alloc) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .spawn_failed = try alloc.dupe(u8, "tx could not read its environment") },
        };
    defer env.deinit();
    // The event agent's chat and names, as every program of that agent gets
    // them, so the ones tx inherited from an outer tx are removed.
    try child_env.apply(&env, .{
        .session_id = request.session_id,
        .agent = request.agent,
        .parent_session_id = session_layout.outerChat(base_env),
        .executable = self_exe.programPath(),
    });
    for (request.env) |entry| try env.put(entry.name, entry.value);

    // The door lists the group at once, so a signal handler or a close can
    // stop it, and from a close's save on no hook starts: not even the next
    // hook of a chain whose first one ended after the save
    // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose). tx does not
    // run a hook it could not stop.
    const spawned = process_group.spawn(io, .{
        .argv = request.argv,
        .cwd = .{ .path = request.cwd },
        .environ_map = &env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .owner = owner }) catch |err| switch (err) {
        error.TooManyChildren => return refuseFull(alloc, request.argv),
        else => return .{ .spawn_failed = try fmt_rt.allocPrint(alloc, "{s}: {s}", .{ request.argv[0], @errorName(err) }) },
    };
    var child = spawned.child;
    const slot = spawned.slot;
    const pid = child.id.?;

    const stdin_file = child.stdin.?;
    child.stdin = null;
    var tasks: std.Io.Group = .init;
    tasks.concurrent(io, writeInput, .{ io, stdin_file, request.stdin }) catch |err| {
        if (request.stdin.len <= inline_stdin_bytes) {
            writeInput(io, stdin_file, request.stdin);
        } else {
            stdin_file.close(io);
            stopGroup(pid, request.argv[0], "no task to write its input");
            process_group.release(slot);
            _ = reap(io, &child, &tasks);
            debug_trace.logf("hooks", "could not start a task to write hook input err={s}", .{@errorName(err)});
            return .{ .spawn_failed = try alloc.dupe(u8, "tx could not start a task to write the hook's input") };
        }
    };

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(alloc, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();
    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, request.timeout_ms);
    var stop: Stop = .none;
    while (true) {
        if (request.cancel) |flag| {
            if (flag.load(.acquire)) {
                stop = .cancelled;
                break;
            }
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) {
            stop = .timed_out;
            break;
        }
        const wait_ms = @min(poll_ms, deadline - now);
        multi_reader.fill(read_room_bytes, .{ .duration = .{
            .clock = .awake,
            .raw = .fromMilliseconds(wait_ms),
        } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.EndOfStream => break,
            error.Canceled => {
                stop = .cancelled;
                break;
            },
            else => break,
        };
        if (stdout_reader.buffered().len > request.stdout_limit or
            stderr_reader.buffered().len > request.stderr_limit)
        {
            stop = .too_much_output;
            break;
        }
    }

    // Both streams ended, or a read failed, but the hook may still run. Watch its
    // exit under the same limits. The watch reaps the pid itself, so `reap` must
    // not wait for it again.
    var exit_term: ?std.process.Child.Term = null;
    var reaped = false;
    if (stop == .none) {
        stop = watchExit(io, pid, request.cancel, deadline, &exit_term);
        reaped = stop == .none;
    }
    if (stop != .none) {
        stopGroup(pid, request.argv[0], @tagName(stop));
    }
    // The group has ended or is about to be stopped, so the list lets go before the reap.
    process_group.release(slot);
    // Pending reads point into the reader buffers, so they must stop before the
    // buffers move and before the pipes close.
    multi_reader.batch.cancel(io);
    const term = if (reaped) finishPolled(io, &child, &tasks, exit_term) else reap(io, &child, &tasks);

    switch (stop) {
        .timed_out => return .timed_out,
        .cancelled => return .cancelled,
        .too_much_output => {
            const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
            return .{ .exited = .{
                .code = exitCodeOf(term),
                .stdout = out.stdout,
                .stderr = out.stderr,
                .stdout_overflow = true,
            } };
        },
        .none => {},
    }

    if (term == null) {
        return .{ .spawn_failed = try alloc.dupe(u8, "tx could not wait for the hook process") };
    }

    const out = try takeOutputs(alloc, &multi_reader, request.stdout_limit, request.stderr_limit);
    return switch (term.?) {
        .exited => |code| .{ .exited = .{ .code = code, .stdout = out.stdout, .stderr = out.stderr } },
        .signal => |sig| signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = @backingInt(sig), .stderr = out.stderr } };
        },
        .stopped, .unknown => signaled: {
            alloc.free(out.stdout);
            break :signaled .{ .signaled = .{ .signal = 0, .stderr = out.stderr } };
        },
    };
}

/// Writes every byte a hook asked for, then closes its stdin.
fn writeInput(io: std.Io, file: std.Io.File, stdin: []const u8) void {
    // A hook that exits without reading makes this write fail. Its exit status decides the outcome.
    file.writeStreamingAll(io, stdin) catch {};
    file.close(io);
}

/// Kills the hook's whole process group, or the process alone when the group is gone.
fn stopGroup(pid: std.posix.pid_t, argv0: []const u8, reason: []const u8) void {
    // Both kills fail only with ESRCH: the hook and its group have already exited, so there is nothing to stop.
    std.posix.kill(-pid, .KILL) catch std.posix.kill(pid, .KILL) catch {};
    debug_trace.logf("hooks", "stopped hook process {s} pid={d}: {s}", .{ argv0, pid, reason });
}

/// The result for a hook that does not start because the registry is full. The trace gives the size of
/// the command, never its text (R3.8).
fn refuseFull(alloc: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error!hooks.host.ProcessResult {
    debug_trace.logf("hooks", "refused kind=hook process bytes={d} reason=too many live groups", .{argvBytes(argv)});
    return .{ .spawn_failed = try alloc.dupe(u8, "tx could not start the hook: too many hook processes are running") };
}

/// The bytes in a command's arguments. A trace reports this size, never the text.
pub fn argvBytes(argv: []const []const u8) usize {
    var total: usize = 0;
    for (argv) |arg| total += arg.len;
    return total;
}

/// One non-blocking look at whether the hook has exited.
const Poll = union(enum) {
    running,
    exited: std.process.Child.Term,
    failed: std.posix.E,
};

/// Asks the kernel, without blocking, whether `pid` has exited. An exit reaps the
/// pid, so the caller must not wait for it again.
fn pollExit(pid: std.posix.pid_t) Poll {
    var status: if (builtin.link_libc) c_int else i32 = undefined;
    while (true) {
        const rc = std.posix.system.wait4(pid, &status, std.posix.W.NOHANG, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return .running;
                return .{ .exited = statusToTerm(@bitCast(status)) };
            },
            .INTR => continue,
            else => |err| return .{ .failed = err },
        }
    }
}

/// Reads a wait status the way the standard library's `Child.wait` does.
fn statusToTerm(status: u32) std.process.Child.Term {
    return if (std.posix.W.IFEXITED(status))
        .{ .exited = std.posix.W.EXITSTATUS(status) }
    else if (std.posix.W.IFSIGNALED(status))
        .{ .signal = std.posix.W.TERMSIG(status) }
    else if (std.posix.W.IFSTOPPED(status))
        .{ .stopped = std.posix.W.STOPSIG(status) }
    else
        .{ .unknown = status };
}

/// Watches the hook's exit after its output has ended. It checks the cancel flag
/// and the deadline every `poll_ms`. Returns `.none` once the hook has exited: the
/// poll reaped the pid, and `exit_term` holds its exit (null when the poll
/// failed). Returns `.cancelled` or `.timed_out` while the hook still runs, and
/// the caller then stops its group.
fn watchExit(
    io: std.Io,
    pid: std.posix.pid_t,
    cancel: ?*const std.atomic.Value(bool),
    deadline: i64,
    exit_term: *?std.process.Child.Term,
) Stop {
    while (true) {
        if (cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        const now = std.Io.Clock.awake.now(io).toMilliseconds();
        if (now >= deadline) return .timed_out;
        switch (pollExit(pid)) {
            .running => {},
            .exited => |term| {
                exit_term.* = term;
                return .none;
            },
            .failed => |err| {
                // The state of the pid is unknown, so no group signal is sent: after a
                // reap, the pid could belong to another process.
                debug_trace.logf("hooks", "could not poll hook process pid={d} err={s}", .{ pid, @tagName(err) });
                return .none;
            },
        }
        const wait_ms = @min(poll_ms, deadline - now);
        // Nothing signals this loop: the cancel flag is a plain atomic, and Child.wait has no timeout, so poll.
        io_mod.sleep(@as(u64, @intCast(wait_ms)) * std.time.ns_per_ms);
    }
}

/// Ends a child that `watchExit` reaped. It closes the pipes that `Child.wait`
/// would close, clears the child's id, and stops the input task. Stdin is already
/// with the input task, which closes it.
fn finishPolled(
    io: std.Io,
    child: *std.process.Child,
    tasks: *std.Io.Group,
    exit_term: ?std.process.Child.Term,
) ?std.process.Child.Term {
    if (child.stdout) |file| {
        file.close(io);
        child.stdout = null;
    }
    if (child.stderr) |file| {
        file.close(io);
        child.stderr = null;
    }
    child.id = null;
    tasks.cancel(io);
    return exit_term;
}

/// Waits for the hook without being cancelled, then stops its input task. The
/// task may be blocked writing to a pipe a background job still holds open, so
/// it is cancelled rather than awaited. `writeInput` closes the pipe either way.
fn reap(io: std.Io, child: *std.process.Child, tasks: *std.Io.Group) ?std.process.Child.Term {
    const protection = io.swapCancelProtection(.blocked);
    const term = child.wait(io) catch |err| blk: {
        debug_trace.logf("hooks", "could not wait for hook process err={s}", .{@errorName(err)});
        break :blk null;
    };
    _ = io.swapCancelProtection(protection);
    tasks.cancel(io);
    return term;
}

/// The output a finished hook left, each cut to its limit. The caller owns both slices.
const Outputs = struct { stdout: []u8, stderr: []u8 };

/// Takes the bytes the reader buffered for stdout and stderr, each cut to its limit. A failed
/// cut frees the bytes it was given, so an error leaves nothing behind.
fn takeOutputs(
    alloc: std.mem.Allocator,
    multi_reader: *std.Io.File.MultiReader,
    stdout_limit: usize,
    stderr_limit: usize,
) std.mem.Allocator.Error!Outputs {
    const raw_stdout = try multi_reader.toOwnedSlice(0);
    const stdout = cutOwned(alloc, raw_stdout, stdout_limit) catch |err| {
        alloc.free(raw_stdout);
        return err;
    };
    errdefer alloc.free(stdout);
    const raw_stderr = try multi_reader.toOwnedSlice(1);
    const stderr = cutOwned(alloc, raw_stderr, stderr_limit) catch |err| {
        alloc.free(raw_stderr);
        return err;
    };
    return .{ .stdout = stdout, .stderr = stderr };
}

/// Returns the first `limit` bytes of `bytes`, freeing `bytes` when it must copy.
fn cutOwned(alloc: std.mem.Allocator, bytes: []u8, limit: usize) std.mem.Allocator.Error![]u8 {
    if (bytes.len <= limit) return bytes;
    const short = alloc.dupe(u8, bytes[0..limit]) catch |err| {
        alloc.free(bytes);
        return err;
    };
    alloc.free(bytes);
    return short;
}

/// The exit code of a finished hook, or 0 when it did not exit.
fn exitCodeOf(term: ?std.process.Child.Term) u8 {
    const ended = term orelse return 0;
    return switch (ended) {
        .exited => |code| code,
        else => 0,
    };
}
