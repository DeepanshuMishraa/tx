//! How fx closes when SIGTERM, SIGHUP, or an outside SIGINT ends it: a
//! closed window, a logout, a reboot, or a supervisor's stop. Every host that
//! runs turns closes this way: the interactive app, `fx ask`, and `fx acp`
//! (`tests/tla/recovery/HeadlessClose.tla`, `tests/tla/recovery/Resume.tla`
//! Close).
//!
//! The signal handler only takes the signal and wakes the closer thread.
//! Outside signal context, that thread saves every request in flight marked
//! clean (`RequestRecovery.closeActive`) and marks every open session turn as
//! closed (`session_adapter.closeOpenTurns`), so the next launch resumes each
//! without counting a crash. From then on no request leaves fx, no hook
//! runs, and no tool starts (`close_latch`). It then stops every process fx
//! started, commands included, and calls the host's `Finish`, which ends fx
//! by the signal.
//!
//! One decision ends fx: the first close signal, or the host's own exit
//! (`claimExit`), whichever comes first. The other never ends it.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const request_recovery = @import("request_recovery.zig");
const session_adapter = @import("../../session/session_adapter.zig");
const process_group = @import("../../shared/process_group.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const hold_marker = @import("../../shared/hold_marker.zig");
const test_markers = @import("../../shared/test_markers.zig");
const close_latch = @import("../../shared/close_latch.zig");

/// A process that a signal ends exits with this plus the signal's number,
/// as a shell reports it.
pub const signal_exit_base = 128;

/// The host's last step: it ends fx by `sig`, as a death by that signal
/// would, and does not return. It runs on the closer thread, after the save,
/// and is a signal handler too, so a host whose closer cannot start installs
/// it directly.
pub const Finish = std.posix.Sigaction.handler_fn;

/// Who ends fx: `open` until one claims it, then the close signal the
/// handler took, or `exit_claimed` once the host's own exit came first.
var end_claim: std.atomic.Value(i32) = .init(open);
const open: i32 = 0;
const exit_claimed: i32 = -1;
/// The claim of a close that ends fx with status 0, as `fx acp`'s end of
/// input does. Above every signal number, so it counts as a close.
const input_closed: i32 = std.math.maxInt(i32);

/// The handler reads these two, so `start` stores them before it returns,
/// and so before any host installs `handler`. They are atomic because a
/// signal can run the handler on a thread that never synchronized with the
/// start. The closer thread gets its own copies when it spawns.
var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
var host_finish: std.atomic.Value(?Finish) = .init(null);

/// Set by `start` on the host's main thread, and read only there.
var started = false;

const hold_poll_ms: u64 = 50;
var held_claims_for_test: std.atomic.Value(u32) = .init(0);

/// The handler to install for each close signal, once `start` returned
/// true. Must remain async-signal-safe: atomic loads and exchanges, one
/// `write(2)`, and the host's `Finish`.
pub fn handler(sig: std.posix.SIG) callconv(.c) void {
    const claimed = end_claim.cmpxchgStrong(open, @intCast(@backingInt(sig)), .seq_cst, .seq_cst) orelse {
        const byte = [1]u8{1};
        _ = std.c.write(wake_write.load(.acquire), &byte, 1);
        return;
    };
    // The host's exit came first, and it gives the signals back next. The
    // signal ends fx now, as it would once they are back.
    if (claimed == exit_claimed) {
        if (host_finish.load(.acquire)) |finish| finish(sig);
    }
    // Otherwise a close already runs, and its signal ends fx.
}

/// Whether a close claimed the end of fx: a close signal the handler took,
/// a hang-up, or the end of `fx acp`'s input. Async-signal-safe, so a
/// host's own signal handler can ask it: once a close was taken, a later
/// signal changes nothing (`tests/tla/recovery/HeadlessClose.tla` Signal).
pub fn closeTaken() bool {
    return end_claim.load(.seq_cst) > open;
}

/// A host calls this when its run ended, before it gives the close signals
/// back, and ends fx itself only once it returns. It claims the end of fx
/// for the host's exit. When a close signal came first, even one whose save
/// has not begun yet, it never returns: the closer ends fx by that signal
/// (`tests/tla/recovery/HeadlessClose.tla` OneEnd).
pub fn claimExit() void {
    claimOrHold(exit_claimed);
}

/// Claims the end of fx for a close that fx starts on the calling thread,
/// before that close saves and ends fx: a terminal that hangs up, which ends
/// fx by `sig`, or the end of `fx acp`'s input, which ends it with status 0
/// (`sig` null). When a close signal came first, it never returns, as
/// `claimExit`; a close signal after it changes nothing.
pub fn claimClose(sig: ?std.posix.SIG) void {
    claimOrHold(if (sig) |taken| @intCast(@backingInt(taken)) else input_closed);
}

fn claimOrHold(claim: i32) void {
    const claimed = end_claim.cmpxchgStrong(open, claim, .seq_cst, .seq_cst) orelse return;
    if (claimed == exit_claimed) return;
    if (builtin.is_test) _ = held_claims_for_test.fetchAdd(1, .seq_cst);
    debug_trace.logf("app", "event=close_claim_held claim={d} taken={d}", .{ claim, claimed });
    // The caller must not end fx, so it waits for the closer to end the
    // process. Outside tests nothing gives the claim back, so nothing ever
    // wakes this; it polls only so a test's reset can end it.
    while (end_claim.load(.seq_cst) > open) io_mod.sleep(hold_poll_ms * std.time.ns_per_ms);
}

/// Saves every request in flight marked clean and marks every open session
/// turn as closed, so a close during a tool is not read as a crash
/// (`tests/tla/recovery/Resume.tla` NoFalseCrash), then stops every process
/// fx started (`stopEveryProcess`). Returns how many records it saved. A
/// terminal that hangs up closes through this on the main thread.
pub fn saveAndStop() usize {
    // This thread ends fx after the save, so it must never hold for it.
    close_latch.enterClose();
    // From here on no child starts: the process door holds on the latch
    // that `closeActive` sets.
    const saved = request_recovery.RequestRecovery.closeActive();
    // Before the first mark, so no session takes an unfinished end from here
    // on, also one the marks skip (`Session.admit`).
    close_latch.beginMarks();
    const marked = session_adapter.closeOpenTurns();
    debug_trace.logf("app", "event=closing_turns_marked turns_marked={d}", .{marked});
    stopEveryProcess();
    return saved;
}

/// Stops every child fx started and every connection it holds, through the
/// process door's one list and in one pass: each stops by how it was listed,
/// a command's supervisor by its force request, a hook or a server by its
/// group, a terminal by its own stop, and a connection to the shared MCP
/// owner by its shutdown, so the owner stops the servers only this process
/// held. Nothing fx started acts after the close's save. It runs after the
/// save, so nothing it ends can change what the close saved
/// (`tests/tla/recovery/HeadlessClose.tla` CloseStop, StopsByKind,
/// `tests/tla/process_group/ProcessGroup.tla` `OwnerStop`). A process that
/// left its session with setsid outside a command's supervisor is not fx's
/// to find, and runs on.
fn stopEveryProcess() void {
    close_latch.stopProcesses();
    const left = process_group.stopEvery(process_group.stop_every_wait_ms);
    // Each command's supervisor stops it once fx is gone.
    if (left != 0) debug_trace.logf("app", "event=close_children_left count={d} reason=stop_wait_ended", .{left});
}

/// Starts the closer thread once per process, with the first host's
/// `Finish`. Call it on the host's main thread, before the host installs
/// `handler`. Returns false when the thread cannot run; the host then ends
/// by the signal without the save.
pub fn start(finish: Finish) bool {
    if (started) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    const wake = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch return false;
    const thread = std.Thread.spawn(.{}, closerMain, .{ wake[0], finish }) catch |err| {
        debug_trace.logf("app", "closer unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(wake[0]);
        _ = std.c.close(wake[1]);
        return false;
    };
    thread.detach();
    host_finish.store(finish, .release);
    wake_write.store(wake[1], .release);
    started = true;
    return true;
}

/// The signals that close a process with no terminal of its own, where an
/// outside SIGINT is a close too (`fx acp`).
const all_close_signals = [_]std.posix.SIG{ .TERM, .HUP, .INT };

/// What each signal had before `installAll` took it, so `restore` puts it
/// back. Null for a signal the install left alone.
pub const Installed = struct {
    old: [all_close_signals.len]?std.posix.Sigaction = @splat(null),

    pub fn restore(self: *Installed) void {
        for (all_close_signals, &self.old) |sig, *old| {
            const action = old.* orelse continue;
            std.posix.sigaction(sig, &action, null);
            old.* = null;
        }
    }
};

/// Starts the closer with `finish` and hands it SIGTERM, SIGHUP, and
/// SIGINT. A signal that starts ignored stays ignored: a parent that starts
/// fx with it ignored, as `nohup` does SIGHUP, expects fx not to take it.
/// Without the closer, `finish` takes the signals itself.
pub fn installAll(finish: Finish) Installed {
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = if (start(finish)) handler else finish },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var installed: Installed = .{};
    for (all_close_signals, &installed.old) |sig, *old| {
        var current: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &current);
        if (current.handler.handler == std.posix.SIG.IGN) continue;
        var previous: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, &action, &previous);
        old.* = previous;
    }
    return installed;
}

