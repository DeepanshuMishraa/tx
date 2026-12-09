//! The session's side of the MCP owner (`tests/tla/mcp_host/SharedServers.tla`).
//!
//! One client connects lazily, at the first need or call for a shared server.
//! If no owner answers, it starts one, detached, as `tx --tx-internal-mcp-owner
//! <tx_home>` with stdout piped (`CLOEXEC`). The owner writes one ready byte to
//! stdout once its socket is listening and 0600, or exits (giving EOF) if
//! another owner holds the lock. The client polls that pipe until the ready
//! byte, EOF, or the deadline, closes it, and connects at once; rounds without
//! a fresh spawn wait with short growing pauses (5 ms doubling up to 100 ms)
//! until the server's startup timeout. A reader thread hands whole frames to
//! the runtime, which decodes them on its owner thread and wakes the engine.
//! When the owner cannot be reached at all, `SharingUnavailable` lets the
//! runtime run that server in its own engine.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const child_wait = @import("../shared/child_wait.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const process_group = @import("../shared/process_group.zig");
const net_connect = @import("../shared/net_connect.zig");
const poll_once = @import("../shared/poll_once.zig");
const self_exe = @import("../shared/self_exe.zig");
const owner = @import("owner.zig");
const owner_test_controls = @import("owner_test_controls.zig");
const wire = @import("owner_wire.zig");

const Allocator = std.mem.Allocator;

/// The longest socket path a Unix address takes on macOS.
pub const max_socket_path = 103;
/// Initial pause between reconnect probes without a fresh owner ready pipe.
pub const initial_retry_ms: u64 = 5;
/// Maximum pause between reconnect probes without a fresh owner ready pipe.
pub const max_retry_ms: u64 = 100;
/// An owner is started at most this often while a session waits for one.
pub const spawn_retry_ms = 1000;

pub const Error = Allocator.Error || std.Io.net.UnixAddress.InitError || error{
    /// No owner answered within the server's startup timeout, the socket path
    /// is too long, or another owner holds the lock and does not serve.
    SharingUnavailable,
    /// The connection closed; the next need or call connects again.
    Closed,
};

/// How the client wakes the runtime's owner thread.
pub const Wake = struct {
    context: *anyopaque,
    wake: *const fn (context: *anyopaque) void,
};

