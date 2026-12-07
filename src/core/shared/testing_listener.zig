//! Accepting on a test server's listener so its thread can always be stopped.

const std = @import("std");
const io_mod = @import("io.zig");
const net_connect = @import("net_connect.zig");

const posix = std.posix;
const Threaded = std.Io.Threaded;
const log = std.log.scoped(.testing_listener);

/// How long one wait for a connection lasts before the stop flag is read
/// again.
const stop_check_ms = 10;

pub const AcceptError = posix.PollError || std.Io.net.Server.AcceptError;

/// Accepts the next connection on `server`, or returns null once `stopping`
/// is set. A test server's thread uses this in place of a blocking `accept`,
/// so the test can stop the thread whether or not a client ever connects.
/// Nothing wakes a blocked `accept` on every platform: `shutdown` on a
/// listening socket wakes it on Linux but fails with `ENOTCONN` on macOS, and
/// a connection opened only to wake it can fail like any other. The caller
/// owns the returned stream.
///
/// A connection that `poll` reports and `accept` then does not find is
/// logged as an error, which fails the running test with the port, the poll
/// result and the accept error, and the loop goes back to waiting, so the
/// stop is still read. With one thread accepting on a listener nothing else
/// takes its connections, so the report names a cause to look into instead
/// of a hang.
pub fn acceptUnlessStopping(
    server: *std.Io.net.Server,
    io: std.Io,
    stopping: *const std.atomic.Value(bool),
) AcceptError!?std.Io.net.Stream {
    return acceptUntilStop(server, io, stopping, .report);
}

/// What a waiting thread does with a connection that `poll` reported and
/// `accept` did not find: report it, or, in a test whose threads take
/// connections from each other on purpose, only wait again.
const OnGone = enum { report, wait };

fn acceptUntilStop(
    server: *std.Io.net.Server,
    io: std.Io,
    stopping: *const std.atomic.Value(bool),
    on_gone: OnGone,
) AcceptError!?std.Io.net.Stream {
    var fds = [_]posix.pollfd{.{
        .fd = server.socket.handle,
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    while (!stopping.load(.seq_cst)) {
        fds[0].revents = 0;
        if (try posix.poll(&fds, stop_check_ms) == 0) continue;
        switch (try acceptWaiting(server, io)) {
            .stream => |stream| return stream,
            .gone => |errno| if (on_gone == .report) {
                reportGone(server.socket.address.getPort(), fds[0].revents, errno);
            },
        }
    }
    return null;
}

/// Room for the longest report `goneMessage` writes.
const gone_message_max = 160;

/// Logs a connection that `poll` reported and `accept` did not find. An
/// error logged during a test fails that test, with this text in its output.
fn reportGone(port: u16, revents: i16, errno: posix.E) void {
    var buffer: [gone_message_max]u8 = undefined;
    const text = goneMessage(&buffer, port, revents, errno) catch "poll reported a connection, but accept found none";
    log.err("{s}", .{text});
}

fn goneMessage(buffer: []u8, port: u16, revents: i16, errno: posix.E) error{NoSpaceLeft}![]const u8 {
    return std.mem.print(buffer, "poll reported a connection on port {d} (revents 0x{x}), but accept found none ({s})", .{
        port,
        @as(u16, @bitCast(revents)),
        @tagName(errno),
    });
}

/// What `acceptWaiting` found: the connection, or the accept error that
/// says it is gone.
const Waiting = union(enum) {
    stream: std.Io.net.Stream,
    gone: posix.E,
};

/// Accepts the connection that `poll` found waiting on `server`, or reports
/// it gone with the accept error, as when another thread took it first. A blocking
/// `accept` would wait for the next connection instead, and a thread waiting
/// there never reads its stop flag. This leaves the listener non-blocking,
/// so accept on it only through this function from then on:
/// the standard `accept` treats a listener with nothing to accept as a bug.
/// Like a stream the standard `accept` returns, the stream blocks and is
/// closed on exec from the moment it exists, through `accept4` where std
/// uses it. macOS has no `accept4` and gives the stream the listener's
/// non-blocking flag, so there both are set after the accept, as std does.
/// The caller owns the returned stream.
fn acceptWaiting(server: *std.Io.net.Server, io: std.Io) AcceptError!Waiting {
    const listener = server.socket.handle;
    try net_connect.setNonblocking(listener);
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    const fd: posix.fd_t = while (true) {
        const rc = if (Threaded.socket_flags_unsupported)
            posix.system.accept(listener, &storage.any, &length)
        else
            posix.system.accept4(listener, &storage.any, &length, posix.SOCK.CLOEXEC);
        switch (posix.errno(rc)) {
            .SUCCESS => break @intCast(rc),
            .INTR => continue,
            .AGAIN, .CONNABORTED => |errno| return .{ .gone = errno },
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            else => |err| return posix.unexpectedErrno(err),
        }
    };
    const stream: std.Io.net.Stream = .{ .socket = .{
        .handle = fd,
        .address = Threaded.addressFromPosix(&storage),
    } };
    if (Threaded.socket_flags_unsupported) {
        errdefer stream.close(io);
        try net_connect.setCloexec(fd);
        try net_connect.setBlocking(fd);
    }
    return .{ .stream = stream };
}

/// Waits up to `limit_ms` for `flag` to be set and returns whether it was.
pub fn waitFor(flag: *const std.atomic.Value(bool), limit_ms: u32) bool {
    const io = io_mod.getIo();
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    while (!flag.load(.seq_cst)) {
        const waited = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake));
        if (waited.raw.toMilliseconds() >= limit_ms) return false;
        io_mod.sleep(std.time.ns_per_ms);
    }
    return true;
}