/// Owns the read end of the wake pipe.
fn closerMain(wake_read: std.posix.fd_t, finish: Finish) void {
    defer _ = std.c.close(wake_read);
    var byte: [1]u8 = undefined;
    while (true) {
        const read = std.c.read(wake_read, &byte, 1);
        if (read == 1) break;
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        // Only a test's reset closes the write end.
        return;
    }
    const sig_number = end_claim.load(.seq_cst);
    const sig: std.posix.SIG = @fromBackingInt(@intCast(sig_number));
    const saved = saveAndStop();
    debug_trace.logf("app", "event=closing signal={d} records_saved={d}", .{ sig_number, saved });
    holdBeforeFinish();
    finish(sig);
    // `finish` does not return outside tests. If it ever did, fx would still
    // run with every turn held, so it ends here with the status the signal
    // gives.
    if (!builtin.is_test) std.c._exit(signal_exit_base + sig_number);
}

/// Test-only, from the environment: with `FX_TEST_CLOSER_FINISH_HELD` and
/// `FX_TEST_CLOSER_FINISH_RELEASE` set, the closer thread writes the held
/// marker after its save and waits until the release file exists, for at
/// most a minute, before it ends fx. A test can end fx another way in that
/// gap and check that only the closer ends it
/// (`tests/tla/drivers/acp_eof/headless_close.test.ts`). libfx and the unit
/// tests leave it out, and a build without the controls reads one variable.
fn holdBeforeFinish() void {
    if (comptime build_options.libfx or builtin.is_test) return;
    const held = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_HELD") orelse return;
    const release = io_mod.getenvAbsolutePath("FX_TEST_CLOSER_FINISH_RELEASE") orelse return;
    hold_marker.write(held, "closer_finish_held") catch return;
    const deadline = io_mod.milliTimestamp() + 60 * std.time.ms_per_s;
    while (!test_markers.pathExists(release) and io_mod.milliTimestamp() < deadline) io_mod.sleep(std.time.ns_per_ms);
}

/// Test-only: ends the closer thread, forgets the host's `Finish`, and gives
/// back any claim on the end of fx, so the next `start` begins again.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const write_end = wake_write.swap(-1, .seq_cst);
    if (write_end >= 0) _ = std.c.close(write_end);
    host_finish.store(null, .seq_cst);
    started = false;
    end_claim.store(open, .seq_cst);
    held_claims_for_test.store(0, .seq_cst);
}

// Tests.
