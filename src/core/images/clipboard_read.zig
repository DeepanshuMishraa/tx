//! Reads a clipboard image off the input loop, for `/paste` and Ctrl+V.
//!
//! osascript can take seconds to export a large image, so `start` returns at
//! once and an `std.Io` task runs the export. The export stops at `timeout`,
//! or when shutdown sets the cancel flag, which kills osascript within one
//! poll (`image_attachments.loadClipboardImageAttachment`). The loop takes
//! the finished read in its fact collection with `take` and attaches the
//! image to the agent that asked (`image_commands.zig`). A read that finds
//! no image ends as its `NoImage` says: `/paste` shows a notice, and Ctrl+V
//! pastes the clipboard text instead. One read runs at a time: `start`
//! refuses a second until the first is taken.
//!
//! `tests/tla/clipboard_read/ClipboardRead.tla` models the read, and
//! `tests/tla/drivers/clipboard_read/driver.ts` checks the built fx against it.

const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("image_attachments.zig");
const io_mod = @import("../shared/io.zig");

const Allocator = std.mem.Allocator;
const CaptureBudget = image_attachments.CaptureBudget;
const ClipboardImageAttachment = image_attachments.ClipboardImageAttachment;

/// How long osascript may run before the read stops it.
pub const default_timeout: std.Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(5) };

/// How a read ended.
pub const Outcome = union(enum) {
    image: ClipboardImageAttachment,
    no_image,
    timed_out,
    /// Any other failure, `error.Cancelled` at shutdown included.
    failed: anyerror,

    pub fn deinit(self: *Outcome, alloc: Allocator) void {
        switch (self.*) {
            .image => |*loaded| loaded.deinit(alloc),
            .no_image, .timed_out, .failed => {},
        }
        self.* = undefined;
    }

    fn of(result: anyerror!ClipboardImageAttachment) Outcome {
        const loaded = result catch |err| return switch (err) {
            error.NoClipboardImage => .no_image,
            error.TimedOut => .timed_out,
            else => .{ .failed = err },
        };
        return .{ .image = loaded };
    }
};

/// What the loop does when a read finds no image: `/paste` and an empty
/// paste show a notice, and Ctrl+V pastes the clipboard text.
pub const NoImage = enum { notice, paste_text };

/// A read the loop took. `requester` is the agent that asked, compared by
/// address only and never read, or null once that agent has closed
/// (`Runtime.forget`). `on_no_image` is what the read was started with. The
/// caller owns `outcome`.
pub const Finished = struct {
    requester: ?*const anyopaque,
    on_no_image: NoImage,
    outcome: Outcome,
};

/// Exports the clipboard image within a budget. `supported` is false where
/// fx cannot read clipboard images, which makes `start` a silent no-op.
pub const Loader = struct {
    ctx: ?*anyopaque = null,
    load: *const fn (?*anyopaque, Allocator, CaptureBudget) anyerror!ClipboardImageAttachment,
    supported: bool = true,
};

/// osascript on macOS. Over SSH the caller asks the terminal for the image
/// instead and never starts this read (`image_commands.ctrlVAsksTerminalForImage`).
pub const system_loader: Loader = .{
    .load = loadSystemClipboard,
    .supported = builtin.target.os.tag == .macos,
};

fn loadSystemClipboard(_: ?*anyopaque, alloc: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
    return image_attachments.loadClipboardImageAttachment(alloc, budget);
}

pub const Start = enum { started, busy, unsupported };

const Phase = enum { idle, reading, done };