pub const Client = struct {
    io: std.Io,
    gpa: Allocator,
    tx_home: []const u8,
    spawn_owner: bool,
    socket_path: []u8,
    wake: Wake,
    mutex: std.Io.Mutex = .init,
    write_mutex: std.Io.Mutex = .init,
    /// Whole frames, owned here until the runtime takes them.
    queue: std.ArrayList([]u8) = .empty,
    /// The bytes those frames take, for the cap below.
    queued_bytes: usize = 0,
    stream: ?std.Io.net.Stream = null,
    /// The task that reads this connection. Closing cancels it and waits:
    /// a read blocked on the socket ends with `error.Canceled`, so the
    /// descriptor is never closed under it.
    reader: ?std.Io.Future(std.Io.Cancelable!void) = null,
    closed: bool = false,
    last_spawn_ms: i64 = 0,
    /// The owners this session started that it has not reaped yet. An owner
    /// that exits while the session lives stays a zombie until someone waits
    /// for it (`RULES.md` R3.9), so each start is kept here and reaped in
    /// `reapSpawned`.
    spawned: std.ArrayList(std.c.pid_t) = .empty,
    /// The connection's entry in the process door's list, from the reader's
    /// start until `close`. A close's pass shuts the connection down, as
    /// tx's end would, so the owner drops this process's calls and stops
    /// each server only it held; a server another session holds runs on
    /// (`process_group.stopEvery`).
    connection_slot: ?process_group.Slot = null,

    pub fn init(io: std.Io, gpa: Allocator, tx_home: []const u8, spawn_owner: bool, wake: Wake) Error!Client {
        const socket_path = try std.Io.Dir.path.join(gpa, &.{ tx_home, owner.run_dir_name, owner.socket_name });
        errdefer gpa.free(socket_path);
        // A Unix address holds this many bytes; a longer path means sharing
        // cannot work here, and the session runs every server itself.
        if (socket_path.len > max_socket_path) {
            debug_trace.logf("mcp-owner", "sharing unavailable reason=socket path over {d} bytes", .{max_socket_path});
            return error.SharingUnavailable;
        }
        return .{ .io = io, .gpa = gpa, .tx_home = tx_home, .spawn_owner = spawn_owner, .socket_path = socket_path, .wake = wake };
    }

    pub fn deinit(c: *Client) void {
        c.close();
        // An owner this session started may have exited since the last check.
        c.reapSpawned();
        c.spawned.deinit(c.gpa);
        c.gpa.free(c.socket_path);
        if (c.queue.items.len != 0) {
            // The session ended with frames it had not read: a call's end or a
            // tool page is gone with them, and the next call is the one that
            // asks again.
            debug_trace.logf("mcp-owner", "owner frames dropped reason=client ended frames={d} bytes={d}", .{ c.queue.items.len, c.queued_bytes });
        }
        for (c.queue.items) |frame| c.gpa.free(frame);
        c.queue.deinit(c.gpa);
        c.queued_bytes = 0;
    }

    fn now(c: *const Client) i64 {
        if (comptime builtin.is_test) {
            if (owner_test_controls.now_ms_hook) |hook| return hook();
        }
        return std.Io.Clock.awake.now(c.io).toMilliseconds();
    }

    fn sleepBackoff(pause_ms: u64) void {
        if (comptime builtin.is_test) {
            if (owner_test_controls.sleep_ms_hook) |hook| {
                hook(pause_ms);
                return;
            }
        }
        io_mod.sleep(pause_ms * std.time.ns_per_ms);
    }

    /// Connected, or `SharingUnavailable`: connects, else starts an owner and
    /// waits on its ready pipe (or backs off from 5 ms to 100 ms when no fresh
    /// spawn ran) until the startup timeout.
    pub fn ensureReady(c: *Client, startup_timeout_ms: u32) Error!void {
        // An owner started before this point may have exited: its process is
        // reaped here, so a session that outlives many owners leaves no
        // zombies behind it.
        c.reapSpawned();
        if (c.stream != null) {
            if (!c.isClosed()) return;
            // The owner went away: this connection closes, and one attempt
            // below finds or starts the next owner.
            c.close();
        }
        const deadline = c.now() + startup_timeout_ms;
        var backoff_ms: u64 = initial_retry_ms;
        while (true) {
            // A refused or missing socket is expected here: the loop below
            // starts an owner when it may, and tries again until the deadline.
            c.connect(deadline) catch {};
            if (comptime builtin.is_test) {
                if (owner_test_controls.on_connect_attempt) |hook| hook(c.stream != null);
            }
            if (c.stream != null) return;
            var ready_pipe: ?std.Io.File = null;
            defer if (ready_pipe) |pipe| pipe.close(c.io);
            if (c.spawn_owner and c.now() - c.last_spawn_ms >= spawn_retry_ms) {
                c.last_spawn_ms = c.now();
                ready_pipe = c.spawn();
            }
            if (ready_pipe) |pipe| {
                ready_pipe = null;
                const outcome = c.waitReadyPipe(pipe, deadline);
                if (comptime builtin.is_test) {
                    if (owner_test_controls.on_ready_outcome) |hook| hook(outcome);
                }
                switch (outcome) {
                    .ready => {
                        backoff_ms = initial_retry_ms;
                        continue;
                    },
                    .eof, .timeout => {},
                }
            }
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "sharing unavailable reason=no owner within {d} ms", .{startup_timeout_ms});
                return error.SharingUnavailable;
            }
            const pause_ms: u64 = @min(backoff_ms, @as(u64, @intCast(left)));
            // Another owner may be starting or exiting under the lock without a
            // ready pipe to this session, so back off briefly before probing again.
            sleepBackoff(pause_ms);
            backoff_ms = nextRetryMs(backoff_ms);
        }
    }

    const ReadyOutcome = owner_test_controls.ReadyOutcome;

    fn nextRetryMs(current_ms: u64) u64 {
        if (current_ms == 0) return initial_retry_ms;
        return @min(current_ms *| 2, max_retry_ms);
    }

    fn waitReadyPipe(c: *Client, pipe: std.Io.File, deadline: i64) ReadyOutcome {
        var close_pipe = true;
        defer if (close_pipe) pipe.close(c.io);
        while (true) {
            const left = deadline - c.now();
            if (left <= 0) {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                return .timeout;
            }
            var fds = [_]std.posix.pollfd{.{
                .fd = pipe.handle,
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            const outcome = poll_once.pollOnce(&fds, left) catch |err| {
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=poll err={s}", .{@errorName(err)});
                return .eof;
            };
            switch (outcome) {
                .interrupted => continue,
                .timed_out => {
                    debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=timeout", .{});
                    return .timeout;
                },
                .ready => {},
            }
            if (fds[0].revents & (std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
                if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                    close_pipe = false;
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof reason=nval", .{});
                    return .eof;
                }
                var byte: [1]u8 = undefined;
                const rc = std.c.read(pipe.handle, &byte, 1);
                if (rc == 1) {
                    debug_trace.logf("mcp-owner", "event=owner_ready byte={d}", .{byte[0]});
                    return .ready;
                }
                if (rc < 0 and std.c.errno(rc) == .INTR) continue;
                if (rc == 0) {
                    debug_trace.logf("mcp-owner", "event=owner_ready_eof", .{});
                    return .eof;
                }
                debug_trace.logf("mcp-owner", "event=owner_ready_dropped reason=read errno={d}", .{@backingInt(std.c.errno(rc))});
                return .eof;
            }
        }
    }

    /// Starts an owner, detached, with its stdout piped for the ready signal
    /// and nothing on this session's terminal. Returns the CLOEXEC read end.
    fn spawn(c: *Client) ?std.Io.File {
        if (comptime builtin.is_test) {
            if (owner_test_controls.spawn_hook) |hook| {
                var fds: [2]std.c.fd_t = undefined;
                if (std.c.pipe(&fds) != 0) return null;
                // Best effort: the ready pipe is closed right after `waitReadyPipe` returns.
                net_connect.setCloexec(fds[0]) catch {};
                // Best effort: the test owner closes its write end once done.
                net_connect.setCloexec(fds[1]) catch {};
                if (hook(c.io, c.tx_home, fds[1])) |pid| {
                    c.spawned.append(c.gpa, pid) catch |err| {
                        debug_trace.logf("mcp-owner", "owner pid not kept reason={s} pid={d}", .{ @errorName(err), pid });
                    };
                }
                return .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
            }
        }
        const exe = self_exe.pathForPeerReexec(c.gpa) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started reason=self path err={s}", .{@errorName(err)});
            return null;
        };
        defer c.gpa.free(exe);
        var argv = [_][]const u8{ exe, owner.mode, c.tx_home };
        // The owner serves every session on the profile, so it outlives this
        // one; it still starts through the process door, which holds from a
        // close's save.
        const child = process_group.spawnOutliving(c.io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .mcp_owner) catch |err| {
            debug_trace.logf("mcp-owner", "owner not started err={s}", .{@errorName(err)});
            return null;
        };
        const pid = child.id orelse {
            debug_trace.logf("mcp-owner", "owner started without a pid", .{});
            if (child.stdout) |out| out.close(c.io);
            return null;
        };
        // Kept until it exits, so a session that outlives its owner reaps it
        // rather than leaving a zombie in its process table.
        c.spawned.append(c.gpa, pid) catch |err| {
            debug_trace.logf("mcp-owner", "owner pid not kept reason={s} pid={d}", .{ @errorName(err), pid });
        };
        debug_trace.logf("mcp-owner", "owner started pid={d}", .{pid});
        if (child.stdout) |out| {
            // Best effort: the ready pipe is closed right after `waitReadyPipe` returns.
            net_connect.setCloexec(out.handle) catch {};
            return out;
        }
        return null;
    }

    /// Reaps the owners this session started that have exited, so none stays a
    /// zombie (`RULES.md` R3.9). One still running is checked again next time,
    /// and one already reaped, or that no longer waits for its parent, is
    /// dropped: either way nothing waits for it any more.
    fn reapSpawned(c: *Client) void {
        var system: child_wait.SystemWaitpid = .{};
        dropReaped(&c.spawned, &system);
    }

    /// Connects, sends hello, and checks the owner's welcome version. The
    /// welcome is read only once `poll` says the socket has bytes, each wait
    /// bounded by `deadline`: a peer that accepts the connection and never
    /// answers ends as `SharingUnavailable` instead of hanging the session.
    fn connect(c: *Client, deadline: i64) !void {
        const address = std.Io.net.UnixAddress.init(c.socket_path) catch return error.SharingUnavailable;
        // The door holds a connect from a close's save, as it holds a child's
        // start, and refuses it once tx's end began; a connection it lists
        // after the save is shut down at once
        // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        process_group.beginConnection() catch return error.SharingUnavailable;
        const stream = address.connect(c.io) catch {
            process_group.abandonConnection();
            return error.SharingUnavailable;
        };
        const slot = process_group.listConnection(stream.socket.handle) orelse {
            stream.close(c.io);
            return error.SharingUnavailable;
        };
        errdefer {
            process_group.releaseConnection(slot);
            stream.close(c.io);
        }
        var client = c;
        c.write_mutex.lockUncancelable(c.io);
        const sent = client.sendOn(stream, .{ .hello = .{ .pid = @intCast(std.c.getpid()) } });
        c.write_mutex.unlock(c.io);
        try sent;
        // The welcome names the owner, and its version must match ours.
        var header: [wire.header_bytes]u8 = undefined;
        try c.waitReadable(stream, deadline);
        readExact(c.io, stream, &header) catch return error.SharingUnavailable;
        const length = wire.readLength(&header) catch return error.SharingUnavailable;
        var buffer: [1024]u8 = undefined;
        if (length > buffer.len) return error.SharingUnavailable;
        try c.waitReadable(stream, deadline);
        readExact(c.io, stream, buffer[0..length]) catch return error.SharingUnavailable;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const message = wire.decode(arena.allocator(), buffer[0..length]) catch return error.SharingUnavailable;
        switch (message) {
            .owner => |welcome| switch (welcome) {
                .welcome => {},
                else => return error.SharingUnavailable,
            },
            .client => return error.SharingUnavailable,
        }
        c.stream = stream;
        c.closed = false;
        c.reader = c.io.concurrent(readerTask, .{ c, stream }) catch |err| {
            // A connection with no reader could only wait for frames that
            // never come: say so, and let the session run every server itself.
            debug_trace.logf("mcp-owner", "owner reader not started socket={s} err={s}", .{ c.socket_path, @errorName(err) });
            c.stream = null;
            c.closed = true;
            return error.SharingUnavailable;
        };
        c.mutex.lockUncancelable(c.io);
        c.connection_slot = slot;
        c.mutex.unlock(c.io);
        debug_trace.logf("mcp-owner", "owner connected socket={s}", .{c.socket_path});
    }

    /// Waits until the socket has bytes to read or `deadline` passes.
    fn waitReadable(c: *Client, stream: std.Io.net.Stream, deadline: i64) !void {
        while (true) {
            const left = deadline - c.now();
            if (left <= 0) return error.SharingUnavailable;
            var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            const outcome = poll_once.pollOnce(&fds, left) catch return error.SharingUnavailable;
            if (outcome == .ready) return;
        }
    }

    /// Writes one message. The caller has called `ensureReady`.
    pub fn send(c: *Client, message: wire.ClientMessage) Error!void {
        c.write_mutex.lockUncancelable(c.io);
        defer c.write_mutex.unlock(c.io);
        // A connection the reader saw end carries nothing more: saying so here
        // lets the session take the close in now, not after a write that never
        // lands.
        if (c.isClosed()) return error.Closed;
        const stream = c.stream orelse return error.Closed;
        return c.sendOn(stream, message);
    }

    fn sendOn(c: *Client, stream: std.Io.net.Stream, message: wire.ClientMessage) Error!void {
        const frame = wire.encode(c.gpa, message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return error.SharingUnavailable,
        };
        defer c.gpa.free(frame);
        var buffer: [4096]u8 = undefined;
        var writer = stream.writer(c.io, &buffer);
        writer.interface.writeAll(frame) catch {
            c.markClosed();
            return error.Closed;
        };
        writer.interface.flush() catch {
            c.markClosed();
            return error.Closed;
        };
    }

    /// The frames that arrived since the last call, owned by `out`.
    pub fn takeFrames(c: *Client, out: *std.ArrayList([]u8)) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const taken = c.queue;
        c.queue = out.*;
        out.* = taken;
        c.queued_bytes = 0;
    }

    pub fn isClosed(c: *Client) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.closed;
    }

    fn markClosed(c: *Client) void {
        c.mutex.lockUncancelable(c.io);
        c.closed = true;
        c.mutex.unlock(c.io);
        // The runtime's owner thread may be waiting on its engine: a close ends
        // the calls the owner held, so it hears now rather than at its next
        // timer.
        c.wake.wake(c.wake.context);
    }

    /// Closes the connection; the next need or call connects again.
    pub fn close(c: *Client) void {
        c.mutex.lockUncancelable(c.io);
        const stream = c.stream;
        c.stream = null;
        c.closed = true;
        const slot = c.connection_slot;
        c.connection_slot = null;
        c.mutex.unlock(c.io);
        if (c.reader) |*reader| {
            // Cancel ends a read blocked on this socket and waits for the
            // task, so the descriptor is never closed under the read.
            reader.cancel(c.io) catch {};
            c.reader = null;
        }
        // Unlisted before the descriptor closes, so no close's pass shuts
        // down a descriptor that another file took since.
        if (slot) |listed| process_group.releaseConnection(listed);
        if (stream) |open| open.close(c.io);
    }
};

