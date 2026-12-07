//! Reads the client's input in a task of its own while the reader's thread
//! waits inside a request, such as for the model catalog's load. Nothing else
//! reads the input then, so without it EOF and a cancel would wait for the
//! load (RULES R2.4, R2.5). The end of the input, or a cancel of the waiting
//! request, sets the wait's cancel flag. Every byte it reads stays in the
//! reader's buffer, and the reader handles each line after the wait, in
//! order, as if it had read it itself (`tests/tla/acp_eof/CatalogWait.tla`).

const std = @import("std");
const builtin = @import("builtin");
const jsonrpc = @import("jsonrpc.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const io_mod = @import("../core/shared/io.zig");

const Allocator = std.mem.Allocator;

pub const Watch = struct {
    alloc: Allocator,
    /// Null when nothing reads the client's input, as outside the read loop.
    /// While the task runs, only the task touches it.
    reader: ?*jsonrpc.Reader,
    /// The request that waits. A `$/cancel_request` for it ends the wait, and
    /// so does a `session/cancel` of the session a `session/load` or
    /// `session/resume` opens or a `session/prompt` runs in.
    request: ?*const jsonrpc.Message,
    /// The wait's cancel flag.
    cancelled: std.atomic.Value(bool) = .init(false),
    /// The task that runs `run`, from `start` until `stop` awaits it.
    task: ?std.Io.Future(void) = null,
    /// `stop` writes to it to wake the task.
    stop_pipe: [2]std.posix.fd_t = .{ -1, -1 },

    /// Starts the task. The watch must stay where it is until `stop`. After
    /// the end of the input it only sets the flag. A reader that reads
    /// through a callback, such as libfx's, has no file to wait on, and an Io
    /// that cannot run the task beside this thread starts nothing, so their
    /// wait goes on as before.
    pub fn start(self: *Watch) void {
        const reader = self.reader orelse return;
        if (reader.ended) {
            self.cancelled.store(true, .seq_cst);
            return;
        }
        if (comptime builtin.single_threaded) return;
        if (reader.fd == null) return;
        self.stop_pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            return;
        };
        self.task = std.Io.concurrent(io_mod.getIo(), run, .{self}) catch |err| {
            debug_trace.logf("acp", "input watch not started err={s}", .{@errorName(err)});
            self.closeStopPipe();
            return;
        };
    }

    /// Ends the task and gives the reader back to the reader's thread.
    pub fn stop(self: *Watch) void {
        const task = if (self.task) |*task| task else return;
        const byte = [1]u8{0};
        _ = std.c.write(self.stop_pipe[1], &byte, 1);
        task.await(io_mod.getIo());
        self.task = null;
        self.closeStopPipe();
    }

    fn closeStopPipe(self: *Watch) void {
        _ = std.c.close(self.stop_pipe[0]);
        _ = std.c.close(self.stop_pipe[1]);
        self.stop_pipe = .{ -1, -1 };
    }

    /// Reads until the input ends, a line cancels the request, the read ahead
    /// holds its limit (`Reader.read_ahead_limit`), or `stop` wakes it. It checks the lines already in the buffer
    /// first: the client can send a cancel together with its request.
    fn run(self: *Watch) void {
        const reader = self.reader.?;
        // How much of `reader.unread()` was checked for cancels.
        var checked: usize = 0;
        while (true) {
            const rest = reader.unread()[checked..];
            var lines = rest;
            while (std.mem.findScalar(u8, lines, '\n')) |end| {
                if (cancels(self.alloc, lines[0..end], self.request)) {
                    debug_trace.logf("acp", "input watch: the waiting request was cancelled", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                }
                lines = lines[end + 1 ..];
            }
            checked += rest.len - lines.len;

            var fds = [_]std.posix.pollfd{
                .{ .fd = reader.fd.?, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.stop_pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = std.posix.poll(&fds, -1) catch |err| {
                debug_trace.logf("acp", "input watch stopped err={s}", .{@errorName(err)});
                return;
            };
            if (fds[1].revents != 0) return;
            if (fds[0].revents == 0) continue;
            // macOS does not poll some devices. A read there could block
            // past `stop`, so the reader reads after the wait, as without the
            // watch.
            if (fds[0].revents & std.posix.POLL.NVAL != 0) {
                debug_trace.logf("acp", "input watch stopped: the input cannot be polled", .{});
                return;
            }
            switch (reader.readAhead(self.alloc)) {
                .read => {},
                .ended => {
                    debug_trace.logf("acp", "input watch: the input ended", .{});
                    self.cancelled.store(true, .seq_cst);
                    return;
                },
                // The read ahead holds its limit, one frame's, or memory ran
                // out. The reader takes the rest itself after the wait, which
                // then goes on until the load ends.
                .full => {
                    debug_trace.logf("acp", "input watch stopped: the read ahead is full bytes={d}", .{reader.unread().len});
                    return;
                },
            }
        }
    }
};

/// Whether `line`, a message from the client, cancels `request`. The line is
/// read as the reader reads it (`jsonrpc.parseMessage`), so a frame the reader
/// refuses, such as one nested deeper than `jsonrpc.max_value_depth`, ends
/// nothing here either.
fn cancels(alloc: Allocator, line: []const u8, request: ?*const jsonrpc.Message) bool {
    const waiting = request orelse return false;
    // Most lines are not cancels; only these are parsed.
    if (std.mem.find(u8, line, "cancel") == null) return false;
    var message = jsonrpc.parseMessage(alloc, line) catch return false;
    defer jsonrpc.freeMessage(alloc, &message);
    // A cancel is a notification.
    if (message.id != null) return false;
    const raw = message.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const params = parsed.value.object;
    if (std.mem.eql(u8, message.method, "$/cancel_request")) {
        const named = jsonrpc.RequestId.fromJson(params.get("requestId") orelse return false) orelse return false;
        const id = waiting.id orelse return false;
        return id.eql(named);
    }
    if (std.mem.eql(u8, message.method, "session/cancel")) {
        const named = params.get("sessionId") orelse return false;
        if (named != .string) return false;
        return waitsInSession(alloc, waiting, named.string);
    }
    return false;
}

/// Whether `request` is a `session/load` or `session/resume` of
/// `session_id`, or a `session/prompt` to it, such as the first prompt that
/// waits for the catalog (`catalog_update.beforePrompt`): a `session/cancel`
/// of the session cancels the prompt.
fn waitsInSession(alloc: Allocator, request: *const jsonrpc.Message, session_id: []const u8) bool {
    const methods = [_][]const u8{ "session/load", "session/resume", "session/prompt" };
    for (methods) |method| {
        if (std.mem.eql(u8, request.method, method)) break;
    } else return false;
    const raw = request.params_raw orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    if (parsed.value != .object) return false;
    const opened = parsed.value.object.get("sessionId") orelse return false;
    return opened == .string and std.mem.eql(u8, opened.string, session_id);
}

/// A reader over a pipe, as the read loop's is over stdin.
const PipeInput = struct {
    fds: [2]std.posix.fd_t,
    reader: jsonrpc.Reader,
    /// Counted in the watch's task.
    reads: std.atomic.Value(usize) = .init(0),
    /// When set, each read waits for `release` first, so a test can catch
    /// the watch inside a read.
    hold: bool = false,
    in_read: std.atomic.Value(bool) = .init(false),
    release: std.atomic.Value(bool) = .init(false),

    fn init(self: *PipeInput) !void {
        self.* = .{ .fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true }), .reader = undefined };
        self.reader = jsonrpc.Reader.initCallback(self, read);
        self.reader.fd = self.fds[0];
    }

    fn deinit(self: *PipeInput) void {
        self.reader.deinit();
        _ = std.c.close(self.fds[0]);
        if (self.fds[1] >= 0) _ = std.c.close(self.fds[1]);
    }

    fn read(raw: ?*anyopaque, destination: []u8) usize {
        const self: *PipeInput = @ptrCast(@alignCast(raw.?));
        if (self.hold) {
            self.in_read.store(true, .seq_cst);
            // A read the test never releases ends the input, so the test
            // fails rather than hangs.
            awaitFlag(&self.release) catch {
                self.in_read.store(false, .seq_cst);
                return 0;
            };
        }
        const count = std.posix.read(self.fds[0], destination) catch 0;
        _ = self.reads.fetchAdd(1, .seq_cst);
        self.in_read.store(false, .seq_cst);
        return count;
    }

    /// Waits, up to 10 s of real time, until `flag` is set.
    fn awaitFlag(flag: *const std.atomic.Value(bool)) !void {
        const deadline_ms = io_mod.milliTimestamp() + 10_000;
        while (!flag.load(.seq_cst)) {
            if (io_mod.milliTimestamp() > deadline_ms) return error.TestFlagNotSet;
            // A failed yield only spins once more.
            std.Thread.yield() catch {};
        }
    }

    fn end(self: *PipeInput) void {
        _ = std.c.close(self.fds[1]);
        self.fds[1] = -1;
    }
};

/// From `install` until `deinit`, `io_mod.getIo()` counts the tasks it is
/// asked to start with `concurrent` and the futures it awaits. With
/// `.refuse = true` it starts none: `concurrent` fails with
/// `error.ConcurrencyUnavailable`, as on an Io that cannot run a task beside
/// its caller.
const CountingIo = struct {
    previous: ?std.Io,

    var vtable: std.Io.VTable = undefined;
    var base: std.Io = undefined;
    var refuse: bool = false;
    var asked: std.atomic.Value(u32) = .init(0);

    fn deinit(self: *CountingIo) void {
        io_mod.restoreIoForTest(self.previous);
    }

    fn concurrent(
        userdata: ?*anyopaque,
        result_len: usize,
        result_alignment: std.mem.Alignment,
        context: []const u8,
        context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void,
    ) std.Io.ConcurrentError!*std.Io.AnyFuture {
        _ = asked.fetchAdd(1, .seq_cst);
        if (refuse) return error.ConcurrencyUnavailable;
        return base.vtable.concurrent(userdata, result_len, result_alignment, context, context_alignment, start);
    }
};