/// One per app, on the loop thread. The read's task writes only `phase`
/// and `outcome`, under `mutex`, and reads `cancel`.
pub const Runtime = struct {
    loader: Loader = system_loader,
    timeout: std.Io.Clock.Duration = default_timeout,
    mutex: std.Io.Mutex = .init,
    phase: Phase = .idle,
    /// Signaled under `mutex` when the read's task finishes (`waitFinished`).
    finished: std.Io.Condition = .init,
    outcome: ?Outcome = null,
    cancel: std.atomic.Value(bool) = .init(false),
    /// The running read's task, which `take` and `deinit` await. Loop
    /// thread only.
    task: ?std.Io.Future(void) = null,
    requester: ?*const anyopaque = null,
    /// Loop thread only.
    on_no_image: NoImage = .notice,
    /// Tests only: the next task fails to start with this error.
    test_spawn_error: if (builtin.is_test) ?anyerror else void = if (builtin.is_test) null else {},

    /// Starts a read for `requester` and returns at once. `.busy` while a
    /// read is running or waiting to be taken.
    pub fn start(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage) !Start {
        if (comptime builtin.single_threaded) return .unsupported;
        if (!self.loader.supported) return .unsupported;
        return self.startWithin(alloc, requester, on_no_image, .{
            .deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), self.timeout),
        });
    }

    /// `start` with the budget's deadline and test hook given; the runtime
    /// adds its cancel flag.
    fn startWithin(self: *Runtime, alloc: Allocator, requester: *const anyopaque, on_no_image: NoImage, budget: CaptureBudget) !Start {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .idle) {
            self.mutex.unlock(io);
            debug_trace.logf("images", "event=clipboard_read_busy", .{});
            return .busy;
        }
        self.phase = .reading;
        self.mutex.unlock(io);

        var within = budget;
        within.cancel_flag = &self.cancel;
        self.task = self.startTask(alloc, within) catch |err| {
            self.mutex.lockUncancelable(io);
            self.phase = .idle;
            self.mutex.unlock(io);
            debug_trace.logf("images", "event=clipboard_read_spawn_failed err={s}", .{@errorName(err)});
            return err;
        };
        self.requester = requester;
        self.on_no_image = on_no_image;
        debug_trace.logf("images", "event=clipboard_read_started on_no_image={s}", .{@tagName(on_no_image)});
        return .started;
    }

    /// The export blocks on osascript, so it must run beside the loop, never
    /// inline: `concurrent`, not `async`.
    fn startTask(self: *Runtime, alloc: Allocator, budget: CaptureBudget) !std.Io.Future(void) {
        if (comptime builtin.is_test) {
            if (self.test_spawn_error) |err| return err;
        }
        return io_mod.getIo().concurrent(run, .{ self, alloc, budget });
    }

    fn run(self: *Runtime, alloc: Allocator, budget: CaptureBudget) void {
        const outcome = Outcome.of(self.loader.load(self.loader.ctx, alloc, budget));
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.outcome = outcome;
        self.phase = .done;
        self.finished.broadcast(io);
    }

    /// The finished read, once; null while one runs or none was started.
    pub fn take(self: *Runtime) ?Finished {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.phase != .done) {
            self.mutex.unlock(io);
            return null;
        }
        const outcome = self.outcome.?;
        self.outcome = null;
        self.phase = .idle;
        self.mutex.unlock(io);
        // The task stored its outcome last, so it is returning.
        if (self.task) |*task| task.await(io);
        self.task = null;
        const requester = self.requester;
        self.requester = null;
        const on_no_image = self.on_no_image;
        self.on_no_image = .notice;
        debug_trace.logf("images", "event=clipboard_read_taken outcome={s} requester={s} on_no_image={s}", .{
            @tagName(outcome),
            if (requester == null) "closed" else "open",
            @tagName(on_no_image),
        });
        return .{ .requester = requester, .on_no_image = on_no_image, .outcome = outcome };
    }

    /// `agent` is closing: a read it started finishes without it, so a new
    /// agent at the same address never takes its image.
    pub fn forget(self: *Runtime, agent: *const anyopaque) void {
        if (self.requester != agent) return;
        self.requester = null;
        debug_trace.logf("images", "event=clipboard_read_requester_closed", .{});
    }

    /// Stops a read in flight and awaits its task, which kills osascript at
    /// its next poll, so shutdown never waits out the deadline
    /// (`ClipboardRead.tla` ShutdownNeverWaitsForDeadline). A finished read
    /// nobody took is freed and logged as dropped.
    pub fn deinit(self: *Runtime, alloc: Allocator) void {
        self.cancel.store(true, .seq_cst);
        if (self.task) |*task| task.await(io_mod.getIo());
        if (self.outcome) |*outcome| {
            debug_trace.logf("images", "event=clipboard_read_dropped reason=shutdown outcome={s}", .{switch (outcome.*) {
                .failed => |err| @errorName(err),
                else => @tagName(outcome.*),
            }});
            outcome.deinit(alloc);
        }
        const loader = self.loader;
        const timeout = self.timeout;
        self.* = .{ .loader = loader, .timeout = timeout };
    }
};

// Tests. The loaders below stand in for osascript: no test reads the real
// clipboard.

/// Blocks until released or cancelled, then ends as `verdict` says.
const ScriptedLoader = struct {
    entered: std.atomic.Value(u32) = .init(0),
    /// Set as the read first enters the loader (`waitEntered`).
    entered_once: std.Io.Event = .unset,
    release: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(u32) = .init(0),
    verdict: std.atomic.Value(u8) = .init(@backingInt(Verdict.no_image)),
    /// Bounds a test that forgets to release the loader.
    max_wait_ms: u32 = 10_000,

    const Verdict = enum(u8) { no_image, timed_out, failed };

    fn loader(self: *ScriptedLoader) Loader {
        return .{ .ctx = self, .load = load };
    }

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *ScriptedLoader = @ptrCast(@alignCast(ctx.?));
        _ = self.entered.fetchAdd(1, .seq_cst);
        self.entered_once.set(io_mod.getIo());
        var waited_ms: u32 = 0;
        while (!self.release.load(.seq_cst)) : (waited_ms += 1) {
            budget.check() catch |err| {
                if (err == error.Cancelled) _ = self.cancelled.fetchAdd(1, .seq_cst);
                return err;
            };
            if (waited_ms >= self.max_wait_ms) return error.TestLoaderNotReleased;
            io_mod.sleep(std.time.ns_per_ms);
        }
        self.release.store(false, .seq_cst);
        return switch (@as(Verdict, @fromBackingInt(self.verdict.load(.seq_cst)))) {
            .no_image => error.NoClipboardImage,
            .timed_out => error.TimedOut,
            .failed => error.TestLoaderFailed,
        };
    }
};

/// A clock the test moves: each budget check is one tick, and the deadline
/// passes at `deadline_tick`.
const TickClock = struct {
    ticks: std.atomic.Value(u32) = .init(0),
    deadline_tick: u32,

    fn check(ctx: *anyopaque) anyerror!void {
        const self: *TickClock = @ptrCast(@alignCast(ctx));
        const tick = self.ticks.fetchAdd(1, .seq_cst) + 1;
        if (tick >= self.deadline_tick) return error.TimedOut;
    }
};

/// Finishes after a random short delay, so the task stores its outcome at
/// different moments relative to the loop's take and shutdown.
const JitterLoader = struct {
    prng: std.Random.DefaultPrng,
    mutex: std.Io.Mutex = .init,

    fn load(ctx: ?*anyopaque, _: Allocator, budget: CaptureBudget) anyerror!ClipboardImageAttachment {
        const self: *JitterLoader = @ptrCast(@alignCast(ctx.?));
        self.mutex.lockUncancelable(std.testing.io);
        const delay_us = self.prng.random().uintLessThan(u64, 300);
        self.mutex.unlock(std.testing.io);
        io_mod.sleep(delay_us * std.time.ns_per_us);
        try budget.check();
        return error.NoClipboardImage;
    }
};
