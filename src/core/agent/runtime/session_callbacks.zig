//! The callbacks that save a turn's facts as the runtime reaches them:
//! `AgentRuntimeDeps.append_turn_piece`, `save_recovery_record`,
//! `record_usage`, `save_route_recovery_status` and `save_prompt_images`.
//! Every native host (`fx acp`, `fx ask` and the TUI) saves them the same
//! way, under its session's write lock and through the session's sink, so a
//! host names only where its lock and its sink are. A host that keeps no
//! session wires none of them. The last test in this file keeps every other
//! production file from writing these facts to a session log itself.

const std = @import("std");
const types = @import("../../shared/types.zig");
const deps = @import("deps.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");

const Allocator = std.mem.Allocator;

/// The callbacks for a host whose runtime context is a `*Host`. `Access`
/// declares:
/// - `fn writeMutex(host: *Host) ?*std.Io.Mutex`: the lock that orders the
///   session's writes, or null while the host has no session.
/// - `fn sink(host: *Host) SessionSink`: the session's sink, read under that
///   lock.
/// - optionally `fn turnPieceSaved(host: *Host) void`, called under the lock
///   after the store holds a turn's piece.
pub fn SessionCallbacks(comptime Host: type, comptime Access: type) type {
    return struct {
        fn hostOf(raw: *anyopaque) *Host {
            return @ptrCast(@alignCast(raw));
        }

        /// `append_turn_piece`: the pieces finished so far, and the tool
        /// calls about to run, reach the store before the next request. A
        /// failed write goes back to the runtime, which decides: a failed
        /// prompt write at the turn's start is left to the turn's later
        /// writes, and a failed write of a step's tool calls or of the record
        /// before a request ends the turn, so no tool runs and no request
        /// goes out without its saved fact (`orchestrator.zig` test "running
        /// tool calls reach append_turn_piece before they run").
        pub fn turnProgress(raw: *anyopaque, progress: deps.TurnProgress) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const stored_id = sink.id() orelse return;
            const intent = sink.turnProgress(
                progress.user,
                progress.execution,
                progress.saved_execution,
                .{ .calls = progress.running_calls, .assistant = progress.running_assistant },
                progress.recovery_record,
            ) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_stream_failed session={s} err={s}", .{ stored_id, @errorName(err) });
                return err;
            };
            try sink.store(intent);
            if (comptime @hasDecl(Access, "turnPieceSaved")) Access.turnPieceSaved(host);
        }

        /// `save_recovery_record`: writes or clears the recovery record on
        /// the open turn, so a close saves it clean and a launch that
        /// continues the turn counts only real crashes
        /// (`tests/tla/recovery/HeadlessClose.tla` KillCounts). False when
        /// the store kept nothing.
        pub fn requestRecord(raw: *anyopaque, record: types.RecoveryRecordWrite) !bool {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return false;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const saved = (try sink.requestRecord(record)) orelse return false;
            try sink.store(saved);
            return true;
        }

        /// `record_usage`: each reply's usage reaches the log as it arrives,
        /// so a killed run keeps it (D92).
        pub fn replyUsage(raw: *anyopaque, usage: types.Usage) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).replyUsage(usage);
        }

        /// `save_route_recovery_status`: a recovery status reaches the log
        /// as a `model_recovery` item.
        pub fn routeRecoveryStatus(raw: *anyopaque, status: types.RouteRecoveryStatus) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            try Access.sink(host).routeRecoveryStatus(status);
        }

        /// `save_prompt_images`: the prompt's images become the session's
        /// blobs before its first request (D89). A failed save is traced and
        /// keeps the rest inline, with no path, as D89 keeps an image the
        /// store does not save, so the turn goes on.
        pub fn promptImages(raw: *anyopaque, alloc: Allocator, images: []types.ImageAttachment) !void {
            const host = hostOf(raw);
            const mutex = Access.writeMutex(host) orelse return;
            mutex.lockUncancelable(io_mod.getIo());
            defer mutex.unlock(io_mod.getIo());
            const sink = Access.sink(host);
            const stored_id = sink.id() orelse return;
            sink.promptImages(alloc, images) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_prompt_images_inline session={s} err={s}", .{ stored_id, @errorName(err) });
            };
        }
    };
}