/// A test server's thread and what it shares with the test that stops it.
/// The thread accepts through `accept`, closes what it accepted through
/// `close`, and sets `done` as it returns.
pub const ServerThread = struct {
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    /// Guards `connection` and `shut_down`.
    mutex: std.Io.Mutex = .init,
    /// The connection the thread is serving.
    connection: ?std.Io.net.Stream = null,
    /// Set once a stop ran out of time, so that a connection the thread
    /// accepts after that is shut down too.
    shut_down: bool = false,

    /// Accepts through `acceptUnlessStopping` and records the connection.
    pub fn accept(
        self: *ServerThread,
        server: *std.Io.net.Server,
        io: std.Io,
    ) AcceptError!?std.Io.net.Stream {
        const stream = (try acceptUnlessStopping(server, io, &self.stopping)) orelse return null;
        const lock_io = io_mod.getIo();
        self.mutex.lockUncancelable(lock_io);
        defer self.mutex.unlock(lock_io);
        self.connection = stream;
        if (self.shut_down) stream.shutdown(lock_io, .both) catch {};
        return stream;
    }

    /// Forgets the connection that `accept` returned, then closes it. A stop
    /// shuts the connection down only while it holds the same lock, so it
    /// never reaches a closed descriptor or one the system has given out
    /// again.
    pub fn close(self: *ServerThread, io: std.Io, stream: std.Io.net.Stream) void {
        const lock_io = io_mod.getIo();
        self.mutex.lockUncancelable(lock_io);
        self.connection = null;
        self.mutex.unlock(lock_io);
        stream.close(io);
    }

    /// Sets the stop flag, then joins the thread through `join`.
    pub fn stop(
        self: *ServerThread,
        server: *std.Io.net.Server,
        limit_ms: u32,
    ) error{TestThreadStillWaiting}!void {
        self.stopping.store(true, .seq_cst);
        return self.join(server, limit_ms);
    }

    /// Joins the thread, and fails instead of hanging when it is still
    /// running after `limit_ms`. In that case it first wakes the thread: it
    /// shuts down the connection the thread is serving, which ends a read or
    /// write on it, and connects once to `server`, which ends a wait in
    /// `accept`. Then it joins the thread and returns
    /// `error.TestThreadStillWaiting`. A thread blocked on anything else
    /// still holds up the join.
    pub fn join(
        self: *ServerThread,
        server: *std.Io.net.Server,
        limit_ms: u32,
    ) error{TestThreadStillWaiting}!void {
        const thread = self.thread orelse return;
        self.thread = null;
        if (waitFor(&self.done, limit_ms)) {
            thread.join();
            return;
        }
        self.shutDown();
        connectOnce(server) catch {};
        thread.join();
        return error.TestThreadStillWaiting;
    }

    fn shutDown(self: *ServerThread) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.shut_down = true;
        if (self.connection) |stream| stream.shutdown(io, .both) catch {};
    }
};

fn connectOnce(server: *std.Io.net.Server) !void {
    var backend: std.Io.Threaded = .init_single_threaded;
    const zio = backend.io();
    const stream = try std.Io.net.IpAddress.connect(&server.socket.address, zio, .{ .mode = .stream });
    stream.close(zio);
}