/// The connection's reader, as a task, with its own copy of the stream: a read
/// blocked on the socket ends with `error.Canceled` when the client closes,
/// with no need to shut it down, and the task never reads `Client.stream`,
/// which `close` clears under the client's lock.
fn readerTask(c: *Client, stream: std.Io.net.Stream) std.Io.Cancelable!void {
    var header: [wire.header_bytes]u8 = undefined;
    while (true) {
        readExact(c.io, stream, &header) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return c.markClosed(),
        };
        const length = wire.readLength(&header) catch return c.markClosed();
        const payload = c.gpa.alloc(u8, length) catch return c.markClosed();
        readExact(c.io, stream, payload) catch |err| {
            c.gpa.free(payload);
            if (err == error.Canceled) return error.Canceled;
            return c.markClosed();
        };
        c.mutex.lockUncancelable(c.io);
        // Past the cap the session is not taking what the owner sends, so it
        // stops sharing: closing ends its calls the way an owner that went
        // away does, and the next need starts an owner or runs the server here.
        if (c.queued_bytes + payload.len > max_queue_bytes) {
            const queued = c.queued_bytes;
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue over its cap bytes={d} queued={d}", .{ length, queued });
            return c.markClosed();
        }
        c.queue.append(c.gpa, payload) catch |err| {
            c.mutex.unlock(c.io);
            c.gpa.free(payload);
            // What this frame carried (a call's end, a tool page) is gone with
            // it, and the session hears nothing more for it.
            debug_trace.logf("mcp-owner", "owner frame dropped reason=queue append bytes={d} err={s}", .{ length, @errorName(err) });
            return c.markClosed();
        };
        c.queued_bytes += payload.len;
        c.mutex.unlock(c.io);
        c.wake.wake(c.wake.context);
    }
}

