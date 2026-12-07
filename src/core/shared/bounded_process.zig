//! Runs one child process with a deadline, an optional cancel flag, and capped
//! output. The caller reads the finished output and maps errors to its own
//! messages. A cancelled or timed-out run whose output arrives late frees it
//! here, so no output outlives the run.

const std = @import("std");
const process_group = @import("process_group.zig");
const select_watch = @import("select_watch.zig");

pub const Options = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    /// Replaces the whole child environment when set.
    environ_map: ?*const std.process.Environ.Map = null,
    stdout_limit: usize,
    stderr_limit: usize,
    timeout_ms: u64,
    /// When set and true, the run is stopped. A null flag means the run cannot be cancelled.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Overwrite the stdout of an abandoned run before it is freed, for a
    /// process whose output is a secret.
    scrub_abandoned_stdout: bool = false,
    /// Runs the child. Callers leave the default; the tests replace it to
    /// choose when a run's output arrives.
    run_child: *const fn (alloc: std.mem.Allocator, io: std.Io, options: *const Options) std.process.RunError!std.process.RunResult = runChild,
};

pub const Outcome = union(enum) {
    /// The caller owns the output and frees it.
    finished: std.process.RunError!std.process.RunResult,
    cancelled,
    unavailable: std.Io.ConcurrentError,
};

/// Runs the command and waits for it. Returns `.cancelled` after the flag is
/// set, which stops the child too.
pub fn run(alloc: std.mem.Allocator, io: std.Io, options: Options) Outcome {
    const flag = options.cancel orelse return .{ .finished = dispatchChild(alloc, io, &options) };
    return runCancellable(alloc, io, &options, flag);
}

const CancelCondition = struct {
    flag: *const std.atomic.Value(bool),

    pub fn cancelled(condition: CancelCondition) bool {
        return condition.flag.load(.acquire);
    }

    pub fn expired(_: CancelCondition, _: std.Io) bool {
        return false;
    }
};

const CancelWatch = select_watch.Watch(CancelCondition);

const RunEvent = union(enum) {
    process: std.process.RunError!std.process.RunResult,
    watch: std.Io.Cancelable!select_watch.Outcome,
};

fn runCancellable(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
    flag: *const std.atomic.Value(bool),
) Outcome {
    var watch: CancelWatch = .{};
    var select_buffer: [2]RunEvent = undefined;
    var select: std.Io.Select(RunEvent) = .init(io, &select_buffer);
    select.concurrent(.watch, CancelWatch.run, .{
        &watch,
        select.io,
        CancelCondition{ .flag = flag },
    }) catch |err| return .{ .unavailable = err };
    select.concurrent(.process, dispatchChild, .{ alloc, io, options }) catch |err| {
        watch.finish(&select);
        return .{ .unavailable = err };
    };
    const event = select.await() catch {
        abandonRun(alloc, options.scrub_abandoned_stdout, &select, &watch);
        return .cancelled;
    };
    switch (event) {
        .process => |result| {
            watch.finish(&select);
            return .{ .finished = result };
        },
        .watch => {
            abandonRun(alloc, options.scrub_abandoned_stdout, &select, &watch);
            return .cancelled;
        },
    }
}

fn abandonRun(
    alloc: std.mem.Allocator,
    scrub: bool,
    select: *std.Io.Select(RunEvent),
    watch: *CancelWatch,
) void {
    watch.stop(select.io);
    while (select.cancel()) |item| switch (item) {
        .process => |result| if (result) |late| {
            if (scrub) {
                zeroAndFree(alloc, late.stdout);
            } else {
                alloc.free(late.stdout);
            }
            alloc.free(late.stderr);
        } else |_| {},
        .watch => {},
    };
}

/// The same rule as `auth/secret.zig` `zeroAndFree`: an empty buffer is left
/// alone, and any other buffer is overwritten before it is released. It is
/// released with `rawFree`, not `free`: in safe builds `free` first overwrites
/// the bytes with `undefined`, which would hide the zeroing from the allocator.
fn zeroAndFree(alloc: std.mem.Allocator, buffer: []u8) void {
    if (buffer.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(buffer));
    alloc.rawFree(buffer, .@"1", @returnAddress());
}

fn dispatchChild(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) std.process.RunError!std.process.RunResult {
    return options.run_child(alloc, io, options);
}

/// The child runs in a process group of its own, so what it starts ends
/// with its run, also on a cancel or a time limit.
fn runChild(
    alloc: std.mem.Allocator,
    io: std.Io,
    options: *const Options,
) std.process.RunError!std.process.RunResult {
    return process_group.run(alloc, io, .{
        .argv = options.argv,
        .cwd = childCwd(options.cwd),
        .environ_map = options.environ_map,
        .stdout_limit = .limited(options.stdout_limit),
        .stderr_limit = .limited(options.stderr_limit),
        .timeout = .{ .duration = .{
            .raw = .fromMilliseconds(@intCast(options.timeout_ms)),
            .clock = .awake,
        } },
    });
}

fn childCwd(cwd: ?[]const u8) std.process.Child.Cwd {
    const path = cwd orelse return .inherit;
    return .{ .path = path };
}