fn readExact(io: std.Io, stream: std.Io.net.Stream, buffer: []u8) !void {
    var read: usize = 0;
    while (read < buffer.len) {
        var data = [_][]u8{buffer[read..]};
        const result = try stream.readWithControl(io, &data, &.{});
        if (result.data_len == 0) return error.Closed;
        read += result.data_len;
    }
}

/// Drops from `spawned` each owner that is no longer running: one the wait
/// reaped, or one that no longer waits for this process. An interrupted wait
/// is asked again (`child_wait.pollExit`), so a running owner stays.
/// `waiter.waitpid` makes one non-blocking call; tests pass a fake.
fn dropReaped(spawned: *std.ArrayList(std.c.pid_t), waiter: anytype) void {
    var i: usize = 0;
    while (i < spawned.items.len) {
        var status: c_int = undefined;
        switch (child_wait.pollExit(spawned.items[i], &status, waiter)) {
            .still_running => i += 1,
            .exited, .failed => _ = spawned.swapRemove(i),
        }
    }
}

/// The most a session queues from the owner: two frames of the largest size
/// the owner can send, as the owner's own per-connection queue holds. Past it
/// the session stops sharing and runs every server itself, so one that stops
/// taking frames (in a permission question, say) is not grown without end.
const max_queue_bytes = 2 * wire.max_frame_bytes;
