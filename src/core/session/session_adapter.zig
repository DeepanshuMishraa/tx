//! The one door between fx and the session manager (sessions v2), fx's only
//! session store.
//!
//! Hosts call this file; it is the only fx file that imports
//! `session_manager`, and the boundary test at the bottom keeps it so. v1
//! code is never called from here except for its encoders and its turn
//! builder, so a session converted from v1 holds the same bytes for the same
//! history as one fx started here.
//!
//! What goes where:
//! - each completed piece of a turn is one `item` whose `type` is the v1
//!   piece kind and whose `data` is the v1 payload;
//! - a turn ends with a `turn_end` item and `turn_committed`, or an
//!   `interruption` item and `turn_interrupted` (`cancel` or `failed`);
//! - preferences, permissions, conversation language, title and usage are
//!   `set` values in v1's encodings;
//! - large bodies (tool results, tool images, command replay, web-fetch
//!   downloads) are blobs of the session, each named by its hash (D44); an
//!   ACP client's prompt and tool identities are settings (D46); hosted
//!   terminal state lives in `~/.fx/terminal/{id}/` (D45). An older session
//!   with a `~/.fx/session-files/{id}/` side folder moves on its first
//!   writable open (D47, `tests/tla/session_manager/MoveSideFiles.tla`).
//!
//! Models of the sessions v2 rollout, one per step that changed this file:
//! - `tests/tla/session_manager/rollout/pr-1072/PR1072Ask.tla`: `fx ask`
//! - `tests/tla/session_manager/rollout/pr-1073/PR1073Interactive.tla`: resume and switch
//! - `tests/tla/session_manager/rollout/pr-1076/PR1076RunningTools.tla`: running tool calls
//! - `tests/tla/session_manager/rollout/pr-1079/PR1079ACP.tla`: ACP sessions
//! - `tests/tla/session_manager/rollout/pr-1081/PR1081Subagents.tla`: subagents
//! - `tests/tla/session_manager/rollout/pr-1082/PR1082Commands.tla`: session commands
//! - `tests/tla/session_manager/rollout/pr-1116/PR1116Blobs.tla`: bodies as blobs
//! - `tests/tla/session_manager/rollout/pr-1116/PR1116ChildCheckpoint.tla`: child checkpoints
//! - `tests/tla/session_manager/rollout/pr-1116/PR1116Migration.tla`: moving older sessions
//! - `tests/tla/session_manager/rollout/pr-1116/PR1116Records.tla`: records and forks
//! - `tests/tla/session_manager/rollout/pr-1116/PR1116Terminal.tla`: hosted terminal state

const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin = @import("builtin");
const sm = @import("session_manager");
/// A line boundary in a session log, for hosts that walk it.
pub const LogCursor = sm.Cursor;
/// The session manager's rule for a session id, for code that may not
/// import the session manager itself.
pub const validSessionId = sm.validId;
const debug_trace = @import("../shared/debug_trace.zig");
const write_test_controls = @import("write_test_controls.zig");
const cancel_marker = @import("cancel_marker.zig");
const io_mod = @import("../shared/io.zig");
const close_latch = @import("../shared/close_latch.zig");
const types = @import("../shared/types.zig");
const recovery_rules = @import("../recovery/recovery.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_data = @import("../images/image_data.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const session_event = @import("session_event.zig");
const result_store = @import("result_store.zig");
const session_log = @import("session_log.zig");
const session_codec = @import("session_codec.zig");
const session_layout = @import("session_layout.zig");
const session_child_store = @import("session_child_store.zig");
const session_display_metadata = @import("session_display_metadata.zig");
const session_store = @import("session_store.zig");
const session_summary_codec = @import("session_summary_codec.zig");
const v1_conversion = @import("v1_conversion.zig");
const session_catalog_cache = @import("session_catalog_cache.zig");
const child_state = @import("../subagent/child_state.zig");
const subagent_domain = @import("../subagent/domain.zig");
const artifact_digest = @import("artifact_digest.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const model_provider = @import("../config/model_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const history_range = @import("../shared/history_range.zig");
const json_decode = @import("../shared/json_decode.zig");
const continuation_rule = @import("../continuation/continuation.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");

const durable_sessions_enabled = runtime_profile.host.durable_sessions;

const Allocator = std.mem.Allocator;
const Event = session_event.ConversationEvent;

/// One piece of a yielded turn that its log already holds, by kind and, for a
/// tool call or result, its call id (owned).
const PieceIdentity = struct {
    kind: std.meta.Tag(Event),
    call_id: ?[]u8 = null,
};
const PieceKind = std.meta.Tag(Event);

/// A continuation of a stopped turn, from `Session.setContinuesYielded`
/// until its turn commits or fx gives it up (`Session.endFailedContinuation`).
/// Set and cleared whole, so nothing of it reaches the next turn.
const Continuation = struct {
    /// The next turn this session opens is this continuation's: its first
    /// item is the marker. Cleared once that turn starts or a host drops it
    /// (`dropOpenTurn`), and set again when a write supersedes it, so its
    /// fresh copy starts with the marker too.
    marker_pending: bool,
    /// The yielded turn's pieces the log already holds, in order: a continuation
    /// whose first write starts with them skips them (`continuedSkip`). Owned.
    base: std.ArrayList(PieceIdentity) = .empty,
    /// The abrupt deaths of the continued turn so far, as its marker counts
    /// them. Kept for the whole continued turn, so a supersede copy writes the
    /// same count.
    crashes: u8,
    /// The yielded turn's log number, taken out of `turn_numbers` by
    /// `setContinuesYielded`: the number an `extends` continuation keeps
    /// (RULES R1.8). Null when none was taken.
    from: ?u64,
    /// fx's cut when the continuation began: the cut its stopped turn has
    /// again if fx gives the continuation up (`givenUpStart`).
    trim: Trim,

    /// The base is not empty, so the marker says `extends`.
    fn extends(self: *const Continuation) bool {
        return self.base.items.len > 0;
    }

    /// Drops the base and its marker's `extends`, leaving the copy format.
    fn clearBase(self: *Continuation, alloc: Allocator) void {
        freePieceIdentities(alloc, self.base.items);
        self.base.clearRetainingCapacity();
    }

    fn deinit(self: *Continuation, alloc: Allocator) void {
        freePieceIdentities(alloc, self.base.items);
        self.base.deinit(alloc);
    }
};

/// Folder of the side files older v2 sessions kept, under `~/.fx`; a
/// session moves out of it on its first writable open (D47).
pub const files_dir_name = profile_paths.session_files_dir_name;
/// Folder of v2 sessions' hosted terminal state, under `~/.fx` (D45).
pub const terminal_dir_name = profile_paths.terminal_dir_name;
/// The folder that holds fx's folder (`profile_paths.rootParent`), opened for
/// listing and for making fx's folder in it. It follows symlinks: the folder
/// belongs to the person, and a parent of `$FX_HOME` may be a link, as macOS's
/// `/tmp` is to `/private/tmp`. fx's own folders below it are opened without
/// following (D67). Creating `~/.fx` in it syncs it, and Linux cannot sync a
/// folder opened any other way (`O_PATH`).
fn openFxFolderParent(parent: []const u8) !io_mod.VerifiedDir {
    return .{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), parent, .{ .iterate = true, .follow_symlinks = true }) };
}

/// Pieces larger than this go to a blob; the line keeps a reference.
const max_inline_piece_bytes: usize = 256 * 1024;
/// The most bytes of a child line's data the session keeps; a spawn line
/// that is longer is refused (`sm.max_child_data_bytes`).
pub const max_child_data_bytes = sm.max_child_data_bytes;
/// A workspace capture always fits inline: one held for a turn not on disk
/// yet could not go to a blob, which needs the turn on disk (D44, D98).
const max_workspace_capture_bytes = max_inline_piece_bytes;
/// The next capture turn token, shared by every Session of the process so a
/// token from one never matches another's turn (D98). Starts at 1: 0 means
/// no turn.
var capture_turns: std.atomic.Value(u64) = .init(1);
/// Lines per page when replaying history.
const replay_page_lines: usize = 256;

pub const Host = sm.Host;
pub const ChildOutcome = sm.Outcome;

/// One child as its parent's log folds it (D22). Owns its strings.
pub const Child = struct {
    id: []u8,
    /// The child's newest work item.
    work_id: []u8,
    /// That work item is spawned and not finished.
    open: bool,
    /// How the newest finished work item ended; null before the first.
    outcome: ?ChildOutcome,
    /// fx's data on the newest `child_spawned` and `child_finished`.
    spawn_data: ?[]u8,
    finish_data: ?[]u8,
    /// Seq of the newest line about this child.
    seq: u64,
};

pub fn freeChildren(alloc: Allocator, children: []Child) void {
    for (children) |child| freeChild(alloc, child);
    alloc.free(children);
}

fn freeChild(alloc: Allocator, child: Child) void {
    alloc.free(child.id);
    alloc.free(child.work_id);
    if (child.spawn_data) |data| alloc.free(data);
    if (child.finish_data) |data| alloc.free(data);
}

/// One fact about a subagent's report in its parent's log (`reportLines`).
pub const ReportLine = union(enum) {
    spawned: struct { child: []const u8, work_id: []const u8, data: ?[]const u8 },
    finished: struct { child: []const u8, work_id: []const u8, outcome: ChildOutcome, data: ?[]const u8 },
    /// The parent took the report for this work into its history.
    taken: struct { child: []const u8, work_id: []const u8 },
};

/// A line about a child, appended through its parent.
pub const ChildLine = union(enum) {
    spawned: struct { child: []const u8, work_id: []const u8, data: ?[]const u8 = null },
    finished: struct { child: []const u8, work_id: []const u8, outcome: ChildOutcome, data: ?[]const u8 = null },
};

// ---------------------------------------------------------------------------
// Wiring trace

/// One step of `Wiring.tla`, as a `wiring` trace line that trace validation
/// reads back: the store opening and closing (the process's start and
/// exit), a host session opening and closing, and the turn and child lines
/// a host session writes. `pid` tells one process's steps from another's.
fn traceWiring(comptime action: []const u8, session_id: []const u8, comptime detail: []const u8, pid: i64) void {
    debug_trace.logf("wiring", "action=" ++ action ++ " session={s}" ++ detail ++ " pid={d}", .{ session_id, pid });
}

fn processId() i64 {
    if (comptime builtin.target.os.tag == .wasi) return 0;
    return std.c.getpid();
}

// ---------------------------------------------------------------------------
// Store: one per process

pub const Store = struct {
    manager: *sm.Manager,
    /// `$HOME`, owned: the base of `~/.fx/sessions/v2` and of the side folders.
    home: []u8,
    /// Read once, for the wiring trace: not a call per append.
    pid: i64,
    /// Why the last v1 session this store refused to convert is unreadable
    /// (D61): the file and the reason.
    problem: v1_conversion.Problem = .{},
    /// Told once when converting a v1 session runs past
    /// `slow_conversion_ms`, so the host can say why the open is slow (D61).
    notice: ?Notice = null,

    pub const Notice = struct {
        context: ?*anyopaque,
        emit: *const fn (context: ?*anyopaque, text: []const u8) void,
    };

    /// The file and the reason the last refused conversion found its v1
    /// session unreadable, or null. Borrowed until the next conversion.
    pub fn conversionProblem(store: *const Store) ?[]const u8 {
        return if (store.problem.len == 0) null else store.problem.text();
    }

    /// Touches no disk: a session's folder appears with its first turn.
    pub fn open(alloc: Allocator, home: []const u8) !Store {
        // Resolved as v1 resolves its sessions root, so a home reached
        // through a symlink (macOS `/var`) passes the no-follow opens below.
        const owned_home = io_mod.realpathAlloc(alloc, home) catch |err| blk: {
            debug_trace.logf("session", "event=sessions_v2_home_unresolved err={t} using=given", .{err});
            break :blk try alloc.dupe(u8, home);
        };
        errdefer alloc.free(owned_home);
        try checkSessionsPath(owned_home);
        const root = try profile_paths.rootPath(alloc, home, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir });
        defer alloc.free(root);
        const manager = try sm.Manager.init(alloc, io_mod.getIo(), .{
            .root = root,
            .message_types = &message_item_types,
            .continuation_types = &continuation_item_types,
            .diagnostics = .{ .context = null, .emit = traceDiagnostic },
        });
        const pid = processId();
        traceWiring("StoreOpen", "-", "", pid);
        return .{ .manager = manager, .home = owned_home, .pid = pid };
    }

    /// Refuses, before any session is asked for, a `~/.fx`, `~/.fx/sessions`
    /// or `v2` folder that is not a real folder, such as a file or a symlink
    /// (D67): every write would fail on it. One that is missing is made by
    /// the first write; one that others can read converts (D61).
    fn checkSessionsPath(home: []const u8) !void {
        // Start from the folder that holds fx's folder, so FX_HOME is checked.
        var parent = openFxFolderParent(profile_paths.rootParent(home)) catch |err| switch (err) {
            error.FileNotFound => {
                // A link to nothing is refused as NotDir, as before; a missing folder is made later.
                const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), profile_paths.rootParent(home), .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
                    error.FileNotFound => return,
                    else => return stat_err,
                };
                if (stat.kind == .sym_link) return error.NotDir;
                return;
            },
            else => return err,
        };
        defer parent.close();
        for ([_][]const u8{ profile_paths.rootName(), profile_paths.sessions_dir_name, session_layout.sessions_v2_dir }) |name| {
            const next = (io_mod.openRealDirIfPresent(&parent, name) catch |err| switch (err) {
                error.DurablePathUnsafe => return error.SessionPathUnsafe,
                else => return err,
            }) orelse return;
            parent.close();
            parent = next;
        }
    }

    /// `$HOME` from the environment.
    pub fn openFromEnv(alloc: Allocator) !Store {
        return open(alloc, io_mod.homeDir() orelse return error.HomeNotSet);
    }

    /// Every Session must be closed first.
    pub fn deinit(store: *Store, alloc: Allocator) void {
        traceWiring("StoreClose", "-", "", store.pid);
        store.manager.deinit();
        alloc.free(store.home);
        store.* = undefined;
    }

    /// `~/.fx/{name}`, or null when nothing has made it yet.
    /// Every caller is about to change the folder, so an existing `~/.fx` is
    /// made `0700` as every other fx writer makes it: one made by hand or an
    /// install script keeps the default mode, and refusing it would refuse
    /// every resume.
    fn openProfileFolder(store: *Store, name: []const u8) !?io_mod.VerifiedDir {
        var home = try openFxFolderParent(profile_paths.rootParent(store.home));
        defer home.close();
        _ = home.dir.statFile(io_mod.getIo(), profile_paths.rootName(), .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        var fx = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer fx.close();
        return io_mod.openVerifiedPrivateDirIfPresent(&fx, name);
    }

    /// `~/.fx/{name}`, made `0700` when missing; `~/.fx` too, as v1's
    /// writable root makes it.
    fn makeProfileFolder(store: *Store, name: []const u8) !io_mod.VerifiedDir {
        var home = try openFxFolderParent(profile_paths.rootParent(store.home));
        defer home.close();
        var fx = try io_mod.openOrCreateVerifiedPrivateDir(&home, profile_paths.rootName());
        defer fx.close();
        return io_mod.openOrCreateVerifiedPrivateDir(&fx, name);
    }

    /// The folders of `id` outside the manager: its terminal state (D45)
    /// and a side folder not yet moved (D47).
    const outside_folders = [_][]const u8{ terminal_dir_name, files_dir_name };

    /// Removes the folders of `id` outside the manager; `why` names the
    /// caller in the trace.
    fn removeFiles(store: *Store, id: []const u8, why: []const u8) void {
        for (outside_folders) |root_name| {
            var root = (store.openProfileFolder(root_name) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why={s} err={s}", .{ id, root_name, why, @errorName(err) });
                continue;
            }) orelse continue;
            defer root.close();
            if (root.dir.statFile(io_mod.getIo(), id, .{ .follow_symlinks = false })) |_| {} else |_| continue;
            root.dir.deleteTree(io_mod.getIo(), id) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why={s} err={s}", .{ id, root_name, why, @errorName(err) });
                continue;
            };
            debug_trace.logf("session", "event=sessions_v2_files_removed session={s} root={s} why={s}", .{ id, root_name, why });
        }
    }

    /// Copies the folders of `from` outside the manager to `to`, root by
    /// root: plain files and folders only, never through a link. False when
    /// anything was left out; a source with none has nothing to copy. A
    /// side folder not yet moved is copied as it is, and the copy moves on
    /// its own first open.
    fn copyFiles(store: *Store, from: []const u8, to: []const u8) bool {
        var complete = true;
        for (outside_folders) |root_name| {
            var root = (store.openProfileFolder(root_name) catch |err| {
                complete = copyFailed(from, err);
                continue;
            }) orelse continue;
            defer root.close();
            var source = (io_mod.openVerifiedPrivateDirIfPresent(&root, from) catch |err| {
                complete = copyFailed(from, err);
                continue;
            }) orelse continue;
            defer source.close();
            var target = io_mod.openOrCreateVerifiedPrivateDir(&root, to) catch |err| {
                complete = copyFailed(from, err);
                continue;
            };
            defer target.close();
            if (!copyTree(io_mod.openVerifiedPrivateDirIfPresent, &source, &target, 0)) complete = false;
        }
        return complete;
    }

    /// Finds folders outside the manager whose session is gone, except young
    /// ones (D36, D45), in both roots, and counts or removes them as
    /// `orphans` says. Once `halt` says so, it removes nothing more.
    fn sweepFiles(store: *Store, alloc: Allocator, report: *Doctor, now_ms: i64, orphans: OrphanSweep, halt: ?sm.Stop) !void {
        for (outside_folders) |root_name| try store.sweepRoot(alloc, root_name, report, now_ms, orphans, halt);
    }

    fn sweepRoot(store: *Store, alloc: Allocator, root_name: []const u8, report: *Doctor, now_ms: i64, orphans: OrphanSweep, halt: ?sm.Stop) !void {
        var files = try store.openProfileFolder(root_name) orelse return;
        defer files.close();
        var it = files.dir.iterate();
        while (try it.next(io_mod.getIo())) |entry| {
            if (entry.kind != .directory) continue;
            session_layout.validateSessionId(entry.name) catch continue;
            var probe = store.manager.read(alloc, entry.name, .start, .forward, 1) catch |err| switch (err) {
                error.NotFound => null,
                else => continue,
            };
            if (probe) |*page| {
                page.deinit();
                continue;
            }
            const stat = files.dir.statFile(io_mod.getIo(), entry.name, .{ .follow_symlinks = false }) catch {
                report.kept += 1;
                continue;
            };
            const changed_ms: i64 = @intCast(@divFloor(stat.mtime.toNanoseconds(), std.time.ns_per_ms));
            if (now_ms - changed_ms < orphan_min_age_ms) {
                debug_trace.logf("session", "event=sessions_v2_orphan_files_young session={s} root={s}", .{ entry.name, root_name });
                continue;
            }
            if (orphans == .count) {
                report.removable += 1;
                continue;
            }
            if (sm.Stop.now(halt)) {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why=halted", .{ entry.name, root_name });
                return;
            }
            files.dir.deleteTree(io_mod.getIo(), entry.name) catch |err| {
                debug_trace.logf("session", "event=sessions_v2_files_kept session={s} root={s} why=orphan err={s}", .{ entry.name, root_name, @errorName(err) });
                report.kept += 1;
                continue;
            };
            debug_trace.logf("session", "event=sessions_v2_files_removed session={s} root={s} why=orphan", .{ entry.name, root_name });
            report.removed += 1;
        }
    }

    /// A child's stored title, read without opening it; null when it has
    /// none yet. Caller owns it.
    pub fn childTitle(store: *Store, alloc: Allocator, child_id: []const u8) !?[]u8 {
        var peeked = try store.manager.peek(alloc, child_id);
        defer peeked.deinit(alloc);
        const raw = peeked.state.title orelse return null;
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        return try alloc.dupe(u8, try decodeSavedText(scratch.allocator(), raw));
    }

    /// Every saved session's id, children included, owned by `arena`; null
    /// when the catalog cannot be read. Capture retention matches sessions
    /// to their capture refs with it (D98). The catalog lists roots only,
    /// so each session's children come from its folded state, as `peek`
    /// reads it, down to the depth `Manager.delete` follows; a session
    /// deleted meanwhile is skipped, and any other failure returns null.
    pub fn sessionIds(store: *Store, arena: Allocator) ?[]const []const u8 {
        var ids: std.ArrayList([]const u8) = .empty;
        var cursor: ?sm.ListCursor = null;
        while (true) {
            var page = store.manager.list(arena, .all, cursor, 512) catch return null;
            defer page.deinit();
            for (page.items) |item| {
                const id = arena.dupe(u8, item.id) catch return null;
                ids.append(arena, id) catch return null;
            }
            cursor = page.next orelse break;
        }
        // Breadth first: each level's children follow the level before.
        var level_start: usize = 0;
        var depth: usize = 0;
        while (level_start < ids.items.len and depth <= 8) : (depth += 1) {
            const level_end = ids.items.len;
            for (level_start..level_end) |index| {
                var peeked = store.manager.peek(arena, ids.items[index]) catch |err| switch (err) {
                    error.NotFound => continue,
                    else => return null,
                };
                defer peeked.deinit(arena);
                for (peeked.state.children.items) |child| {
                    const id = arena.dupe(u8, child.id) catch return null;
                    ids.append(arena, id) catch return null;
                }
            }
            level_start = level_end;
        }
        return ids.items;
    }

    /// Whether another process has session `id` open; true when unsure.
    pub fn sessionBusy(store: *Store, id: []const u8) bool {
        return store.manager.isBusy(id) catch true;
    }

    /// The PID of the process that has session `id` open, with one try of
    /// its lock and no wait (`lockStatus`); null when the lock is free, the
    /// holder recorded no PID, or the try fails, which is traced.
    pub fn holderPid(store: *Store, id: []const u8) ?i64 {
        const status = store.manager.lockStatus(id) catch |err| {
            debug_trace.logf("session", "event=holder_pid_unread session={s} err={s}", .{ id, @errorName(err) });
            return null;
        };
        return switch (status) {
            .free => null,
            .busy => |pid| pid,
        };
    }

    /// A child's whole history, read without its lock: every turn, oldest
    /// first. Free with `types.freeHistoryTurnSlice`.
    pub fn childHistory(store: *Store, alloc: Allocator, child_id: []const u8) ![]types.HistoryTurn {
        var history: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
            history.deinit(alloc);
        }
        const Sink = struct {
            alloc: Allocator,
            history: *std.ArrayList(types.HistoryTurn),

            fn turn(sink: *@This(), value: types.HistoryTurn, _: ?u64) !void {
                errdefer types.freeHistoryTurn(sink.alloc, value);
                try sink.history.append(sink.alloc, value);
            }

            /// A child's history is its turns only.
            fn summary(_: *@This(), _: []const u8) !void {}
        };
        var sink: Sink = .{ .alloc = alloc, .history = &history };
        try replay(.{ .store = store, .id = child_id }, alloc, alloc, .start, null, ReplaySink.init(&sink));
        return history.toOwnedSlice(alloc);
    }

    /// Whether a child's newest turn ends in the yield marker, with nothing
    /// after it, read without its lock. False for a child with no log.
    pub fn childTurnYielded(store: *Store, alloc: Allocator, child_id: []const u8) !bool {
        var scan: YieldScan = .{};
        var from: sm.From = .end;
        while (true) {
            var page = store.manager.read(alloc, child_id, from, .backward, replay_page_lines) catch |err| switch (err) {
                error.NotFound => return false,
                else => return err,
            };
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                switch (body) {
                    .turn_started => return scan.yielded(),
                    .item => |piece| {
                        scan.item(piece.type);
                        if (scan.done()) return scan.yielded();
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        return scan.yielded();
    }

    /// A child's newest preferences, read without its lock. Caller owns.
    pub fn childPreferences(store: *Store, alloc: Allocator, child_id: []const u8) !session_codec.DurableSessionPreferences {
        var from: sm.From = .end;
        while (true) {
            var page = try store.manager.read(alloc, child_id, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (body == .set and body.set.key == .prefs) return decodePreferences(alloc, body.set.value);
            }
            from = .{ .at = page.next orelse return error.InvalidSessionFormat };
        }
    }
};

/// Every repair or drop the manager makes reaches the trace log.
fn traceDiagnostic(_: ?*anyopaque, event: sm.Diagnostic) void {
    debug_trace.logf("session", "event=sessions_v2_diagnostic kind={s} session={s} count={d} offset={d}", .{
        @tagName(event.kind), event.session_id, event.count, event.offset,
    });
}

// ---------------------------------------------------------------------------
// Commands: `fx session {id}`, `fx session recover`, doctor

/// What the session commands report, in the names fx's CLI knows.
pub const CommandError = error{
    SessionNotFound,
    InvalidSessionId,
    SessionBusy,
    InvalidSessionFormat,
    UnsupportedSessionSchema,
    SessionRecoveryBoundaryInvalid,
    SessionRecoveryNotNeeded,
    SessionStoreUnavailable,
    DurablePathUnsafe,
    HomeNotSet,
    OutOfMemory,
};

/// The ID of the session a `--resume <folder>` value names in the profile at
/// `home`. Null `home` has no sessions folder, so every folder is refused.
/// The caller owns the ID.
pub fn sessionIdFromProfileFolder(alloc: Allocator, home: ?[]const u8, folder: []const u8) error{ NotSessionFolder, OutOfMemory }![]u8 {
    const profile = home orelse return error.NotSessionFolder;
    const sessions_v2 = try profile_paths.rootPath(alloc, profile, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir });
    defer alloc.free(sessions_v2);
    return session_layout.sessionIdFromFolder(alloc, sessions_v2, folder);
}

/// Maps an error from `Store.openFromEnv`, `listPage`, `readSession`,
/// `recover` or `doctor` onto `CommandError`: a storage fault leaves the
/// store unavailable, and anything else a record fails with is damage.
pub fn commandError(err: anyerror) CommandError {
    return switch (err) {
        error.SessionNotFound, error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidArgument, error.InvalidSessionId => error.InvalidSessionId,
        error.Busy, error.SessionBusy => error.SessionBusy,
        error.UnsupportedVersion => error.UnsupportedSessionSchema,
        error.Corrupt => error.InvalidSessionFormat,
        // `recover` of a session whose first turn never ended whole (D15).
        error.InvalidForkPoint => error.SessionRecoveryBoundaryInvalid,
        // v1's own recovery, salvaging a v1 session (D64). An older format
        // it reads whole needs none; one it cannot read has no boundary.
        error.SessionRecoveryNotNeeded => error.SessionRecoveryNotNeeded,
        error.SessionRecoveryBoundaryInvalid, error.SessionRecoveryRequiresCurrentSchema => error.SessionRecoveryBoundaryInvalid,
        error.SessionRecoveryUnsupportedSchema => error.UnsupportedSessionSchema,
        // A v1 file others can write, say: unsafe, not damaged.
        error.DurablePathUnsafe, error.SessionPathUnsafe, error.PrivateStatePermissionsUnsupported => error.DurablePathUnsafe,
        error.HomeNotSet => error.HomeNotSet,
        error.OutOfMemory => error.OutOfMemory,
        error.Io, error.NoSpaceLeft, error.AccessDenied, error.ReadOnlyFileSystem, error.FileTooBig => blk: {
            debug_trace.logf("session", "event=sessions_v2_command_failed kind=store err={s}", .{@errorName(err)});
            break :blk error.SessionStoreUnavailable;
        },
        else => blk: {
            debug_trace.logf("session", "event=sessions_v2_command_failed kind=record err={s}", .{@errorName(err)});
            break :blk error.InvalidSessionFormat;
        },
    };
}

/// A saved root session as v1's state, read without its lock while another
/// process may hold it (D37), for `fx session {id}`: every turn, with each
/// compaction's summary where it happened (D32). A missing session, a
/// child, or an id that cannot name one is `error.SessionNotFound`. Caller
/// owns the result.
pub fn readSession(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    var peeked = store.manager.peek(alloc, id) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => readV1Session(store, alloc, id),
        else => err,
    };
    defer peeked.deinit(alloc);
    if (peeked.role != .root) return error.SessionNotFound;
    return detailOf(store, alloc, id, peeked);
}

/// A subagent's session, by its own id, as `readSession` reads a root's:
/// without its lock (D37). `resolveAgent` finds the id from the names its
/// parents gave it. Anything but a v2 child is `error.SessionNotFound`.
/// Caller owns the result.
pub fn readChild(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    var peeked = store.manager.peek(alloc, id) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => error.SessionNotFound,
        else => err,
    };
    defer peeked.deinit(alloc);
    if (peeked.role != .child) return error.SessionNotFound;
    return detailOf(store, alloc, id, peeked);
}

/// Every turn and setting of peeked session `id`, as `fx session` shows it.
fn detailOf(store: *Store, alloc: Allocator, id: []const u8, peeked: sm.Peeked) !Resumed {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var restored = try settingsFrom(alloc, scratch.allocator(), peeked.state);
    defer restored.deinit(alloc);
    restored.history = try detailHistory(.{ .store = store, .id = id }, alloc);
    return resumedOf(alloc, &restored, id, peeked.workspace);
}

/// A v1 root v2 does not hold yet, read by v1's reader without converting
/// it (D61). Caller owns the result.
fn readV1Session(store: *Store, alloc: Allocator, id: []const u8) !Resumed {
    store.problem = .{};
    var detail = (v1_conversion.readDetail(alloc, store.home, id, &store.problem) catch |err| switch (err) {
        // A folder others can write, a symlink or a FIFO is unsafe, not
        // damaged: recover refuses it the same way (D61).
        error.OutOfMemory,
        error.SessionNotFound,
        error.PrivateStatePermissionsUnsupported,
        error.DurablePathUnsafe,
        error.SessionPathUnsafe,
        => return err,
        else => return v1Unreadable(store, alloc, id, err),
    }) orelse return error.SessionNotFound;
    defer detail.summary.deinit(alloc);
    errdefer detail.state.deinit(alloc);
    const title = if (detail.summary.title) |value| try alloc.dupe(u8, value) else null;
    return .{ .state = detail.state, .title = title };
}

/// A v1 root v1's reader refuses, however it fails: damage, with the file
/// and the reason in `store.problem` when the converter's read names them
/// (D78).
fn v1Unreadable(store: *Store, alloc: Allocator, id: []const u8, err: anyerror) error{ OutOfMemory, InvalidSessionFormat } {
    debug_trace.logf("session", "event=v1_detail_unreadable session={s} err={s}", .{ id, @errorName(err) });
    const stuck = (checkV1(store, alloc, id) catch |check_err| switch (check_err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    }) orelse {
        store.problem = .{};
        return error.InvalidSessionFormat;
    };
    defer {
        alloc.free(stuck.id);
        alloc.free(stuck.reason);
    }
    store.problem = .{};
    return store.problem.set("{s}", .{stuck.reason});
}

/// A page of saved root sessions as v1 pages them: newest first, one
/// workspace when `workspace` is set, and only what follows `continuation`.
/// It reads only the part of v2's index the page needs (D62), and those of
/// v1's roots not converted yet that can reach the page, each one v2 does
/// not hold (D59). Caller owns the page.
pub fn listPage(
    store: *Store,
    alloc: Allocator,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    var v1_roots = try readV1Roots(store, alloc);
    defer v1_roots.deinit(alloc);
    return listPageWithV1Roots(store, alloc, &v1_roots, workspace, continuation, limit);
}

/// v1's roots not converted yet (D59), newest first. One read serves every
/// page of a listing. Free with `deinit`.
pub const V1Roots = struct {
    catalog: session_catalog_cache.ActionableSessionCatalog,

    pub fn deinit(roots: *V1Roots, alloc: Allocator) void {
        roots.catalog.deinit(alloc);
    }
};

/// Reads v1's roots, sorted newest first. Caller owns the result.
pub fn readV1Roots(store: *Store, alloc: Allocator) !V1Roots {
    const catalog = try v1_conversion.listRoots(alloc, store.home, null, null);
    session_summary_codec.sortSummariesNewestFirst(catalog.summaries.items);
    return .{ .catalog = catalog };
}

/// `listPage` on roots read before, so the pages of one listing share one read of v1's folder.
pub fn listPageWithV1Roots(
    store: *Store,
    alloc: Allocator,
    v1_roots: *const V1Roots,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    limit: usize,
) !session_store.SessionListPage {
    if (limit == 0 or limit > session_store.session_list_max_limit) return error.InvalidSessionListLimit;
    var candidates: std.ArrayList(session_store.SessionSummary) = .empty;
    defer {
        for (candidates.items) |*summary| summary.deinit(alloc);
        candidates.deinit(alloc);
    }
    try v2Window(store, alloc, workspace, continuation, limit + 1, &candidates);
    session_summary_codec.sortSummariesNewestFirst(candidates.items);
    const v2_count = candidates.items.len;

    var added: usize = 0;
    for (v1_roots.catalog.summaries.items) |summary| {
        if (workspace) |root| if (!std.mem.eql(u8, summary.workspace_root orelse continue, root)) continue;
        if (continuation) |position| if (!session_summary_codec.summaryFollowsContinuation(summary, position)) continue;
        // After `limit` newer ones, this one and every later one is off the page.
        if (countBefore(candidates.items[0..v2_count], summary) + added > limit) break;
        if (holdsV2(store, alloc, summary.id)) continue;
        try candidates.ensureUnusedCapacity(alloc, 1);
        candidates.appendAssumeCapacity(try session_summary_codec.cloneSessionSummary(alloc, summary));
        added += 1;
    }
    session_summary_codec.sortSummariesNewestFirst(candidates.items);
    var page = try session_summary_codec.sessionListPageFromSummaries(alloc, candidates.items, workspace, continuation, limit);
    // A workspace's page leaves out v1's roots that can't be read, whose
    // workspace is unknown, and counts them as v1 did; the profile-wide
    // listing shows them instead (D61).
    if (workspace != null and continuation == null) {
        for (v1_roots.catalog.summaries.items) |summary| {
            if (summary.workspace_root == null) page.skipped_invalid += 1;
        }
    }
    return page;
}

/// Appends v2's roots that follow `continuation` in v1's order to `out`,
/// owned by `alloc`: at least `want` when there are, and every one tied at
/// the time of the last, since v2 orders a tie by id ascending and v1 by
/// id descending (D11), so a page cut inside a tie has all of it.
fn v2Window(
    store: *Store,
    alloc: Allocator,
    workspace: ?[]const u8,
    continuation: ?session_store.ResumableSessionContinuation,
    want: usize,
    out: *std.ArrayList(session_store.SessionSummary),
) !void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const filter: sm.Filter = if (workspace) |root| .{ .workspace = root } else .all;
    // From the continuation's time with its ties: those v1 orders first
    // are dropped below.
    var cursor: ?sm.ListCursor = if (continuation) |position| .{ .updated_ms = std.math.cast(u64, position.updated_at_ms) orelse return } else null;
    var kept: usize = 0;
    var cut: ?u64 = null;
    while (true) {
        var page = try store.manager.list(alloc, filter, cursor, want);
        defer page.deinit();
        for (page.items) |item| {
            if (cut) |at| if (item.updated_ms != at) return;
            var summary = try summaryOf(alloc, scratch.allocator(), item);
            if (continuation) |position| if (!session_summary_codec.summaryFollowsContinuation(summary, position)) {
                summary.deinit(alloc);
                continue;
            };
            out.append(alloc, summary) catch |err| {
                summary.deinit(alloc);
                return err;
            };
            kept += 1;
            if (kept == want) cut = item.updated_ms;
        }
        cursor = page.next orelse return;
    }
}

/// How many of `sorted`, newest first, come before `summary`.
fn countBefore(sorted: []const session_store.SessionSummary, summary: session_store.SessionSummary) usize {
    var count: usize = 0;
    while (count < sorted.len and session_summary_codec.summaryFollowsContinuation(summary, .{ .updated_at_ms = sorted[count].updated_at_ms, .id = sorted[count].id })) count += 1;
    return count;
}

// ---------------------------------------------------------------------------
// Live sessions, and subagents by name

/// How deep a live listing and an agent address follow subagents: fx nests
/// two levels below a root, and this leaves room. A log that names a deeper
/// chain, or a loop, stops here.
const max_agent_depth = 4;

/// Index rows read per page while scanning for live sessions. Each page
/// loads the whole index again, so one page covers any common profile.
const live_scan_page = 4096;

/// Every root session in `workspace`, or in every workspace when it is null,
/// that an fx process has open right now, newest first, each with its
/// subagents (`tests/tla/session/LiveSessions.tla`). A session is live while
/// a process holds its writer lock, which the kernel frees however the
/// process ends. The scan tries each lock without waiting and lets a free
/// one go at once (`lockStatus`), then reads the live session's log without the
/// lock (D37). It writes nothing. A session whose lock can't be tried is not
/// live, and one whose log can't be read is listed as `unknown`; both are
/// traced. The caller frees the list with `deinit`.
pub fn listLive(store: *Store, alloc: Allocator, workspace: ?[]const u8) !session_store.LiveSessionList {
    var list: session_store.LiveSessionList = .{ .arena = .init(alloc), .sessions = &.{} };
    errdefer list.arena.deinit();
    const arena = list.arena.allocator();
    var sessions: std.ArrayList(session_store.LiveSession) = .empty;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const filter: sm.Filter = if (workspace) |root| .{ .workspace = root } else .all;
    var cursor: ?sm.ListCursor = null;
    while (true) {
        var page = try store.manager.list(alloc, filter, cursor, live_scan_page);
        defer page.deinit();
        for (page.items) |item| {
            if (item.role != .root) continue;
            const status = store.manager.lockStatus(item.id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    debug_trace.logf("session", "event=live_probe_failed session={s} err={s}", .{ item.id, @errorName(err) });
                    continue;
                },
            };
            const pid = switch (status) {
                .free => continue,
                .busy => |owner| owner,
            };
            _ = scratch.reset(.retain_capacity);
            try sessions.append(arena, try liveSession(store, arena, scratch.allocator(), item, pid));
        }
        cursor = page.next orelse break;
    }
    list.sessions = sessions.items;
    return list;
}

/// Live root session `item`, read from its log into `arena`, holding its
/// writer lock as `pid` names it.
fn liveSession(store: *Store, arena: Allocator, scratch: Allocator, item: sm.Summary, pid: ?i64) !session_store.LiveSession {
    const summary = try summaryOf(arena, scratch, item);
    const peeked = store.manager.peek(scratch, item.id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=live_peek_failed session={s} err={s}", .{ item.id, @errorName(err) });
            return .{ .summary = summary, .saved_model = null, .state = .unknown, .agents = &.{}, .pid = pid };
        },
    };
    return .{
        .summary = summary,
        .saved_model = try savedModel(arena, peeked.state.prefs),
        .state = if (peeked.state.open_turn != null) .working else .idle,
        .agents = try liveAgents(store, arena, scratch, item.id, peeked.state.children.items, 1),
        .pid = pid,
    };
}

/// The model a session's `prefs` saved, copied into `arena`, or null when
/// it can't be read.
fn savedModel(arena: Allocator, prefs: ?[]const u8) Allocator.Error!?[]const u8 {
    const raw = prefs orelse return null;
    const Saved = struct { model: ?json_decode.Text = null };
    const saved = json_decode.parseFromSliceLeaky(Saved, arena, raw, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (saved.model) |model| model.text else null;
}

/// The totals a `set usage` value holds. A newer fx's extra fields are
/// ignored. The caller decides what a value fx cannot read means.
fn decodeUsage(a: Allocator, raw: []const u8) !types.Usage {
    return json_decode.parseFromSliceLeaky(types.Usage, a, raw, .{ .ignore_unknown_fields = true });
}

/// The blob a `moved_files` or `compaction_records` value names,
/// `{"map":<digest>}`, with the digest read only from a JSON string. A newer
/// fx's extra fields are ignored. Borrows from `a` or `raw`.
fn decodeMapRef(a: Allocator, raw: []const u8) error{ OutOfMemory, InvalidSessionFormat }![]const u8 {
    const Value = struct { map: json_decode.Text };
    const value = json_decode.parseFromSliceLeaky(Value, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
    return value.map.text;
}

/// The names and blob digests a map blob holds, as a moved session's and
/// the compactor's records keep them, each digest read only from a JSON
/// string. The caller checks each entry. Strings are in `a` or `bytes`.
fn decodeBlobMap(a: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidSessionFormat }!std.json.ArrayHashMap(json_decode.Text) {
    return json_decode.parseFromSliceLeaky(std.json.ArrayHashMap(json_decode.Text), a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionFormat,
    };
}

/// A folded child as the subagent code reads it, borrowing `child`.
fn foldedChild(child: sm.Child) Child {
    return .{
        .id = child.id,
        .work_id = child.work_id,
        .open = child.open,
        .outcome = child.outcome,
        .spawn_data = child.spawn_data,
        .finish_data = child.finish_data,
        .seq = child.seq,
    };
}

/// The newest spawn in `children` that goes by `name`, closed for good or
/// not, so a closed subagent's turns stay readable. Null when none does.
fn newestNamed(scratch: Allocator, children: []const sm.Child, name: []const u8) Allocator.Error!?sm.Child {
    var best: ?sm.Child = null;
    for (children) |child| {
        const own = (try child_state.foldedName(scratch, foldedChild(child))) orelse continue;
        if (!std.mem.eql(u8, own, name)) continue;
        if (best == null or child.seq > best.?.seq) best = child;
    }
    return best;
}

/// Whether a spawn in `children` that goes by `name` and is not closed for
/// good is newer than `seq`.
fn newerOpenNamed(scratch: Allocator, children: []const sm.Child, name: []const u8, seq: u64) Allocator.Error!bool {
    for (children) |child| {
        if (child.seq <= seq) continue;
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const own = (try child_state.foldedName(scratch, entry)) orelse continue;
        if (std.mem.eql(u8, own, name)) return true;
    }
    return false;
}

/// The subagents a live listing shows of one parent, whose folded children
/// are `children`: each named one not closed for good, the newest spawn of
/// each name, with its own below it down to `max_agent_depth`. Their
/// addresses start with `parent`.
fn liveAgents(store: *Store, arena: Allocator, scratch: Allocator, parent: []const u8, children: []const sm.Child, depth: usize) ![]const session_store.LiveAgent {
    var agents: std.ArrayList(session_store.LiveAgent) = .empty;
    for (children) |child| {
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const name = (try child_state.foldedName(scratch, entry)) orelse continue;
        if (try newerOpenNamed(scratch, children, name, child.seq)) continue;
        const address = try std.mem.concat(arena, u8, &.{ parent, "/", name });
        var nested: []const session_store.LiveAgent = &.{};
        if (depth < max_agent_depth) {
            if (store.manager.peek(scratch, child.id)) |peeked| {
                nested = try liveAgents(store, arena, scratch, address, peeked.state.children.items, depth + 1);
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => debug_trace.logf("session", "event=live_agent_peek_failed session={s} err={s}", .{ child.id, @errorName(err) }),
            }
        }
        try agents.append(arena, .{
            .name = try arena.dupe(u8, name),
            .address = address,
            .id = try arena.dupe(u8, child.id),
            .state = if (child.open) .working else .idle,
            .agents = nested,
        });
    }
    return agents.items;
}

/// `<session-id>/<name>[/<name>...]`: a subagent by the names its parents
/// gave it, below a root session. Borrows the text it was parsed from.
pub const AgentAddress = struct {
    root: []const u8,
    names_buffer: [max_agent_depth][]const u8 = undefined,
    depth: usize = 0,

    fn names(address: *const AgentAddress) []const []const u8 {
        return address.names_buffer[0..address.depth];
    }
};

/// What `fx session <target>` names, before any session is read.
pub const SessionTarget = union(enum) {
    /// No `/`: a session id alone.
    session,
    agent: AgentAddress,
    /// An address `fx session` cannot follow.
    invalid: AddressProblem,
};

/// Why an agent address names no subagent, before any session is read.
pub const AddressProblem = union(enum) {
    /// The first part below the root that is not a name fx gives a
    /// subagent; empty when the address has an empty part.
    bad_name: []const u8,
    /// More names than `max_agent_depth`.
    too_deep,

    /// The problem as `fx session` says it, quoting the part at fault or
    /// `text`, the address, as a terminal can show it.
    pub fn describe(problem: AddressProblem, writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
        switch (problem) {
            .bad_name => |name| if (name.len == 0)
                try writer.print("{f} has an empty agent name", .{text_utils.terminalSafe(text)})
            else
                try writer.print(
                    "{f} is not an agent name; agent names are lowercase letters, digits, \"_\", and \"-\", start with a letter or digit, and are at most {d} bytes",
                    .{ text_utils.terminalSafe(name), subagent_domain.max_agent_name_bytes },
                ),
            .too_deep => try writer.print("{f} goes more than {d} agents deep", .{ text_utils.terminalSafe(text), max_agent_depth }),
        }
    }
};

/// Pure: what `text` names as a `fx session` target. Borrows `text`.
/// `error.InvalidSessionId` when the part before the first `/` is not a
/// session id.
pub fn parseSessionTarget(text: []const u8) error{InvalidSessionId}!SessionTarget {
    const slash = std.mem.findScalar(u8, text, '/') orelse return .session;
    var address: AgentAddress = .{ .root = text[0..slash] };
    session_store.validateSessionId(address.root) catch return error.InvalidSessionId;
    var parts = std.mem.splitScalar(u8, text[slash + 1 ..], '/');
    while (parts.next()) |name| {
        if (address.depth == max_agent_depth) return .{ .invalid = .too_deep };
        if (!subagent_domain.validAgentName(name)) return .{ .invalid = .{ .bad_name = name } };
        address.names_buffer[address.depth] = name;
        address.depth += 1;
    }
    return .{ .agent = address };
}

/// What an agent address names: the subagent's own session, or the first
/// name no subagent of `parent` goes by, with the names its subagents do.
/// Strings are borrowed from the arena `resolveAgent` was given.
const AgentLookup = union(enum) {
    found: []const u8,
    missing: struct { parent: []const u8, name: []const u8, names: []const []const u8 },
};

/// Follows `address` from its root session down the names each parent gave
/// its subagent, through each parent's log read without its lock (D37). A
/// name two children took reaches the newer, closed for good or not, so a
/// closed subagent's turns stay readable. A missing root, or one that is a
/// child itself, is `error.SessionNotFound`.
pub fn resolveAgent(store: *Store, arena: Allocator, address: AgentAddress) !AgentLookup {
    // Only `parseSessionTarget` makes one, and it names at least one subagent.
    std.debug.assert(address.depth >= 1);
    var peeked = store.manager.peek(arena, address.root) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => error.SessionNotFound,
        else => err,
    };
    if (peeked.role != .root) return error.SessionNotFound;
    var parent: []const u8 = address.root;
    for (address.names(), 0..) |name, index| {
        const children = peeked.state.children.items;
        const child = (try newestNamed(arena, children, name)) orelse
            return .{ .missing = .{ .parent = parent, .name = name, .names = try agentNames(arena, children) } };
        if (index + 1 == address.depth) return .{ .found = child.id };
        parent = try std.mem.concat(arena, u8, &.{ parent, "/", name });
        peeked = store.manager.peek(arena, child.id) catch |err| return switch (err) {
            error.NotFound, error.InvalidArgument => error.SessionNotFound,
            else => err,
        };
    }
    unreachable;
}

/// The names of the subagents in `children` that are not closed for good,
/// each once, in the order they were first started.
fn agentNames(arena: Allocator, children: []const sm.Child) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (children) |child| {
        const entry = foldedChild(child);
        if (child_state.foldedClosed(entry)) continue;
        const name = (try child_state.foldedName(arena, entry)) orelse continue;
        for (out.items) |known| {
            if (std.mem.eql(u8, known, name)) break;
        } else try out.append(arena, name);
    }
    return out.items;
}

pub const Recovered = struct {
    id: []u8,
    /// Entries in the copy's history; a compaction summary counts as one.
    history_len: usize,
    /// False when a side file could not be copied.
    files_complete: bool,
    /// True when the source's saved permission rules could not be read, so
    /// the copy has none (D72).
    permission_rules_dropped: bool = false,

    pub fn deinit(recovered: *Recovered, alloc: Allocator) void {
        alloc.free(recovered.id);
        recovered.* = undefined;
    }
};

/// `fx session recover` (D15): a new root session copied from `id` up to
/// its last turn that ended before any damage, with a copy of its side
/// files. The source is never changed, and may be held by another process.
/// A v1 session is salvaged as v1's recover salvaged it (D64). Caller owns
/// the result.
pub fn recover(store: *Store, alloc: Allocator, id: []const u8) !Recovered {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    // Line 1 names the session's kind and workspace, however damaged the rest is.
    var first = store.manager.read(sa, id, .start, .forward, 1) catch |err| return switch (err) {
        error.NotFound, error.InvalidArgument => salvageV1(store, alloc, id),
        else => err,
    };
    defer first.deinit();
    if (first.entries.len == 0) return error.SessionNotFound;
    const created = switch (first.entries[0].body orelse return error.InvalidSessionFormat) {
        .session_created => |value| value,
        else => return error.InvalidSessionFormat,
    };
    if (created.role != .root) return error.SessionNotFound;
    const copy = store.manager.openFork(.{ .source = id, .at = .last_good, .workspace = created.workspace, .host = .ask }) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        else => err,
    };
    defer copy.release();
    var restored = try restoreFrom(.{ .store = store, .id = copy.id(), .handle = copy }, alloc, sa, try copy.state(sa), null);
    defer restored.deinit(alloc);
    const copy_id = try alloc.dupe(u8, copy.id());
    errdefer alloc.free(copy_id);
    copy.close() catch |err| debug_trace.logf("session", "event=sessions_v2_recovered_close_failed session={s} err={s}", .{ copy_id, @errorName(err) });
    return .{ .id = copy_id, .history_len = restored.history.len, .files_complete = store.copyFiles(id, copy_id) };
}

/// `fx session recover` on a session only v1 holds (D64). Caller owns the
/// result.
fn salvageV1(store: *Store, alloc: Allocator, id: []const u8) !Recovered {
    var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = store.notice };
    defer conversion.deinit();
    return conversion.salvage(id);
}

pub const Forked = struct {
    id: []u8,
    workspace_root: []u8,
    /// Entries in the fork's history at the fork point.
    history_len: usize,
    /// Subagents the fork took a copy of (D97).
    copied_agents: usize,
    /// False when a side file could not be copied.
    files_complete: bool,

    pub fn deinit(forked: *Forked, alloc: Allocator) void {
        alloc.free(forked.id);
        alloc.free(forked.workspace_root);
        forked.* = undefined;
    }
};

/// `fx session fork`: a new root session copied from root `id` up to its
/// last finished turn, or an empty fork when no turn has finished (D5).
/// Reads the source without its lock, so it works while another fx has it
/// open. Copies the subagents a fork can take (D97), marks the title as a
/// fork (D58), copies the unmoved side files, and closes the fork so a
/// caller can resume it at once. The source is never changed. Caller owns
/// the result.
pub fn forkSession(store: *Store, alloc: Allocator, id: []const u8) !Forked {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const sa = scratch.allocator();
    const peeked = try peekRootForFork(store, sa, id);
    const at: sm.ForkPoint = .{ .turn = latestForkTurn(peeked.state) };
    var state_at = try forkStateAt(store, id, at);
    defer state_at.deinit(store.manager.gpa);
    const workspace = try resolveSessionWorkspace(sa, peeked.workspace, peeked.state.workspace);
    const copies = try copyableChildren(sa, &state_at);
    const copy = try openForkCopy(store, id, at, workspace, copies);
    defer copy.release();
    try markForkTitle(sa, copy, peeked.state.title);
    var restored = try restoreFrom(.{ .store = store, .id = copy.id(), .handle = copy }, alloc, sa, try copy.state(sa), null);
    defer restored.deinit(alloc);
    return finishFork(store, alloc, id, copy, workspace, .{
        .history_len = restored.history.len,
        .copied_agents = copies.len,
    });
}

fn peekRootForFork(store: *Store, sa: Allocator, id: []const u8) !sm.Peeked {
    const peeked = store.manager.peek(sa, id) catch |err| return switch (err) {
        error.NotFound => error.SessionNotFound,
        else => err,
    };
    if (peeked.role != .root) return error.SessionNotFound;
    return peeked;
}

fn forkStateAt(store: *Store, id: []const u8, at: sm.ForkPoint) !sm.State {
    return store.manager.stateAt(id, at) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidForkPoint => error.Corrupt,
        else => err,
    };
}

fn openForkCopy(store: *Store, source: []const u8, at: sm.ForkPoint, workspace: []const u8, children: []const sm.ChildCopy) !sm.Session {
    return store.manager.openFork(.{
        .source = source,
        .at = at,
        .workspace = workspace,
        .host = .ask,
        .children = children,
    }) catch |err| return switch (err) {
        error.NotFound, error.ChildSession => error.SessionNotFound,
        error.InvalidForkPoint => error.Corrupt,
        else => err,
    };
}

/// The children of `state` a fork can copy, each as its newest work stood
/// at the fork point. Caller owns nothing; the slice lives in `sa`.
fn copyableChildren(sa: Allocator, state: *const sm.State) ![]sm.ChildCopy {
    var copies: std.ArrayList(sm.ChildCopy) = .empty;
    for (state.children.items) |child| {
        const entry = foldedChild(child);
        if (!child_state.copyableAtFork(entry)) continue;
        try copies.append(sa, try child_state.forkCopy(sa, entry));
    }
    return copies.toOwnedSlice(sa);
}

/// Sets the fork's title to the source's, marked once as a fork (D58).
fn markForkTitle(sa: Allocator, copy: sm.Session, raw_title: ?[]const u8) !void {
    const title = (try decodeOptionalTitle(sa, raw_title)) orelse return;
    const encoded = try jsonString(sa, try forkTitle(sa, title));
    _ = try copy.append(&.{.{ .set = .{ .key = .title, .value = encoded } }});
}

fn finishFork(store: *Store, alloc: Allocator, source: []const u8, copy: sm.Session, workspace: []const u8, counts: struct { history_len: usize, copied_agents: usize }) !Forked {
    const copy_id = try alloc.dupe(u8, copy.id());
    errdefer alloc.free(copy_id);
    const owned_workspace = try alloc.dupe(u8, workspace);
    errdefer alloc.free(owned_workspace);
    const files_complete = store.copyFiles(source, copy_id);
    copy.close() catch |err| debug_trace.logf("session", "event=sessions_v2_fork_close_failed session={s} err={s}", .{ copy_id, @errorName(err) });
    return .{
        .id = copy_id,
        .workspace_root = owned_workspace,
        .history_len = counts.history_len,
        .copied_agents = counts.copied_agents,
        .files_complete = files_complete,
    };
}

/// The turn a fork at the source's current state keeps: the last turn that
/// ended. An open turn ends the one before it, so 0 means before the first.
fn latestForkTurn(state: sm.State) u64 {
    if (state.committed + state.interrupted == 0) return 0;
    if (state.open_turn) |open| return if (open > 0) open - 1 else 0;
    return state.last_turn;
}

/// The fork's workspace: the source's own when it saved a non-empty one,
/// else the one its first line names. Borrows from its arguments and `arena`.
fn resolveSessionWorkspace(arena: Allocator, line1_workspace: []const u8, state_workspace: ?[]const u8) ![]const u8 {
    const raw = state_workspace orelse return line1_workspace;
    const saved = decodeSavedText(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return line1_workspace,
    };
    if (saved.len == 0) return line1_workspace;
    return saved;
}

/// The text a `set` title, workspace, client prompt or language value
/// holds, read only from a JSON string (`json_decode.Text`). Strings are in
/// `a` or `raw`.
fn decodeSavedText(a: Allocator, raw: []const u8) ![]const u8 {
    return (try json_decode.parseFromSliceLeaky(json_decode.Text, a, raw, .{})).text;
}

/// The saved title as text, or null when there is none or it cannot be read.
fn decodeOptionalTitle(arena: Allocator, raw_title: ?[]const u8) error{OutOfMemory}!?[]const u8 {
    const raw = raw_title orelse return null;
    return decodeSavedText(arena, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

pub const Doctor = struct {
    /// Saved root sessions.
    sessions: usize = 0,
    /// The most recently updated one.
    latest: ?[]u8 = null,
    /// Sessions whose log was checked, up to the limit.
    checked: usize = 0,
    /// Checked sessions with a damaged line or a stale snapshot.
    damaged: std.ArrayList([]u8) = .empty,
    /// Sessions within the limit whose check the caller's stop cut short or
    /// never started, with no damage found in what was read.
    unfinished: usize = 0,
    /// The caller's stop ended the scan of the sessions an older fx saved,
    /// so `unconverted`, `keeps_left_out`, and `kept_children` count only
    /// the folders read before it.
    v1_incomplete: bool = false,
    /// Side folders removed because their session is gone.
    removed: usize = 0,
    /// Side folders whose session is gone that `fx doctor --fix` would
    /// remove; counted only when the sweep does not remove.
    removable: usize = 0,
    /// Side folders with no session that could not be removed.
    kept: usize = 0,
    /// Roots an older fx saved that v2 does not hold yet; each converts
    /// when it is first opened (D73).
    unconverted: usize = 0,
    /// v1 folders of converted sessions and subagents, kept subagents among
    /// them, that keep something their copy left out (D56, D62).
    keeps_left_out: usize = 0,
    /// Those of them that can't be converted, among the checked ones.
    stuck: std.ArrayList(Stuck) = .empty,
    /// Each v1 subagent no conversion takes, kept as it is (D88).
    kept_children: []KeptChild = &.{},

    pub const Stuck = struct {
        id: []u8,
        /// The file and the reason the conversion refuses it.
        reason: []u8,
        /// What `fx session recover` copies of it.
        recover: enum { without_rules, good_turns, nothing },
    };

    pub fn deinit(report: *Doctor, alloc: Allocator) void {
        if (report.latest) |id| alloc.free(id);
        for (report.damaged.items) |id| alloc.free(id);
        report.damaged.deinit(alloc);
        for (report.stuck.items) |stuck| {
            alloc.free(stuck.id);
            alloc.free(stuck.reason);
        }
        report.stuck.deinit(alloc);
        freeKeptChildren(alloc, report.kept_children);
        report.* = undefined;
    }
};

/// A side folder younger than this may belong to a new session whose first
/// turn has not created its log yet (D36).
const orphan_min_age_ms: i64 = 24 * std.time.ms_per_hour;

/// What `fx doctor` does with a side folder whose session is gone.
pub const OrphanSweep = enum {
    /// Counts it as removable: plain `fx doctor`.
    count,
    /// Removes it: `fx doctor --fix`.
    remove,
};

/// `fx doctor` on v2 (D36): verifies up to `limit` sessions and finds side
/// folders whose session is gone, counting or removing them as `orphans`
/// says. Rebuilds nothing. Caller owns the report.
pub fn doctor(store: *Store, alloc: Allocator, limit: usize, now_ms: i64, orphans: OrphanSweep) !Doctor {
    return doctorWith(store, alloc, .{ .limit = limit, .now_ms = now_ms, .orphans = orphans });
}

pub const DoctorOptions = struct {
    /// The most sessions whose log is checked.
    limit: usize,
    now_ms: i64,
    orphans: OrphanSweep,
    /// `hash` reads every blob; `exists` only checks that each is a file.
    blobs: @FieldType(sm.VerifyOptions, "blobs") = .hash,
    /// When it says stop, the session being checked and the ones after it
    /// are counted in `Doctor.unfinished`, not checked.
    stop: ?sm.Stop = null,
    /// When it says halt, as after a hang-up or an ending signal, doctor
    /// changes nothing more: the orphan sweep is skipped, or ends before its
    /// next removal. Doctor's deadline sets `stop` but not `halt`, so
    /// `--fix` past the deadline still removes.
    halt: ?sm.Stop = null,
    /// Told before each session's check, with how many are done and how
    /// many will be checked, so a long check can show where it is.
    progress: ?Progress = null,

    pub const Progress = struct {
        context: *anyopaque,
        report: *const fn (context: *anyopaque, done: usize, total: usize) void,
    };

    fn stopRequested(options: DoctorOptions) bool {
        return sm.Stop.now(options.stop);
    }

    fn tell(options: DoctorOptions, done: usize, total: usize) void {
        const progress = options.progress orelse return;
        progress.report(progress.context, done, total);
    }
};

/// `doctor`, with the blob check, stop, and progress `options` choose.
pub fn doctorWith(store: *Store, alloc: Allocator, options: DoctorOptions) !Doctor {
    var report: Doctor = .{};
    errdefer report.deinit(alloc);
    var latest_ms: u64 = 0;
    // The sessions to check, listed first so progress can say how many.
    var to_check: std.ArrayList([]u8) = .empty;
    defer {
        for (to_check.items) |id| alloc.free(id);
        to_check.deinit(alloc);
    }
    var cursor: ?sm.ListCursor = null;
    while (true) {
        var page = try store.manager.list(alloc, .all, cursor, list_page_size);
        defer page.deinit();
        for (page.items) |item| {
            if (item.role != .root) continue;
            report.sessions += 1;
            if (report.latest == null or item.updated_ms > latest_ms) {
                const id = try alloc.dupe(u8, item.id);
                if (report.latest) |old| alloc.free(old);
                report.latest = id;
                latest_ms = item.updated_ms;
            }
            if (to_check.items.len == options.limit) continue;
            try to_check.ensureUnusedCapacity(alloc, 1);
            to_check.appendAssumeCapacity(try alloc.dupe(u8, item.id));
        }
        cursor = page.next orelse break;
    }
    for (to_check.items, 0..) |id, done| {
        options.tell(done, to_check.items.len);
        if (options.stopRequested()) {
            debug_trace.logf("session", "event=sessions_v2_doctor_skipped session={s}", .{id});
            report.unfinished += 1;
            continue;
        }
        const verified = store.manager.verifyWith(id, .{ .blobs = options.blobs, .stop = options.stop }) catch |err| switch (err) {
            error.NotFound => {
                report.checked += 1;
                continue;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report.checked += 1;
                debug_trace.logf("session", "event=sessions_v2_doctor_unreadable session={s} err={s}", .{ id, @errorName(err) });
                try report.damaged.append(alloc, try alloc.dupe(u8, id));
                continue;
            },
        };
        // What the check read before it stopped still reports damage.
        const damaged = verified.damaged_at != null or verified.bad_snapshots > 0 or verified.bad_blobs > 0;
        if (damaged) try report.damaged.append(alloc, try alloc.dupe(u8, id));
        if (verified.stopped_at != null and !damaged) {
            debug_trace.logf("session", "event=sessions_v2_doctor_stopped session={s} at={d}", .{ id, verified.stopped_at.? });
            report.unfinished += 1;
        } else report.checked += 1;
    }
    options.tell(to_check.items.len, to_check.items.len);
    const limit = options.limit -| report.unfinished;
    try doctorV1(store, alloc, &report, limit, options.stop);
    var kept_complete = true;
    report.kept_children = try keptChildrenUntil(store, alloc, options.stop, &kept_complete);
    if (!kept_complete) report.v1_incomplete = true;
    for (report.kept_children) |child| report.keeps_left_out += @intFromBool(child.keeps);
    if (sm.Stop.now(options.halt)) {
        debug_trace.logf("session", "event=sessions_v2_orphan_sweep_halted", .{});
        return report;
    }
    try store.sweepFiles(alloc, &report, options.now_ms, options.orphans, options.halt);
    return report;
}

/// Counts the roots an older fx saved that v2 does not hold yet, and names
/// each checked one that can't be converted with what `fx session recover`
/// copies of it (D73). Reads only; a busy family is left out.
fn doctorV1(store: *Store, alloc: Allocator, report: *Doctor, limit: usize, stop: ?sm.Stop) !void {
    var complete = true;
    defer if (!complete) {
        report.v1_incomplete = true;
    };
    const roots = v1_conversion.rootIdsUntil(alloc, store.home, stop, &complete) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("session", "event=doctor_v1_unlisted err={s}", .{@errorName(err)});
            return;
        },
    };
    defer {
        for (roots) |root| root.deinit(alloc);
        alloc.free(roots);
    }
    for (roots) |root| {
        if (sm.Stop.now(stop)) {
            debug_trace.logf("session", "event=doctor_v1_stopped session={s}", .{root.id});
            complete = false;
            break;
        }
        if (store.manager.peek(alloc, root.id)) |peeked_value| {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const a = scratch.allocator();
            if (try parseV1Source(a, peeked.state.v1_source)) |source| {
                if (source.keeps()) report.keeps_left_out += 1;
            }
            for (peeked.state.children.items) |child| {
                const present = v1_conversion.hasFolder(store.home, child.id) catch |err| {
                    debug_trace.logf("session", "event=doctor_v1_child_unread session={s} err={s}", .{ child.id, @errorName(err) });
                    continue;
                };
                if (!present) continue;
                const child_state_value = store.manager.peek(a, child.id) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        debug_trace.logf("session", "event=doctor_v1_child_unread session={s} err={s}", .{ child.id, @errorName(err) });
                        continue;
                    },
                };
                if (try parseV1Source(a, child_state_value.state.v1_source)) |source| {
                    if (source.keeps()) report.keeps_left_out += 1;
                }
            }
            continue;
        } else |err| switch (err) {
            error.NotFound, error.InvalidArgument => {},
            error.OutOfMemory => return err,
            else => continue,
        }
        report.unconverted += 1;
        if (report.checked == limit) continue;
        report.checked += 1;
        try report.stuck.ensureUnusedCapacity(alloc, 1);
        if (root.unreadable) |why| {
            report.stuck.appendAssumeCapacity(try stuckRoot(alloc, root.id, why, .nothing));
            continue;
        }
        if (try checkV1(store, alloc, root.id)) |stuck| report.stuck.appendAssumeCapacity(stuck);
    }
}

fn stuckRoot(alloc: Allocator, id: []const u8, reason: []const u8, recover_kind: @FieldType(Doctor.Stuck, "recover")) !Doctor.Stuck {
    const owned_id = try alloc.dupe(u8, id);
    errdefer alloc.free(owned_id);
    return .{ .id = owned_id, .reason = try alloc.dupe(u8, reason), .recover = recover_kind };
}

/// Null when `root_id`'s family converts, or is busy.
fn checkV1(store: *Store, alloc: Allocator, root_id: []const u8) !?Doctor.Stuck {
    store.problem = .{};
    var v1 = try session_store.Store.initReadOnlyFromHome(alloc, store.home, "/");
    defer v1.deinit(alloc);
    var locks = v1_conversion.lockFamily(alloc, &v1, root_id, 0, &store.problem) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.SessionBusy, error.SessionNotFound => return null,
        error.InvalidSessionFormat => return try stuckRoot(alloc, root_id, store.problem.text(), .nothing),
        // A member folder others can write: `problem` names it and its fix (D61).
        else => return try stuckRoot(alloc, root_id, if (store.problem.len > 0) store.problem.text() else @errorName(err), .nothing),
    };
    defer locks.release();
    for (locks.members.items) |*locked| {
        var member = v1_conversion.readMember(alloc, &v1, locked, &store.problem, .required) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => break,
        };
        member.deinit();
    } else return null;
    var reason: [v1_conversion.Problem.capacity]u8 = undefined;
    const why = if (store.problem.len > 0) store.problem.text() else "its folder can't be read";
    @memcpy(reason[0..why.len], why);
    // What `recover` would copy, read in the order its salvage reads: a
    // root that reads whole is not salvaged at all.
    const root = &locks.members.items[0];
    const recover_kind: @FieldType(Doctor.Stuck, "recover") = kind: {
        store.problem = .{};
        if (v1_conversion.readMember(alloc, &v1, root, &store.problem, .required)) |whole| {
            var read = whole;
            read.deinit();
            break :kind .nothing;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        if (v1_conversion.readMember(alloc, &v1, root, &store.problem, .drop_unreadable)) |whole| {
            var read = whole;
            read.deinit();
            break :kind .without_rules;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        if (v1_conversion.readSalvage(alloc, &v1, root, &store.problem)) |salvaged| {
            var read = salvaged;
            read.deinit();
            break :kind .good_turns;
        } else |err| if (err == error.OutOfMemory) return err;
        break :kind .nothing;
    };
    return try stuckRoot(alloc, root_id, reason[0..why.len], recover_kind);
}

// ---------------------------------------------------------------------------
// Session: one per open session

/// Settings a new session starts with; held in memory until its first turn.
pub const Seed = struct {
    preferences: session_codec.DurableSessionPreferences,
    language: types.ConversationLanguage,
    permission_state: session_permission_state.State,
    /// A child's instructions, kept in its own `prefs` (D34); roots leave
    /// it empty.
    instructions: []const u8 = "",
};

pub const Target = union(enum) {
    id: []const u8,
    /// The newest updated root session in the workspace.
    last,
    /// The session this host last worked in, in the workspace (`fx -c`, D104).
    last_opened,
};

/// What resume gives back. Owns everything; free with `deinit`.
pub const Restored = struct {
    history: []types.HistoryTurn,
    language: types.ConversationLanguage,
    preferences: ?session_codec.DurableSessionPreferences = null,
    permission_state: ?session_permission_state.State = null,
    /// The stored title, generated or chosen by the user.
    title: ?[]u8 = null,
    created_at_ms: i64,
    updated_at_ms: i64 = 0,

    pub fn deinit(restored: *Restored, alloc: Allocator) void {
        types.freeHistoryTurnSlice(alloc, restored.history);
        if (restored.title) |value| alloc.free(value);
        if (restored.preferences) |*value| value.deinit(alloc);
        if (restored.permission_state) |*value| value.deinit(alloc);
        restored.* = undefined;
    }
};

/// A resumed session as v1's state. Owns everything; free with `deinit`.
pub const Resumed = struct {
    state: session_codec.DurableSessionState,
    title: ?[]u8,

    pub fn deinit(resumed: *Resumed, alloc: Allocator) void {
        resumed.state.deinit(alloc);
        if (resumed.title) |value| alloc.free(value);
        resumed.* = undefined;
    }
};

/// A session's blobs as fx's stores reach them (D44), shared by every
/// capability over the session, including the copies a background reader or
/// a running command keeps. It lives until the last holder releases it.
/// Once the session closes it stores nothing more; reads go to the
/// process's manager, which outlives every session.
///
/// Locks: `life` is held through each store, so a close waits for one in
/// flight; `mutex` guards only the counts and lists. Neither is taken while
/// the other is wanted, and no store takes the session's own lock.
const BlobHost = struct {
    alloc: Allocator,
    store: *Store,
    /// The session's id, owned.
    id: []u8,
    life: std.Io.Mutex = .init,
    /// The open session; null once it closed.
    session: ?sm.Session,
    mutex: std.Io.Mutex = .init,
    /// One write of the session at a time. `Session.write` holds it from
    /// taking the due records until it clears them, so two writes on
    /// different threads, such as main's compaction line and a subagent's
    /// finish line, never take the same records
    /// (`tests/tla/session/SessionWrite.tla` NoStaleRemoval, ListedOnce).
    /// Taken before `life` and `mutex`, and never while holding either.
    write_lock: std.Io.Mutex = .init,
    refs: usize = 1,
    /// Blobs stored since the last item that lists them (D44).
    pending: std.ArrayList(Hash) = .empty,
    /// A moved session's old side-file names, as `{folder}/{name}`, to their
    /// blobs (D47). Set while the session opens; read-only after.
    moved: collections.StringArrayMap(Hash) = .empty,
    /// The compactor's records by name (D50), loaded on open and kept
    /// since; `mutex` guards them.
    records: collections.StringArrayMap(Hash) = .empty,
    /// Records kept since the last `compaction_records` line, which the
    /// next one lists.
    records_added: std.ArrayList(Hash) = .empty,
    /// Counts record changes, so a line written while another record
    /// arrives leaves the map due again.
    records_generation: u64 = 0,
    records_written: u64 = 0,

    const Hash = session_child_store.Blobs.Hash;

    const vtable: session_child_store.Blobs.VTable = .{
        .put = put,
        .put_file = putFile,
        .put_record = putRecord,
        .record_names = recordNames,
        .resolve = resolve,
        .get = get,
        .path = path,
        .retain = retain,
        .release = release,
    };

    fn create(alloc: Allocator, store: *Store, handle: sm.Session) !*BlobHost {
        const host = try alloc.create(BlobHost);
        errdefer alloc.destroy(host);
        host.* = .{ .alloc = alloc, .store = store, .id = try alloc.dupe(u8, handle.id()), .session = handle };
        return host;
    }

    fn blobs(host: *BlobHost) session_child_store.Blobs {
        return .{ .ctx = host, .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *BlobHost {
        return @ptrCast(@alignCast(ctx));
    }

    /// The session is closing: waits for a store in flight, then refuses
    /// new ones. Blobs stored but never listed stay unreachable from a fork,
    /// so the trace counts them.
    fn detach(host: *BlobHost) void {
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        host.session = null;
        host.life.unlock(io);
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        if (host.pending.items.len > 0) debug_trace.logf("session", "event=sessions_v2_blobs_unlisted session={s} count={d}", .{ host.id, host.pending.items.len });
        if (host.records_generation != host.records_written) debug_trace.logf("session", "event=sessions_v2_records_unlisted session={s} count={d}", .{ host.id, host.records_added.items.len });
    }

    /// A page of the session's log for a reader that holds the host: through
    /// the open session, or through the process's manager once it closed.
    /// A close waits for a read in flight, as it waits for a store.
    fn readLog(host: *BlobHost, sa: Allocator, from_cursor: sm.From, direction: sm.Direction, limit: usize) !sm.Page {
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        if (host.session) |handle| return handle.read(sa, from_cursor, direction, limit);
        return host.store.manager.read(sa, host.id, from_cursor, direction, limit);
    }

    fn put(ctx: *anyopaque, bytes: []const u8) session_child_store.BlobError!Hash {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlob(bytes) catch |err| return host.storeFailed(err);
        try host.remember(hash);
        return hash;
    }

    fn putFile(ctx: *anyopaque, file: std.Io.File, len: u64) session_child_store.BlobError!Hash {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlobFile(file, len) catch |err| return host.storeFailed(err);
        try host.remember(hash);
        return hash;
    }

    fn putRecord(ctx: *anyopaque, name: []const u8, bytes: []const u8) session_child_store.RecordError!void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.life.lockUncancelable(io);
        defer host.life.unlock(io);
        const handle = host.session orelse return error.BlobStoreClosed;
        const hash = handle.putBlob(bytes) catch |err| {
            // A session an earlier fault failed takes no more writes (D40),
            // so this compaction can say only what the first one said: reopen.
            if (handle.failedCause() != null) return error.SessionPersistenceUncertain;
            return host.storeFailed(err);
        };
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        try host.records_added.ensureUnusedCapacity(host.alloc, 1);
        if (host.records.getPtr(name)) |known| {
            known.* = hash;
        } else {
            const key = try host.alloc.dupe(u8, name);
            errdefer host.alloc.free(key);
            try host.records.put(host.alloc, key, hash);
        }
        host.records_added.appendAssumeCapacity(hash);
        host.records_generation += 1;
    }

    /// Every record's name, then a moved session's old tool-results names
    /// that no record replaced (D47, D50).
    fn recordNames(ctx: *anyopaque, arena: Allocator) session_child_store.BlobError![]const []const u8 {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        var names: std.ArrayList([]const u8) = .empty;
        try names.ensureTotalCapacity(arena, host.records.count() + host.moved.count());
        for (host.records.keys()) |name| names.appendAssumeCapacity(try arena.dupe(u8, name));
        // `movedFolder(.tool_results)`'s names.
        const prefix = "tool-results/";
        var moved = host.moved.keyIterator();
        while (moved.next()) |key| {
            if (!std.mem.startsWith(u8, key.*, prefix)) continue;
            const name = key.*[prefix.len..];
            if (host.records.contains(name)) continue;
            names.appendAssumeCapacity(try arena.dupe(u8, name));
        }
        return names.items;
    }

    /// The records map as JSON and the records it adds, when it changed
    /// since the last line that recorded it (D50); in `a`.
    fn recordsDue(host: *BlobHost, a: Allocator) error{OutOfMemory}!?RecordsDue {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        if (host.records_generation == host.records_written) return null;
        var map: collections.StringArrayMap([]const u8) = .empty;
        try map.ensureTotalCapacity(a, host.records.count());
        for (host.records.keys(), host.records.values()) |name, *hash| map.putAssumeCapacity(name, try a.dupe(u8, hash));
        var json: std.Io.Writer.Allocating = .init(a);
        text_utils.writeJsonCompact(map, &json.writer) catch return error.OutOfMemory;
        return .{ .map_json = json.written(), .added = try a.dupe(Hash, host.records_added.items), .generation = host.records_generation };
    }

    /// A durable line now records `due`: its records are listed, and the map
    /// is current unless a record arrived since.
    fn recordsWritten(host: *BlobHost, due: RecordsDue) void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.records_added.replaceRangeAssumeCapacity(0, due.added.len, &.{});
        host.records_written = due.generation;
    }

    const RecordsDue = struct { map_json: []const u8, added: []const Hash, generation: u64 };

    fn storeFailed(host: *BlobHost, err: sm.AppendError) session_child_store.BlobError {
        // A body is stored only while the session is on disk (D44).
        if (err == error.InvalidTransition) debug_trace.logf("session", "event=sessions_v2_body_before_turn session={s}", .{host.id});
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.BlobTooLarge,
            error.SessionClosed => error.BlobStoreClosed,
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.AccessDenied => error.AccessDenied,
            error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
            error.FileTooBig => error.FileTooBig,
            error.InvalidArgument, error.InvalidTransition, error.Io => error.BlobStoreFailed,
        };
    }

    fn remember(host: *BlobHost, hash: Hash) error{OutOfMemory}!void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        for (host.pending.items) |*known| if (std.mem.eql(u8, known, &hash)) return;
        try host.pending.append(host.alloc, hash);
    }

    /// The pending blobs, in `a`.
    fn pendingCopy(host: *BlobHost, a: Allocator) error{OutOfMemory}![]Hash {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        return a.dupe(Hash, host.pending.items);
    }

    /// Forgets pending blobs a durable line now lists.
    fn listed(host: *BlobHost, hashes: []const Hash) void {
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        for (hashes) |*hash| {
            for (host.pending.items, 0..) |*known, index| {
                if (!std.mem.eql(u8, known, hash)) continue;
                _ = host.pending.orderedRemove(index);
                break;
            }
        }
    }

    fn resolve(ctx: *anyopaque, kind: session_child_store.ManagedChildKind, name: []const u8) session_child_store.BlobError!Hash {
        const host = from(ctx);
        if (artifact_digest.blobHash(name)) |hash| return hash[0..artifact_digest.blob_hex_bytes].*;
        if (kind == .tool_results) {
            const io = io_mod.getIo();
            host.mutex.lockUncancelable(io);
            defer host.mutex.unlock(io);
            if (host.records.get(name)) |hash| return hash;
        }
        const folder = movedFolder(kind) orelse return error.BlobNotFound;
        var key_buffer: [movedKeyMax]u8 = undefined;
        const key = std.mem.print(&key_buffer, "{s}/{s}", .{ folder, name }) catch return error.BlobNotFound;
        return host.moved.get(key) orelse error.BlobNotFound;
    }

    fn get(ctx: *anyopaque, alloc: Allocator, hash: []const u8, max_bytes: usize) session_child_store.BlobError![]u8 {
        const host = from(ctx);
        const bytes = host.store.manager.getBlob(alloc, host.id, hash) catch |err| return blobReadFailed(err);
        if (bytes.len > max_bytes) {
            alloc.free(bytes);
            return error.BlobTooLarge;
        }
        return bytes;
    }

    fn path(ctx: *anyopaque, alloc: Allocator, hash: []const u8) session_child_store.BlobError![]u8 {
        const host = from(ctx);
        return host.store.manager.blobPath(alloc, host.id, hash) catch |err| blobReadFailed(err);
    }

    fn blobReadFailed(err: sm.BlobError) session_child_store.BlobError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidArgument, error.NotFound => error.BlobNotFound,
            error.Corrupt => error.BlobDamaged,
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.AccessDenied => error.AccessDenied,
            error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
            error.FileTooBig => error.FileTooBig,
            error.Io => error.BlobStoreFailed,
        };
    }

    fn retain(ctx: *anyopaque) void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        defer host.mutex.unlock(io);
        host.refs += 1;
    }

    fn release(ctx: *anyopaque) void {
        const host = from(ctx);
        const io = io_mod.getIo();
        host.mutex.lockUncancelable(io);
        host.refs -= 1;
        const last = host.refs == 0;
        host.mutex.unlock(io);
        if (!last) return;
        var keys = host.moved.keyIterator();
        while (keys.next()) |key| host.alloc.free(key.*);
        host.moved.deinit(host.alloc);
        for (host.records.keys()) |name| host.alloc.free(name);
        host.records.deinit(host.alloc);
        host.records_added.deinit(host.alloc);
        host.pending.deinit(host.alloc);
        host.alloc.free(host.id);
        host.alloc.destroy(host);
    }
};

/// The side-folder layout an older session kept each kind of body in, as
/// `session_child_store` routes it; the key prefix of its moved names (D47).
fn movedFolder(kind: session_child_store.ManagedChildKind) ?[]const u8 {
    return switch (kind) {
        .tool_results => "tool-results",
        .command_artifacts => "logs/commands",
        .browser_artifacts => "artifacts/web-fetch",
        else => null,
    };
}

/// A moved name's key: a folder of a few bytes and a handle of at most 160.
const movedKeyMax = 256;

/// Whether the session `fx -c` opens in `workspace` left its newest turn
/// unfinished: still open, or ended by a crash or a closed window. A session
/// another fx has open is working, not interrupted. Reads the index, the
/// session's lock, and its log tail, and writes nothing.
pub fn hasInterruptedTurn(store: *Store, alloc: Allocator, workspace: []const u8) bool {
    const id = (store.manager.lastOpened(alloc, workspace, .app) catch return false) orelse return false;
    defer alloc.free(id);
    if (store.manager.isBusy(id) catch true) return false;
    var peeked = store.manager.peek(alloc, id) catch return false;
    defer peeked.deinit(alloc);
    const state = peeked.state;
    // A turn the person cancelled is not one to continue, even before a
    // reopen ends it (D108).
    if (state.open_turn != null) return !state.open_turn_cancelling;
    const last = state.last_interrupted orelse return false;
    return last.turn == state.last_turn and (last.reason == .crash or last.reason == .closed);
}

/// The sessions with an open v2 turn in this process, for the closer. Each
/// links itself through `open_node`, so registering never allocates. A
/// session takes this lock after its own; the closer takes it first and waits
/// on each session's mutex and on the blob write lock only `io_mod.close_wait_ms`,
/// so the two cannot deadlock. Below the write lock, the append still takes the
/// session manager's own lock and the blob host's mutex, which this module does
/// not bound.
var open_registry_mutex: std.Io.Mutex = .init;
var open_registry: std.DoublyLinkedList = .{};

fn registerOpenTurn(session: *Session) void {
    const io = io_mod.getIo();
    open_registry_mutex.lockUncancelable(io);
    defer open_registry_mutex.unlock(io);
    if (session.open_registered) return;
    open_registry.append(&session.open_node);
    session.open_registered = true;
}

fn unregisterOpenTurn(session: *Session) void {
    const io = io_mod.getIo();
    open_registry_mutex.lockUncancelable(io);
    defer open_registry_mutex.unlock(io);
    if (!session.open_registered) return;
    open_registry.remove(&session.open_node);
    session.open_node = .{};
    session.open_registered = false;
}

/// Marks every open v2 turn in this process as closed by fx's close, for the
/// closer in `src/core/agent/runtime/closer.zig`. A turn the person cancelled
/// gets its cancel mark first, every such turn within one shared wait of at
/// most `io_mod.close_wait_ms`, and no close mark (D108,
/// `tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel). Every other turn
/// gets one `turn_closing` item and stays open, so a worker that still writes
/// after the mark continues it. A session the closer cannot lock in time is
/// skipped and traced. Returns how many turns it marked as closed.
pub fn closeOpenTurns() usize {
    const io = io_mod.getIo();
    closing_marks.store(true, .seq_cst);
    // Before the registry lock, which the marker's scan takes.
    const deadline = io_mod.awakeMilliTimestamp() + @as(i64, @intCast(io_mod.close_wait_ms));
    if (!cancel_marker.waitMarked(markCancelledTurns, deadline)) {
        debug_trace.logf("session", "event=sessions_v2_cancel_marks_missing reason=deadline", .{});
    }
    if (!io_mod.lockWithin(&open_registry_mutex, io_mod.close_wait_ms)) {
        debug_trace.logf("session", "event=sessions_v2_closing_skipped reason=registry_busy", .{});
        return 0;
    }
    defer open_registry_mutex.unlock(io);
    var marked: usize = 0;
    var node = open_registry.first;
    while (node) |current| : (node = current.next) {
        // The node is a `Session` field, so the session's alignment holds;
        // on wasm32 the node alone has less.
        const session: *Session = @alignCast(@fieldParentPtr("open_node", current));
        if (session.markClosing()) marked += 1;
    }
    return marked;
}

/// Set once fx starts closing, so a test that defers the cancel marks to the
/// close (`write_test_controls.cancelMarkDeferred`) gets them written then.
var closing_marks: std.atomic.Value(bool) = .init(false);

/// Wakes the cancel marker after a host set an open turn's cancel flag
/// (`Session.watchCancel`). Async-signal-safe, so `fx ask`'s SIGINT handler
/// calls it, and it never waits on the disk, so the input threads do (D108).
pub fn wakeCancelMarker() void {
    cancel_marker.wake();
}

/// The cancel marker's scan: writes the mark of every registered open turn
/// whose host flag says the person cancelled it. Takes no session lock it
/// would wait for, because a session takes the registry lock while it holds
/// its own: one it cannot lock now counts as missing, and the marker tries
/// again. A close without a marker runs it on its own thread, so even the
/// registry lock is waited for only `io_mod.close_wait_ms`. Returns how many
/// still lack their mark, or 1 when the registry stayed busy.
fn markCancelledTurns() usize {
    const io = io_mod.getIo();
    if (!io_mod.lockWithin(&open_registry_mutex, io_mod.close_wait_ms)) return 1;
    defer open_registry_mutex.unlock(io);
    var missing: usize = 0;
    var node = open_registry.first;
    while (node) |current| : (node = current.next) {
        // The node is a `Session` field, so the session's alignment holds;
        // on wasm32 the node alone has less.
        const session: *Session = @alignCast(@fieldParentPtr("open_node", current));
        if (session.markCancelled() == .busy) missing += 1;
    }
    return missing;
}

pub const Session = struct {
    alloc: Allocator,
    store: *Store,
    handle: sm.Session,
    /// `~/.fx/session-files/{id}`, owned: where an older session kept its
    /// side files, read once by the move (D47).
    files_path: []u8,
    /// The session's blobs, shared with every capability over it (D44).
    host: *BlobHost,
    capability: ?session_child_store.SessionChildCapability = null,
    /// Serializes this adapter's own state; the manager's Session is
    /// thread-safe on its own.
    mutex: std.Io.Mutex = .init,
    /// Encodings of the open turn's pieces already appended, in order.
    streamed: std.ArrayList([]u8) = .empty,
    /// Result files the open turn's stream wrote, by call id; both owned.
    stored_results: collections.StringArrayMap([]u8) = .empty,
    /// Ids of the open turn's calls already saved as running (D28), owned.
    running: std.ArrayList([]u8) = .empty,
    /// Prompt images saved as blobs (D89), digest to blob path, both owned.
    /// The store deletes no blob of a live session, so an entry stays true,
    /// and every copy of a turn the host passes encodes its images alike.
    prompt_blobs: collections.StringArrayMap([]u8) = .empty,
    /// The workspace captures of the current capture turn and of the ended
    /// one waiting for its commit, each with its token, in the order saved
    /// (D98). Each turn's stay until its `commitTurnWithCaptures` lands or
    /// a later `beginCaptureTurn` drops them; a fresh turn after a
    /// supersede writes its starts again.
    captures: std.ArrayList(Capture) = .empty,
    /// The token of the current capture turn (`CaptureTurn`), drawn from
    /// `capture_turns`; 0 when no capture turn is open.
    capture_turn: u64 = 0,
    /// The token of a turn whose end capture was taken and whose commit
    /// has not landed when the next turn began (`beginCaptureTurnKeeping`):
    /// its captures stay held for its own commit. 0 when none waits; at
    /// most one does.
    ended_turn: u64 = 0,
    /// The capture token whose turn is open on disk, set by the write that
    /// opens it; 0 when that write belonged to no capture turn, such as a
    /// commit of an earlier turn. Only this turn takes `captures` (D98).
    turn_token: u64 = 0,
    /// The open turn is one a failed turn left behind: the next write
    /// closes it as superseded instead of continuing it (D98).
    turn_stale: bool = false,
    turn_open: bool = false,
    /// The open turn already carries a `turn_closing` mark (`markClosing`).
    turn_closing_marked: bool = false,
    /// The host's flag that says the person cancelled the open turn, set
    /// once by `watchCancel`; the host clears it before it opens the next
    /// turn. Atomic, because the cancel marker reads it before it takes this
    /// session's lock.
    cancel_intent: std.atomic.Value(?*const std.atomic.Value(bool)) = .init(null),
    /// The host's flag that this session sets once the open turn's cancel
    /// mark is synced, so the host may say "Cancelled"
    /// (`watchCancelSynced`). Atomic, as `cancel_intent` is.
    cancel_synced: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null),
    /// This session holds the cancel marker (`watchCancel`) until it ends.
    watches_cancel: bool = false,
    /// The open turn carries its `turn_cancelling` mark, or the mark's
    /// write failed and was traced; either way nothing writes it again
    /// (D108).
    turn_cancel_marked: bool = false,
    /// The close reached this session (`markClosing`): from then on, until
    /// fx exits, `admit` refuses every end of a turn that did not
    /// complete, but the close's own, as it does for every session once the
    /// close began its marks (`close_latch.marksBegan`). Set and read only
    /// with `host.write_lock` held, which every write of the session holds,
    /// and never cleared.
    closing: bool = false,
    /// A completed turn's commit runs (`commitTurnLocked`): the end it
    /// writes for the open turn it closes first, a supersede, is part of
    /// saving the completed turn, which a close never holds back. Set and
    /// read only with `mutex` held, which every write that ends a turn holds.
    commit_completes: bool = false,
    /// Links this session into `open_registry` while its turn is open.
    /// Guarded by `open_registry_mutex`.
    open_node: std.DoublyLinkedList.Node = .{},
    open_registered: bool = false,
    /// Highest turn number started; the manager numbers turns the same way.
    last_turn: u64 = 0,
    /// The continuation under way, if any, owned: set by
    /// `setContinuesYielded`, cleared when its turn commits or fx gives it
    /// up (`endFailedContinuation`).
    continuation: ?Continuation = null,
    /// The history start of a give-up whose close has not reached the log
    /// yet: the write that closes the turn carries it (`supersedeOpenTurn`).
    given_up_start: ?HistoryStart = null,
    /// The open log turn was started with the `extends` marker and no later
    /// write superseded it (`startedTurn`, `supersedeOpenTurn`).
    open_extends: bool = false,
    /// The open log turn carries a `turn_continued` marker, in either format,
    /// so a write that supersedes it gives its fresh copy the marker too
    /// (`supersedeOpenTurn`, RULES R1.8).
    open_continued: bool = false,
    /// The open log turn is a copy written after a supersede, once a
    /// compaction inside the turn cut steps, so it holds fx's view after the
    /// cut; every later write of the turn keeps to that view (`TurnView`).
    open_cut_copy: bool = false,
    /// How many open turns this session closed as superseded. A write
    /// compares it before and after its checks to tell that it starts its
    /// turn afresh.
    supersedes: u64 = 0,
    /// The v2 turn behind each of fx's history turns, in order; null for a
    /// compacted summary.
    turn_numbers: std.ArrayList(?u64) = .empty,
    /// What fx's history leaves out of its first kept turn (D87).
    trim: Trim = .{},
    /// The language tag last written, owned.
    language: ?[]u8 = null,
    /// Started in this process: its first commit may name it.
    fresh: bool,
    /// A host's own session, not a subagent child's: `Wiring.tla` models
    /// only these.
    root: bool = true,
    titled: bool = false,
    /// Set once this open handed out its owed reports (`pendingReportLines`).
    reports_handed_out: bool = false,
    /// A resumed session with no title: the title its first prompt gives,
    /// owned, written with its next turn end (D52).
    first_title: ?[]u8 = null,
    /// A child's instructions as its `prefs` hold them (D34), owned; null
    /// for a root and for a child without any.
    instructions: ?[]u8 = null,
    /// A conversion's import: the original time of the batches it writes
    /// next (D59). Null for every other session.
    import_ts: ?u64 = null,
    /// The session's token totals as its newest `set usage` holds them
    /// (D92), read from the log on the first reply this process records.
    usage: ?types.Usage = null,
    /// Next accepted-input id candidate on this session handle.
    next_input_id: u64 = 1,
    /// Highest log seq known on this session, guarded by `host.write_lock`.
    last_seq: u64 = 0,
    /// Highest log seq present when this resumed session opened, so background
    /// restore ignores inputs accepted after resume.
    opened_last_seq: u64 = 0,

    pub fn create(alloc: Allocator, store: *Store, workspace: []const u8, host: Host, seed: Seed) !*Session {
        // Every v2 write needs a writable open, and both start here or in
        // resumeSession: E2E tests use this to prove read-only paths never
        // reach one.
        io_mod.e2eFailIfDurableMutationAttempted();
        const handle = try newHandle(store, workspace, host);
        errdefer handle.release();
        const self = try init(alloc, store, handle, true);
        errdefer self.destroyInner();
        try self.appendSeed(seed);
        traceWiring("Open", self.id(), "", self.store.pid);
        return self;
    }

    /// A new session whose id no v1 folder has, so it never hides a session
    /// still to convert (`tests/tla/session_manager/V1Conversion.tla` NoShadow). `openNew` touches
    /// no disk, so a taken id costs one more try.
    fn newHandle(store: *Store, workspace: []const u8, host: Host) !sm.Session {
        for (0..8) |_| {
            const handle = try store.manager.openNew(.{ .workspace = workspace, .host = host });
            const taken = v1_conversion.hasFolder(store.home, handle.id()) catch |err| {
                debug_trace.logf("convert", "action=IdUnchecked session={s} err={s}", .{ handle.id(), @errorName(err) });
                handle.release();
                return error.SessionStoreUnavailable;
            };
            if (!taken) return handle;
            debug_trace.logf("convert", "action=IdTaken session={s}", .{handle.id()});
            handle.release();
        }
        return error.SessionStoreUnavailable;
    }

    /// The settings a new session holds until its first turn.
    fn appendSeed(self: *Session, seed: Seed) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.write(&.{
            .{ .set = .{ .key = .prefs, .value = try encodePreferences(a, seed.preferences, self.instructions) } },
            .{ .set = .{ .key = .permissions, .value = try session_codec.encodePermissionState(a, seed.permission_state) } },
            .{ .set = .{ .key = .language, .value = try jsonString(a, seed.language.view()) } },
        });
        self.language = try self.alloc.dupe(u8, seed.language.view());
    }

    /// Opens a child of `parent_id` for one work item (D22, D34): its log
    /// when it has one, or a new child under `child_id`, the id the parent's
    /// `child_spawned` already names, holding `seed` until its first turn.
    /// Instructions in `seed` replace the stored ones; empty keeps them.
    pub fn openChild(alloc: Allocator, store: *Store, parent_id: []const u8, child_id: []const u8, workspace: []const u8, seed: Seed) !*Session {
        io_mod.e2eFailIfDurableMutationAttempted();
        if (store.manager.openResume(.{ .target = .{ .id = child_id }, .workspace = workspace, .host = .child, .parent = parent_id })) |handle| {
            errdefer handle.release();
            const self = try init(alloc, store, handle, false);
            errdefer self.destroyInner();
            self.root = false;
            try self.openMoved();
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const state = try handle.state(scratch.allocator());
            self.last_turn = state.last_turn;
            // Every child starts with its preferences (`appendSeed`).
            const raw = state.prefs orelse return error.InvalidSessionFormat;
            self.instructions = try decodeInstructions(alloc, raw);
            if (seed.instructions.len > 0 and !std.mem.eql(u8, seed.instructions, self.childInstructions())) {
                var preferences = try decodePreferences(alloc, raw);
                defer preferences.deinit(alloc);
                try self.replaceInstructions(preferences, seed.instructions);
            }
            return self;
        } else |err| switch (err) {
            error.NotFound => {},
            else => return err,
        }
        const handle = try store.manager.openNew(.{ .workspace = workspace, .host = .child, .role = .child, .parent = parent_id, .id = child_id });
        errdefer handle.release();
        const self = try init(alloc, store, handle, false);
        errdefer self.destroyInner();
        self.root = false;
        if (seed.instructions.len > 0) self.instructions = try alloc.dupe(u8, seed.instructions);
        try self.appendSeed(seed);
        return self;
    }

    /// The session's current preferences. Caller owns.
    pub fn currentPreferences(self: *Session, alloc: Allocator) !session_codec.DurableSessionPreferences {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        return decodePreferences(alloc, state.prefs orelse return error.InvalidSessionFormat);
    }

    /// A child's instructions (D34), or empty. Borrowed until `close`.
    pub fn childInstructions(self: *const Session) []const u8 {
        return self.instructions orelse "";
    }

    fn replaceInstructions(self: *Session, preferences: session_codec.DurableSessionPreferences, text: []const u8) !void {
        const owned = try self.alloc.dupe(u8, text);
        errdefer self.alloc.free(owned);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        _ = try self.write(&.{.{ .set = .{ .key = .prefs, .value = try encodePreferences(arena.allocator(), preferences, owned) } }});
        if (self.instructions) |old| self.alloc.free(old);
        self.instructions = owned;
    }

    pub fn resumeSession(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, null, store.notice);
    }

    /// As `resumeSession`, but SessionBusy at once when another process has
    /// the session open, for the session picker (D38) and ACP's
    /// `session/load` and `session/resume` (D109). An fx that is exiting
    /// still holds the lock for a few ms, so this one try can say busy just
    /// before the session frees. That is safe for ACP: the desktop app
    /// watches the holder's PID with a kernel exit event and loads again the
    /// moment it exits.
    pub fn resumeSessionWithoutWaiting(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, 0, store.notice);
    }

    /// As `resumeSessionWithoutWaiting`, for a worker thread: a conversion
    /// tells `notice`, never the store's own hook, which the host may point
    /// at the screen its UI thread draws.
    pub fn resumeSessionOffThread(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host, notice: Store.Notice) !*Session {
        return resumeWaiting(alloc, store, target, workspace, host, 0, notice);
    }

    /// `lock_wait_ms` null waits 2 s for the writer lock, v2's or v1's. A
    /// session only v1 holds is converted first, its family whole (D55,
    /// D61, `tests/tla/session_manager/V1Conversion.tla`): every host opens through here.
    fn resumeWaiting(alloc: Allocator, store: *Store, target: Target, workspace: []const u8, host: Host, lock_wait_ms: ?u64, notice: ?Store.Notice) !*Session {
        io_mod.e2eFailIfDurableMutationAttempted();
        // A reason belongs to this open only, never an earlier one's.
        store.problem = .{};
        const started = io_mod.nanoTimestamp();
        switch (target) {
            .id => |session_id| return openOrConvert(alloc, store, session_id, workspace, host, lock_wait_ms, started, notice),
            // The newest of the listing, which holds v1's unconverted roots
            // too (D61).
            .last => {
                const newest = (try newestListed(store, alloc, workspace)) orelse return noLatestError(store, alloc);
                defer alloc.free(newest);
                return openOrConvert(alloc, store, newest, workspace, host, lock_wait_ms, started, notice);
            },
            .last_opened => {
                if (store.manager.openResume(.{ .target = .{ .last_opened = host }, .workspace = workspace, .host = host, .lock_wait_ms = lock_wait_ms })) |handle| {
                    return opened(alloc, store, handle, true);
                } else |err| switch (err) {
                    error.NotFound => {},
                    else => return resumeError(err, target),
                }
                // v1's remembered session, when v2 has none (D56).
                const remembered = (try v1_conversion.rememberedId(alloc, store.home, workspace)) orelse return error.NoRememberedSession;
                defer alloc.free(remembered);
                return openOrConvert(alloc, store, remembered, workspace, host, lock_wait_ms, started, notice);
            },
        }
    }

    /// Opens `session_id`, converting it first when only v1 holds it. The
    /// `[convert] action=Opened` line times a converting open from `started`
    /// to its return.
    fn openOrConvert(alloc: Allocator, store: *Store, session_id: []const u8, workspace: []const u8, host: Host, lock_wait_ms: ?u64, started: i128, notice: ?Store.Notice) !*Session {
        const target: Target = .{ .id = session_id };
        const resume_options: sm.ResumeOptions = .{ .target = .{ .id = session_id }, .workspace = workspace, .host = host, .lock_wait_ms = lock_wait_ms };
        if (store.manager.openResume(resume_options)) |handle| {
            return opened(alloc, store, handle, true);
        } else |err| switch (err) {
            error.NotFound => {},
            else => return resumeError(err, target),
        }
        var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = host, .started = started, .notice = notice };
        defer conversion.deinit();
        const outcome = try conversion.family(session_id, lock_wait_ms orelse v1_conversion.lock_wait_ms);
        const handle = store.manager.openResume(resume_options) catch |err| return resumeError(err, target);
        // Held: another process converted it, and may have left v1 state.
        const self = try opened(alloc, store, handle, outcome == .held);
        if (outcome == .converted) {
            const ms = @as(f64, @floatFromInt(io_mod.nanoTimestamp() - started)) / std.time.ns_per_ms;
            debug_trace.logf("convert", "action=Opened session={s} members={d} turns={d} files={d} ms={d:.3}", .{ session_id, conversion.members, conversion.turns, conversion.files, ms });
            conversion.tellLeftOut(session_id);
        }
        return self;
    }

    /// `clean` removes what a conversion left in v1 for this session.
    fn opened(alloc: Allocator, store: *Store, handle: sm.Session, clean: bool) !*Session {
        errdefer handle.release();
        const self = try init(alloc, store, handle, false);
        errdefer self.destroyInner();
        try self.openMoved();
        var state = try handle.state(alloc);
        defer state.deinit(alloc);
        self.last_turn = state.last_turn;
        self.opened_last_seq = state.last_seq;
        self.last_seq = state.last_seq;
        if (clean) cleanLeftovers(store, alloc, self.id(), &state);
        traceWiring("Open", self.id(), "", self.store.pid);
        return self;
    }

    fn init(alloc: Allocator, store: *Store, handle: sm.Session, fresh: bool) !*Session {
        const files_path = try profile_paths.rootPath(alloc, store.home, &.{ files_dir_name, handle.id() });
        errdefer alloc.free(files_path);
        const host = try BlobHost.create(alloc, store, handle);
        errdefer BlobHost.release(host);
        const self = try alloc.create(Session);
        self.* = .{ .alloc = alloc, .store = store, .handle = handle, .files_path = files_path, .host = host, .fresh = fresh };
        return self;
    }

    pub fn id(self: *const Session) []const u8 {
        return self.handle.id();
    }

    /// Appends through the manager; a host session also traces the turn and
    /// child lines `Wiring.tla` models. The first item lists every blob the
    /// stores kept since the last such line, so verify and recover see a
    /// lost one as damage (D39, D44). Compactor records kept since the last
    /// `compaction_records` line get a new one first, so the line that
    /// cites them never lands without them (D50). Writes of the session run
    /// one at a time (`BlobHost.write_lock`).
    fn write(self: *Session, events: []const sm.Event) WriteError!u64 {
        self.host.write_lock.lockUncancelable(io_mod.getIo());
        defer self.host.write_lock.unlock(io_mod.getIo());
        return self.writeLocked(events);
    }

    pub const WriteError = sm.AppendError || error{
        /// The close reached the session, and the write would end a turn
        /// that did not complete (`admit`).
        TurnEndHeld,
    };

    /// `write`'s body, for a caller that already holds `host.write_lock`:
    /// one batch, admitted and appended.
    fn writeLocked(self: *Session, events: []const sm.Event) WriteError!u64 {
        return self.writeHeld(try self.admit(events), events);
    }

    /// Proof that `admit` let one write of the session's log through;
    /// `writeHeld` takes it for each batch of that write.
    const Admitted = struct {};

    /// The close's one decision on a write, read under `host.write_lock`,
    /// which the caller holds for the whole write. `ends` holds the lines
    /// of the write that can end a turn.
    ///
    /// Once the close began its marks (`close_latch.marksBegan`) or reached
    /// the session (`markClosing`), a turn that did not complete never ends
    /// but by the close, until fx exits: a cancel, a failure, a supersede,
    /// and a drop are refused here, so the turn stays open for the next
    /// launch to continue (`tests/tla/recovery/HeadlessClose.tla`
    /// CloseResumes, NoStepAfterClose). That holds for a session the marks
    /// skip too, one busy past the close's wait or one whose turn starts
    /// later. Both are read here, under the write lock that the close's mark
    /// takes, so no end checks them before that lock or leaves them out: an
    /// end that read neither came before the mark, is a real end, and
    /// stands. A completed turn still commits, with the supersede its commit
    /// writes first for an open turn that is not the completed one's
    /// (`commit_completes`): it is saved as it is, and no turn of the user's
    /// is lost (`tests/tla/recovery/HeadlessClose.tla` Finish). A refused
    /// cancel, failure, or drop holds its writer once the session's locks
    /// are free (`holdIfRefused`). A supersede that another write needs first
    /// returns the error, and that writer's next steps hold at their own
    /// doors: a request at `net_proxy.open`, a hook in the hooks host, a
    /// tool at its start, the session's close at `close`, and its host's
    /// exit at `closer.claimExit`.
    ///
    /// A write in more than one batch, such as a turn's first pieces that
    /// need a blob (`writePieces`), is decided once, before any line or blob
    /// of it lands, and its batches all append under that decision: a
    /// refused write leaves the log and the blobs as they were
    /// (`tests/tla/recovery/SessionHold.tla` RefusedWritesNothing).
    fn admit(self: *Session, ends: []const sm.Event) error{TurnEndHeld}!Admitted {
        if (endsTurnUnfinished(ends) and !self.commit_completes and (self.closing or close_latch.marksBegan()) and !close_latch.runsClose()) {
            debug_trace.logf("app", "event=close_hold step=turn_end session={s}", .{self.id()});
            return error.TurnEndHeld;
        }
        return .{};
    }

    /// Appends one batch of a write that `admit` let through. The caller
    /// holds `host.write_lock`. The only place that appends to the
    /// session's log (`scripts/check-session-log-writer-boundary.sh`).
    fn writeHeld(self: *Session, admitted: Admitted, events: []const sm.Event) sm.AppendError!u64 {
        _ = admitted;
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        const due = try self.host.recordsDue(a);
        if (due) |records| write_test_controls.holdDueRecords(records.added.len);
        const with_records = if (due) |records| try std.mem.concat(a, sm.Event, &.{ try self.recordLines(a, records), events }) else events;
        const pending = try self.host.pendingCopy(a);
        const batch = try listPending(a, with_records, pending);
        write_test_controls.recordWriteBatch(batch.events);
        const seq = if (self.import_ts) |ts| try self.handle.appendAt(batch.events, ts) else try self.handle.append(batch.events);
        if (self.saved()) self.last_seq = @max(self.last_seq, seq);
        if (batch.listed) self.host.listed(pending);
        if (due) |records| self.host.recordsWritten(records);
        if (self.root) for (events) |event| switch (event) {
            .turn_started => traceWiring("BeginTurn", self.id(), "", self.store.pid),
            .turn_committed => traceWiring("EndTurn", self.id(), " end=commit", self.store.pid),
            .turn_interrupted => traceWiring("EndTurn", self.id(), " end=interrupt", self.store.pid),
            .child_spawned => traceWiring("Spawn", self.id(), "", self.store.pid),
            .child_finished => traceWiring("ChildDone", self.id(), "", self.store.pid),
            else => {},
        };
        return seq;
    }

    /// The `compaction_records` lines for `due`: its map as one more blob,
    /// listed with the records it adds, in chunks as the move's are (D50).
    fn recordLines(self: *Session, a: Allocator, due: BlobHost.RecordsDue) sm.AppendError![]const sm.Event {
        const map_hash = try a.dupe(u8, &(try self.handle.putBlob(due.map_json)));
        const value = try a.print("{{\"map\":\"{s}\"}}", .{map_hash});
        var refs: std.ArrayList([]const u8) = .empty;
        try refs.ensureTotalCapacity(a, due.added.len + 1);
        for (due.added) |*hash| refs.appendAssumeCapacity(hash);
        refs.appendAssumeCapacity(map_hash);
        var lines: std.ArrayList(sm.Event) = .empty;
        var rest = refs.items;
        while (rest.len > 0) {
            const take = @min(rest.len, moved_refs_per_line);
            try lines.append(a, .{ .set = .{ .key = .compaction_records, .value = value, .blobs = rest[0..take] } });
            rest = rest[take..];
        }
        return lines.items;
    }

    /// The session is on disk, so `fx --resume` opens it: from its first
    /// turn, ended or open, or from its open when it was resumed or forked.
    /// A fork before the first prompt holds no turn and is saved (D90).
    pub fn saved(self: *const Session) bool {
        return self.handle.onDisk();
    }

    /// The session's folder under `~/.fx/sessions/v2`, for display. Caller owns it.
    pub fn folderPath(self: *const Session, alloc: Allocator) ![]u8 {
        return profile_paths.rootPath(alloc, self.store.home, &.{ profile_paths.sessions_dir_name, session_layout.sessions_v2_dir, self.id() });
    }

    /// Closes the session and frees the adapter. Every child thread of this
    /// session must have joined (`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren).
    /// A copy of its capability that a background reader still holds keeps
    /// reading, and stores nothing more (D44).
    pub fn close(self: *Session) void {
        // Before the close, which forgets whether the log is on disk.
        const was_saved = self.saved();
        // A failed turn left open is closed as superseded, so readers drop it
        // with its captures instead of keeping it as an interrupted turn (D98).
        if (self.turn_open and self.turn_stale) {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            self.supersedeOpenTurn("failed_turn") catch |err| debug_trace.logf("session", "event=sessions_v2_stale_turn_kept session={s} err={s}", .{ self.id(), @errorName(err) });
        }
        // A turn the person cancelled gets its cancel mark, if the marker has
        // not written it yet, and the handle's close ends it as cancelled
        // (D108). Any other turn fx closes here must not count as a crash
        // at the next launch. The closer marks the turns of registered
        // sessions through their handles, so this one marks its own turn and
        // leaves the registry before its handle closes.
        if (self.turn_open) {
            if (self.markCancelledForClose()) {
                debug_trace.logf("session", "event=sessions_v2_turn_cancelled_at_close session={s}", .{self.id()});
            } else if (self.markClosing()) {
                debug_trace.logf("session", "event=sessions_v2_turn_closing_marked session={s} by=close", .{self.id()});
            }
        }
        if (builtin.is_test) if (test_registry_leave) |hook| hook();
        unregisterOpenTurn(self);
        if (builtin.is_test) if (test_handle_closing) |hook| hook();
        // The handle's close ends the open turn (`turn_interrupted` closed),
        // a write `writeHeld` never sees. Once the close began its marks, it
        // holds here until the closer ends fx, and the turn stays as the
        // close left it. The marks are read only now, after the session left
        // the closer's list: a close that read them earlier could be marked
        // by the closer and still end the turn. A read that finds them not
        // begun comes before the closer's list scan, which no longer finds
        // the session, so its end stands as an early one
        // (`tests/tla/recovery/SessionHold.tla` NoEndAfterMark). The turn's
        // own mark comes before the leave, so a session that holds here
        // carries a close mark either way (HeldIsMarked).
        if (self.turn_open and close_latch.marksBegan() and !close_latch.runsClose()) close_latch.holdWhileClosing("session_close");
        self.host.detach();
        self.handle.close() catch |err| debug_trace.logf("session", "event=sessions_v2_close_failed session={s} err={s}", .{ self.id(), @errorName(err) });
        if (self.root) traceWiring("Close", self.id(), "", self.store.pid);
        if (self.turn_open) debug_trace.logf("session", "event=sessions_v2_turn_closed_open session={s} streamed={d}", .{ self.id(), self.streamed.items.len });
        self.traceDroppedCaptures("closed");
        // Before `release`: the id lives in the handle.
        if (!was_saved) self.removeUnsavedFiles();
        self.handle.release();
        self.destroyInner();
    }

    /// A session that never reached the disk takes its terminal folder with
    /// it, as v1 removes a pristine session's folder. Asks the manager
    /// first: a first write that failed may still have landed.
    fn removeUnsavedFiles(self: *Session) void {
        var probe = self.store.manager.read(self.alloc, self.id(), .start, .forward, 1) catch |err| switch (err) {
            error.NotFound => null,
            else => {
                debug_trace.logf("session", "event=sessions_v2_unsaved_files_kept session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
        };
        if (probe) |*page| {
            page.deinit();
            return;
        }
        self.store.removeFiles(self.id(), "unsaved");
    }

    fn destroyInner(self: *Session) void {
        // A no-op after `close` or `dropImport`; it covers an adapter freed
        // on an error path before either ran.
        unregisterOpenTurn(self);
        // Out of the registry, so no scan of the marker reaches it.
        if (self.watches_cancel) {
            self.watches_cancel = false;
            cancel_marker.release();
        }
        const alloc = self.alloc;
        if (self.capability) |*capability| capability.deinit();
        BlobHost.release(self.host);
        self.clearStreamed();
        self.streamed.deinit(alloc);
        self.stored_results.deinit(alloc);
        self.running.deinit(alloc);
        for (self.prompt_blobs.keys(), self.prompt_blobs.values()) |digest, path| {
            alloc.free(digest);
            alloc.free(path);
        }
        self.prompt_blobs.deinit(alloc);
        self.clearCaptures();
        self.captures.deinit(alloc);
        self.clearContinuation();
        self.turn_numbers.deinit(alloc);
        if (self.language) |value| alloc.free(value);
        if (self.instructions) |value| alloc.free(value);
        if (self.first_title) |value| alloc.free(value);
        alloc.free(self.files_path);
        alloc.destroy(self);
    }

    /// Forgets what the open turn holds, once it ends or is superseded.
    fn clearStreamed(self: *Session) void {
        for (self.streamed.items) |bytes| self.alloc.free(bytes);
        self.streamed.clearRetainingCapacity();
        var stored = self.stored_results.iterator();
        while (stored.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            self.alloc.free(entry.value_ptr.*);
        }
        self.stored_results.clearRetainingCapacity();
        for (self.running.items) |call_id| self.alloc.free(call_id);
        self.running.clearRetainingCapacity();
    }

    // -- bodies --------------------------------------------------------------

    /// The capability over this session's blobs (D44): it stores and reads
    /// large bodies, routes terminal state to `~/.fx/terminal/{id}` (D45),
    /// and has no side folder. Borrowed until `close`.
    pub fn childCapability(self: *Session) !*session_child_store.SessionChildCapability {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        return self.capabilityLocked();
    }

    fn capabilityLocked(self: *Session) !*session_child_store.SessionChildCapability {
        if (self.capability) |*capability| return capability;
        const terminal_path = try profile_paths.rootPath(self.alloc, self.store.home, &.{ terminal_dir_name, self.id() });
        defer self.alloc.free(terminal_path);
        self.capability = try session_child_store.SessionChildCapability.initBlobs(self.alloc, self.host.blobs(), terminal_path, .writable);
        return &self.capability.?;
    }

    // -- turns ---------------------------------------------------------------

    /// Opens the turn on disk if it is not open yet, so a body stored for it
    /// is a blob of a session on disk (D44). `opener` is the capture token
    /// of the turn being opened, or 0 when it is not the current capture
    /// turn's. A turn that continues a yielded one starts with its marker,
    /// before any held start capture. Caller holds the mutex.
    fn openTurnLocked(self: *Session, opener: u64) !void {
        if (self.turn_open and !self.turn_stale) return;
        if (self.turn_open) try self.supersedeOpenTurn("failed_turn");
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var batch: std.ArrayList(sm.Event) = .empty;
        defer batch.deinit(self.alloc);
        try batch.append(self.alloc, .turn_started);
        if (self.markedContinuation()) |continuation| try batch.append(self.alloc, try continuedItem(arena.allocator(), continuation.extends(), continuation.crashes));
        try self.appendHeldStarts(self.alloc, &batch, opener);
        _ = try self.write(batch.items);
        self.startedTurn(opener);
    }

    /// Opens the turn as its work starts. A subagent child streams nothing,
    /// and its tools may store bodies before the commit (D44); an ACP prompt
    /// opens it before the model is asked, so a disk that cannot take the
    /// turn fails the prompt first.
    pub fn beginTurn(self: *Session) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.openTurnLocked(self.capture_turn);
    }

    /// Stores the turn's tool results and images as blobs and gives them
    /// handles, as v1 does at commit. A result whose blob the stream already
    /// wrote (`withResultFiles`) keeps it, unwritten a second time.
    /// A turn with a whole execution, which only the log saves, has it
    /// prepared too (`types.savedHistoryTurn`).
    pub fn prepareTurn(self: *Session, turn: *types.HistoryTurn) !void {
        try self.prepareTurnExecution(turn);
        var saved_turn = types.savedHistoryTurn(turn.*);
        switch (turn.*) {
            .assistant => |*entry| if (entry.saved_execution) |*whole| {
                try self.prepareTurnExecution(&saved_turn);
                whole.* = saved_turn.assistant.execution;
            },
            .interrupted => |*entry| if (entry.saved_execution) |*whole| {
                try self.prepareTurnExecution(&saved_turn);
                whole.* = saved_turn.interrupted.execution;
            },
            .compacted_summary => {},
        }
    }

    fn prepareTurnExecution(self: *Session, turn: *types.HistoryTurn) !void {
        try self.reuseStreamedFiles(turn);
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            const stores = switch (turn.*) {
                .assistant => |entry| storesBodies(entry.execution),
                .interrupted => |entry| storesBodies(entry.execution),
                .compacted_summary => false,
            };
            // The turn prepared may be an earlier one than the current capture
            // turn's, so it opens with no captures.
            if (stores) try self.openTurnLocked(0);
        }
        try session_log.externalizeConversationTurnResults(self.alloc, turn, try self.childCapability());
    }

    fn reuseStreamedFiles(self: *Session, turn: *types.HistoryTurn) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.stored_results.count() == 0) return;
        const execution = switch (turn.*) {
            .assistant => |*entry| &entry.execution,
            .interrupted => |*entry| &entry.execution,
            .compacted_summary => return,
        };
        for (execution.tool_steps) |step| for (step.tool_results) |*result| {
            if (result.output_handle != null) continue;
            const stored = self.stored_results.get(result.tool_call_id) orelse continue;
            // The name is the content's hash, so a match means the same bytes.
            const handle = try result_store.blobHandle(self.alloc, result.output);
            if (!std.mem.eql(u8, handle, stored)) {
                self.alloc.free(handle);
                continue;
            }
            result.output_handle = handle;
            result.stored_output_bytes = result.output.len;
        };
    }

    /// Appends a finished turn: the pieces not streamed yet, then its end,
    /// in one durable batch, from its whole execution when it has one
    /// (`types.savedHistoryTurn`). `turn` must already be prepared. Writes no
    /// workspace capture and leaves the current capture turn as it is, so a
    /// commit of an earlier turn, such as ACP's interrupted one, never takes
    /// the next turn's captures: an open turn that holds another capture
    /// token's written starts, with nothing streamed, is superseded rather
    /// than continued (`othersOpenTurn`, D98).
    pub fn commitTurn(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage) !void {
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = commit: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :commit self.commitTurnLocked(turn, language, 0);
        };
        return holdIfRefused(result);
    }

    /// Commits `turn` as `commitTurn` does, with the workspace captures of
    /// `capture`, the turn's token: start captures not on disk yet and every
    /// end capture join the closing batch, before `turn_committed` or
    /// `turn_interrupted`. Once the batch lands the capture turn ends. A
    /// failed commit keeps the captures, so a retry of the same turn with
    /// the same token writes them once; the next `beginCaptureTurn` drops
    /// them. The token may be the current one or the ended one a later turn
    /// kept (`beginCaptureTurnKeeping`); each commit takes only its own
    /// token's captures and never continues a turn another token opened
    /// (`othersOpenTurn`). Any other token commits the turn without
    /// captures (D98).
    pub fn commitTurnWithCaptures(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: CaptureTurn) !void {
        const result = commit: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :commit self.commitTurnWithCapturesLocked(turn, language, capture);
        };
        return holdIfRefused(result);
    }

    /// `commitTurnWithCaptures`, with `mutex` held.
    fn commitTurnWithCapturesLocked(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, capture: CaptureTurn) !void {
        const token = @backingInt(capture);
        const held = token != 0 and (token == self.capture_turn or token == self.ended_turn);
        if (!held) debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason=turn_closed held=0", .{self.id()});
        try self.commitTurnLocked(turn, language, if (held) token else 0);
        if (held) {
            self.clearCapturesOf(token);
            if (token == self.capture_turn) self.capture_turn = 0 else self.ended_turn = 0;
        }
    }

    /// `owner` is the capture token whose captures the turn takes, current
    /// or ended, or 0.
    fn commitTurnLocked(self: *Session, turn: types.HistoryTurn, language: types.ConversationLanguage, owner: u64) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();

        const whole = savedExecutionOf(turn);
        const view: TurnView = .{ .cut = whole != null, .copy = self.open_cut_copy, .supersedes = self.supersedes };
        // The end piece joins the others; its line ends the turn.
        const whole_pieces = try self.turnPieces(a, types.savedHistoryTurn(turn));
        const cut_pieces = if (view.cut) try self.turnPieces(a, turn) else whole_pieces;
        var all = if (view.keepsCut()) cut_pieces else whole_pieces;
        const end = all.events[all.events.len - 1];
        self.commit_completes = end == .turn_completed;
        defer self.commit_completes = false;
        if (self.othersOpenTurn(owner)) try self.supersedeOpenTurn("other_turn");
        var skip = try self.continuedSkip(all.events);
        const piece_count = all.events.len - 1;
        var start = try self.streamedPrefix(all.encoded[0..piece_count], .commit, countResults(all.events[0..piece_count]));
        if (view.copiesCut(self)) {
            self.traceCutCopy("commit", whole.?, executionOf(turn));
            all = cut_pieces;
            skip = try self.continuedSkip(all.events);
            start = 0;
        }

        var tail: std.ArrayList(sm.Event) = .empty;
        if (owner != 0) {
            // A turn already open, but not by this token, has not taken its
            // starts yet; one opened by the batch below takes them first.
            if (self.turn_open) for (self.captures.items) |capture| {
                if (capture.turn == owner and capture.place == .start and !capture.written) try tail.append(a, .{ .item = capturePiece(capture.data) });
            };
            // End captures close the turn with it, in the order saved (D98).
            for (self.captures.items) |capture| {
                if (capture.turn == owner and capture.place == .end) try tail.append(a, .{ .item = capturePiece(capture.data) });
            }
        }
        switch (end) {
            .turn_completed => try tail.append(a, .turn_committed),
            .interrupted => |interruption| try tail.append(a, .{ .turn_interrupted = switch (interruption.reason) {
                .cancelled => .cancel,
                .failed => .failed,
            } }),
            else => return error.InvalidConversationFrame,
        }
        const language_tag = language.view();
        const language_changed = self.language == null or !std.mem.eql(u8, self.language.?, language_tag);
        if (language_changed) try tail.append(a, .{ .set = .{ .key = .language, .value = try jsonString(a, language_tag) } });
        // A new session's first turn names it, or a resumed one's first
        // prompt, which a crash may have left in an interrupted turn (D52).
        const derived_title = if (!self.root or self.titled)
            null
        else if (self.first_title) |title|
            title
        else if (self.fresh)
            try deriveTitle(a, &.{turn})
        else
            null;
        if (derived_title) |title| try tail.append(a, .{ .set = .{ .key = .title, .value = try jsonString(a, title) } });

        // Allocated first: once the batch lands, nothing here can fail and
        // leave this side thinking the turn is still open.
        try self.turn_numbers.ensureUnusedCapacity(self.alloc, 1);
        const owned_language = if (language_changed) try self.alloc.dupe(u8, language_tag) else null;
        errdefer if (owned_language) |owned| self.alloc.free(owned);

        const written = try withoutSkipped(a, all.events, all.encoded, skip);
        try self.writePieces(a, written.events[start..], written.encoded[start..], tail.items, openingAuthor(turn), owner);
        // An `extends` continuation numbers its turn as its chain's first turn
        // (RULES R1.8). The copy format numbers it as its own log turn.
        const number = if (self.open_extends) self.continuedFrom() orelse self.last_turn else self.last_turn;
        self.clearContinuation();
        self.turn_numbers.appendAssumeCapacity(number);
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
        self.clearStreamed();
        if (owned_language) |owned| {
            if (self.language) |old| self.alloc.free(old);
            self.language = owned;
        }
        if (derived_title != null) self.titled = true;
        self.fresh = false;
    }

    /// Whether the open turn belongs to another capture token than `owner`,
    /// a commit's token or 0, so the commit supersedes it instead of
    /// continuing it, even when nothing streamed into it lets
    /// `streamedPrefix` tell the turns apart. The supersede holds that
    /// token's captures again, so its own turn writes them when it opens
    /// afresh (D98).
    ///
    /// A commit with a token knows its turn: a turn another nonzero token
    /// opened is never its own, as when a kept ended turn's late commit
    /// finds the next turn open. A plain commit carries no token, so it may
    /// be the open turn's own, committed without its captures. With pieces
    /// streamed, their content decides. With none, continuing harms only a
    /// turn holding its token's written captures, which the commit would
    /// take, as when ACP commits an earlier turn after the next one opened
    /// with its start; only that turn is superseded.
    fn othersOpenTurn(self: *const Session, owner: u64) bool {
        if (!self.turn_open or self.turn_stale) return false;
        const token = self.turn_token;
        if (token == 0 or token == owner) return false;
        if (owner != 0) return true;
        if (self.streamed.items.len != 0) return false;
        for (self.captures.items) |capture| {
            if (capture.turn == token and capture.written) return true;
        }
        return false;
    }

    /// Saves each prompt image of the turn as a blob named by its digest
    /// before the turn's first request is built, and gives the image that
    /// blob's path for the model's note (`AgentRuntimeDeps.save_prompt_images`,
    /// D89, `tests/tla/session_manager/PromptImages.tla`). Each save lists
    /// the blob again on the turn's next item, so a fork hard-links it even
    /// after a crash lost an earlier listing. A saved image then keeps only
    /// that handle, and readers load its bytes from the blob. An image the
    /// store refuses keeps its bytes inline, as before D89, and gets no
    /// path. An image that arrives as only a handle, perhaps to another
    /// session's blob, is saved from that file. `alloc` owns `images` and
    /// what this sets on them; the bytes an image arrived with are the
    /// caller's and are not freed.
    pub fn savePromptImages(self: *Session, alloc: Allocator, images: []types.ImageAttachment) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        for (images) |*image| {
            // Bytes this read from the file a handle names, which `alloc` owns.
            var loaded: ?[]u8 = null;
            if (image.inline_data == null) {
                const verified = image_attachments.loadVerifiedSnapshot(alloc, image.*, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => {
                        debug_trace.logf("session", "event=sessions_v2_prompt_image_unreadable session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                        image.blob_path = null;
                        continue;
                    },
                };
                loaded = verified.bytes;
                image.inline_data = verified.bytes;
            }
            image.blob_path = null;
            const bytes = image.inline_data.?;
            const digest = image.snapshot_sha256 orelse continue;
            const path = self.savePromptImageLocked(bytes, digest) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("session", "event=sessions_v2_prompt_image_inline session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                    continue;
                },
            };
            image.blob_path = try alloc.dupe(u8, path);
            image.inline_data = null;
            if (loaded) |value| alloc.free(value);
        }
    }

    /// The path of the blob holding `bytes`, owned by `prompt_blobs`. A turn
    /// the store cannot start fails the save, as a refused blob does, so the
    /// image stays inline and the prompt goes on.
    fn savePromptImageLocked(self: *Session, bytes: []const u8, digest: []const u8) ![]const u8 {
        // A blob needs the turn on disk (D44).
        try self.openTurnLocked(self.capture_turn);
        const hash = try BlobHost.put(self.host, bytes);
        // The digest names the blob: bytes that do not match it are not
        // saved under it.
        if (!std.mem.eql(u8, &hash, digest)) return error.ImageDigestMismatch;
        if (self.prompt_blobs.get(digest)) |path| return path;
        // The blob's path once the session is published, as
        // `Manager.blobPath` joins it, so a conversion's staged import (D59)
        // names its images too. The put above just stored the file.
        const path = try std.Io.Dir.path.join(self.alloc, &.{ self.store.manager.root_path, self.id(), "blobs", &hash });
        errdefer self.alloc.free(path);
        const key = try self.alloc.dupe(u8, digest);
        errdefer self.alloc.free(key);
        try self.prompt_blobs.put(self.alloc, key, path);
        return path;
    }

    /// `event` as this session writes it: an image is written as a blob
    /// exactly when this session saved it as one, whichever copy of the turn
    /// the host passes and whatever path the copy carries. So a commit
    /// matches what was streamed, and an item never names another session's
    /// blob (D89, `tests/tla/session_manager/PromptImages.tla` RefHasBlob).
    fn encodeEvent(self: *Session, a: Allocator, event: Event) ![]u8 {
        const user = switch (event) {
            .user => |value| value,
            .tool_result => |value| return encodePiece(a, .{ .tool_result = try withoutReviewLines(value) }),
            else => return encodePiece(a, event),
        };
        if (user.images.len == 0) return encodePiece(a, event);
        const images = try a.dupe(types.ImageAttachment, user.images);
        for (images) |*image| {
            const digest = image.snapshot_sha256 orelse {
                image.blob_path = null;
                continue;
            };
            image.blob_path = self.prompt_blobs.get(digest);
        }
        return encodePiece(a, .{ .user = .{ .text = user.text, .images = images, .work_id = user.work_id, .input_id = user.input_id } });
    }

    /// Streams the turn so far (`AgentRuntimeDeps.append_turn_piece`): the
    /// first call starts the turn, later calls append only the pieces
    /// completed since. A tool result gets the side file the commit would
    /// write for it (`withResultFiles`); a tool image without its handle
    /// waits for the commit, which is authoritative. `running`'s calls are
    /// saved once each as `tool_running` items, outside the streamed pieces,
    /// so a finished step still streams and commits as it always did (D28),
    /// and its message's text with them (D51).
    pub fn appendProgress(
        self: *Session,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        running: Running,
    ) !void {
        return self.appendProgressWithRecord(user, execution, null, running, .keep);
    }

    /// `appendProgress`, with the whole turn as `saved_execution` once a
    /// compaction inside it cut steps out of `execution`, fx's view (D87),
    /// and the recovery module's record for the send this write goes before
    /// (`recovery_type`). The log streams `saved_execution`, except into a
    /// copy written after a supersede (`TurnView`).
    pub fn appendProgressWithRecord(
        self: *Session,
        user: types.UserTurn,
        execution: types.ExecutionMemory,
        saved_execution: ?types.ExecutionMemory,
        running: Running,
        record: types.RecoveryRecordWrite,
    ) !void {
        if (running.calls.len > 0 and write_test_controls.toolCallsWriteFails()) return error.NoSpaceLeft;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const whole = saved_execution orelse execution;
        const view: TurnView = .{ .cut = saved_execution != null, .copy = self.open_cut_copy, .supersedes = self.supersedes };
        // A result's blob needs the turn on disk first (D44). Both views
        // get their files now, while the turn is open: a cut view's results
        // are the whole turn's, so the second pass writes none.
        if (storesBodies(whole)) try self.openTurnLocked(self.capture_turn);
        const whole_pieces = try self.progressPieces(a, user, whole);
        const cut_pieces = if (view.cut) try self.progressPieces(a, user, execution) else whole_pieces;
        var pieces = if (view.keepsCut()) cut_pieces else whole_pieces;
        var skip = try self.continuedSkip(pieces.events);
        var start = try self.streamedPrefix(pieces.encoded, .stream, countResults(pieces.events));
        const copies_cut = view.copiesCut(self);
        if (copies_cut) {
            self.traceCutCopy("stream", whole, execution);
            pieces = cut_pieces;
            skip = try self.continuedSkip(pieces.events);
            start = 0;
        }
        // The record goes out in the same write as the pieces before its
        // send, so a turn's first write already carries it
        // (`tests/tla/recovery/Resume.tla` CrashLoopStops).
        var tail: std.ArrayList(sm.Event) = .empty;
        try self.appendRecoveryItems(a, &tail, record);
        if (!self.turn_open or start < pieces.encoded.len) {
            // A skip happens only before the first write, so `start` is 0 then.
            const written = try withoutSkipped(a, pieces.events, pieces.encoded, skip);
            try self.writePieces(a, written.events[start..], written.encoded[start..], tail.items, user.author, self.capture_turn);
            self.clearContinuedBase();
            // The skipped pieces are streamed too, so a later rebuild still matches the log.
            try self.streamed.ensureUnusedCapacity(self.alloc, pieces.encoded.len - start);
            for (pieces.encoded[start..]) |bytes| self.streamed.appendAssumeCapacity(try self.alloc.dupe(u8, bytes));
        } else if (tail.items.len > 0) {
            _ = try self.write(tail.items);
        }
        if (copies_cut) self.open_cut_copy = true;
        try self.saveRunning(a, running);
    }

    /// A turn's pieces as the log writes them, and their bytes.
    const EncodedPieces = struct { events: []Event, encoded: [][]u8 };

    /// The turn so far as pieces: `user`, then `execution`'s, each result
    /// with the side file the commit would give it (`withResultFiles`).
    fn progressPieces(self: *Session, a: Allocator, user: types.UserTurn, execution: types.ExecutionMemory) !EncodedPieces {
        var events: std.ArrayList(Event) = .empty;
        try events.append(a, .{ .user = .{ .text = user.text, .images = user.images, .work_id = user.work_id, .input_id = user.input_id } });
        // On a missing handle the list keeps the pieces before it.
        session_event.appendExecutionConversationEvents(a, &events, try self.withResultFiles(a, execution)) catch |err| switch (err) {
            error.ConversationArtifactRequired => {},
            else => return err,
        };
        return self.encodePieces(a, events.items);
    }

    /// A finished turn's pieces, its end last, as a commit writes them.
    fn turnPieces(self: *Session, a: Allocator, turn: types.HistoryTurn) !EncodedPieces {
        var events: std.ArrayList(Event) = .empty;
        try session_event.appendHistoryTurnConversationEvents(a, &events, turn);
        if (events.items.len < 2) return error.InvalidConversationFrame;
        return self.encodePieces(a, events.items);
    }

    fn encodePieces(self: *Session, a: Allocator, events: []Event) !EncodedPieces {
        const encoded = try a.alloc([]u8, events.len);
        for (events, encoded) |event, *bytes| bytes.* = try self.encodeEvent(a, event);
        return .{ .events = events, .encoded = encoded };
    }

    /// Which view of a turn a write puts in the log. The log saves the
    /// whole turn, and resume leaves out what a compaction inside it cut
    /// (D87). It finds that turn by its number, and a copy written after a
    /// supersede has a new one, so resume cannot trim the copy: a copy of a
    /// turn with a cut holds fx's view after the cut, and every later write
    /// of the turn keeps to it. The model never gets the summarized steps
    /// back; the transcript loses them, which `traceCutCopy` logs.
    const TurnView = struct {
        /// A compaction inside the turn cut steps, so the views differ.
        cut: bool,
        /// The open turn is such a copy already (`open_cut_copy`).
        copy: bool,
        /// `Session.supersedes` before the write's checks.
        supersedes: u64,

        fn keepsCut(self: TurnView) bool {
            return self.cut and self.copy;
        }

        /// Whether the write's checks just closed the open turn, so the write
        /// starts a copy that must hold the cut view.
        fn copiesCut(self: TurnView, session: *const Session) bool {
            return self.cut and session.supersedes != self.supersedes;
        }
    };

    fn traceCutCopy(self: *Session, phase: []const u8, whole: types.ExecutionMemory, kept: types.ExecutionMemory) void {
        debug_trace.logf("session", "event=sessions_v2_cut_copy session={s} phase={s} path=superseded_after_cut kept=view_after_cut dropped=summarized_steps tool_steps={d} steering={d}", .{
            self.id(),
            phase,
            whole.tool_steps.len -| kept.tool_steps.len,
            whole.steering.len -| kept.steering.len,
        });
    }

    /// Saves or clears the record in the open turn. A turn not written yet
    /// takes the record with its first pieces instead, so this writes
    /// nothing and returns false.
    pub fn saveRecovery(self: *Session, record: types.RecoveryRecordWrite) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        // A failed turn left open is not the turn the record belongs to: the
        // fresh turn's first write takes it (D98).
        if (!self.turn_open or self.turn_stale) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var items: std.ArrayList(sm.Event) = .empty;
        try self.appendRecoveryItems(a, &items, record);
        if (items.items.len == 0) return false;
        _ = try self.write(items.items);
        return true;
    }

    /// Where a workspace capture goes in its turn (D98).
    pub const CapturePlace = enum {
        /// Written in the open turn now, or with the first write of a
        /// turn not on disk yet.
        start,
        /// Held for `commitTurn`, which writes it in the turn's closing
        /// batch, before `turn_committed` or `turn_interrupted`.
        end,
    };

    /// A workspace capture: its payload, owned, the capture token of its
    /// turn, and whether the open turn holds it on disk.
    const Capture = struct { data: []u8, place: CapturePlace, turn: u64, written: bool = false };

    /// The turn a workspace capture belongs to (D98), from
    /// `beginCaptureTurn`. Good only for this Session, and only until that
    /// turn's `commitTurnWithCaptures` lands or the next `beginCaptureTurn`.
    pub const CaptureTurn = enum(u64) { _ };

    /// `beginCaptureTurn`, except that `ended`, when it is the current token
    /// and its turn's end capture is taken but its commit has not landed,
    /// keeps its captures for that commit: in the app, a prompt sent while
    /// the previous answer is still drawn begins its turn before the UI
    /// commits the previous one. At most one ended turn waits, so one kept
    /// before is dropped as superseded. A null or other `ended` drops every
    /// earlier token's captures, as `beginCaptureTurn` does (D98).
    pub fn beginCaptureTurnKeeping(self: *Session, ended: ?CaptureTurn) CaptureTurn {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const keep = if (ended) |token| self.capture_turn != 0 and @backingInt(token) == self.capture_turn else false;
        self.dropCapturesOf(self.ended_turn, "superseded_token");
        if (keep) {
            debug_trace.logf("session", "event=sessions_v2_workspace_captures_kept session={s} reason=ended_turn", .{self.id()});
            self.ended_turn = self.capture_turn;
        } else {
            self.ended_turn = 0;
            self.dropCapturesOf(self.capture_turn, "superseded_token");
        }
        self.capture_turn = capture_turns.fetchAdd(1, .monotonic);
        // A turn opened for no capture turn and still live is this turn,
        // started before its token: an ACP prompt or a prompt image opens it
        // first. When an ended turn is kept, it is that turn's instead: its
        // `prepareTurn` opens it with no token just before its late commit,
        // while this turn's writes before now carried the ended token. A turn
        // an earlier token opened keeps that token.
        if (self.turn_open and !self.turn_stale and self.turn_token == 0) self.turn_token = if (keep) self.ended_turn else self.capture_turn;
        return @fromBackingInt(self.capture_turn);
    }

    const SaveWorkspaceCaptureError = error{
        InvalidWorkspaceCapture,
        WorkspaceCaptureTooLarge,
        /// `turn` has ended: its `commitTurnWithCaptures` landed or a later
        /// `beginCaptureTurn` replaced it.
        WorkspaceCaptureTurnClosed,
    } || WriteError;

    /// Saves `payload`, one repository's workspace capture for `turn`, as a
    /// `workspace_capture` item outside the streamed pieces, so it never
    /// supersedes the turn and never reaches the model's messages (D98).
    /// `payload` is an encoded JSON object this does not interpret, at most
    /// `max_workspace_capture_bytes`, without line breaks; the caller keeps
    /// whatever phase it names in step with `place`. Returns true when it is
    /// written now and false when it is held: an end until
    /// `commitTurnWithCaptures`, a start until its turn's first write or that
    /// commit. A crash or `close` before then loses what is held, and so
    /// does the next `beginCaptureTurn`. A refused payload, a closed turn or
    /// a failed write keeps nothing.
    pub fn saveWorkspaceCapture(self: *Session, turn: CaptureTurn, payload: []const u8, place: CapturePlace) SaveWorkspaceCaptureError!bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const token = @backingInt(turn);
        if (token == 0 or (token != self.capture_turn and token != self.ended_turn)) {
            debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason=turn_closed held=1", .{self.id()});
            return error.WorkspaceCaptureTurnClosed;
        }
        try checkWorkspaceCapture(self.alloc, payload);
        try self.captures.ensureUnusedCapacity(self.alloc, 1);
        const data = try self.alloc.dupe(u8, payload);
        errdefer self.alloc.free(data);
        // Only the turn this token opened takes it now: a failed turn left
        // open waits for the fresh turn that replaces it, and a turn opened
        // for an earlier commit never takes it.
        const now = place == .start and self.turn_open and !self.turn_stale and self.turn_token == token;
        if (now) _ = try self.write(&.{.{ .item = capturePiece(data) }});
        self.captures.appendAssumeCapacity(.{ .data = data, .place = place, .turn = token, .written = now });
        return now;
    }

    /// Appends the start captures of `opener`, a capture token, not on
    /// disk yet to the write that opens its turn; `startedTurn` marks them
    /// written once that write lands. Only that token's captures go.
    fn appendHeldStarts(self: *const Session, a: Allocator, batch: *std.ArrayList(sm.Event), opener: u64) !void {
        if (opener == 0) return;
        for (self.captures.items) |capture| {
            if (capture.turn == opener and capture.place == .start and !capture.written) try batch.append(a, .{ .item = capturePiece(capture.data) });
        }
    }

    fn clearCaptures(self: *Session) void {
        for (self.captures.items) |capture| self.alloc.free(capture.data);
        self.captures.clearRetainingCapacity();
    }

    /// Forgets the captures of token `turn`, keeping the others in order.
    fn clearCapturesOf(self: *Session, turn: u64) void {
        var kept: usize = 0;
        for (self.captures.items) |capture| {
            if (capture.turn == turn) {
                self.alloc.free(capture.data);
            } else {
                self.captures.items[kept] = capture;
                kept += 1;
            }
        }
        self.captures.shrinkRetainingCapacity(kept);
    }

    /// Forgets the captures of token `turn`, a turn that did not commit.
    /// When the open turn is that turn's and holds some of them, it is the
    /// failed turn, left open: the next write closes it as superseded
    /// rather than adding to it, so readers drop it with its captures
    /// (D98). Token 0 holds nothing.
    fn dropCapturesOf(self: *Session, turn: u64, reason: []const u8) void {
        if (turn == 0) return;
        self.traceDroppedCapturesOf(turn, reason);
        for (self.captures.items) |capture| {
            if (capture.turn == turn and capture.written and self.turn_open and self.turn_token == turn) self.turn_stale = true;
        }
        self.clearCapturesOf(turn);
    }

    /// Names what a drop discards: captures held in memory, and captures
    /// already in the open turn, which its supersede discards.
    fn traceDroppedCaptures(self: *const Session, reason: []const u8) void {
        self.traceDroppedCapturesOf(null, reason);
    }

    const DroppedCaptures = struct { held: usize, written: usize };

    /// Counts the captures a drop discards: token `turn`'s only, or every
    /// token's when null.
    fn droppedCaptureCounts(self: *const Session, turn: ?u64) DroppedCaptures {
        var counts: DroppedCaptures = .{ .held = 0, .written = 0 };
        for (self.captures.items) |capture| {
            if (turn) |token| if (capture.turn != token) continue;
            if (capture.written) counts.written += 1 else counts.held += 1;
        }
        return counts;
    }

    /// Traces `counts` for a drop, when it discards any capture.
    fn logDroppedCaptures(self: *const Session, reason: []const u8, counts: DroppedCaptures) void {
        if (counts.held + counts.written > 0) debug_trace.logf("session", "event=sessions_v2_workspace_captures_dropped session={s} reason={s} held={d} written={d}", .{ self.id(), reason, counts.held, counts.written });
    }

    /// `traceDroppedCaptures` for token `turn`'s captures only, or every
    /// token's when null.
    fn traceDroppedCapturesOf(self: *const Session, turn: ?u64, reason: []const u8) void {
        if (!debug_trace.isScopeEnabled("session")) return;
        self.logDroppedCaptures(reason, self.droppedCaptureCounts(turn));
    }

    /// Saves a call a command made through `fx mcp call` in the open turn,
    /// as it ends (`bridge_call_type`). The shell call that follows the
    /// command is still running, so the turn is open; with none open,
    /// nothing is written and the caller logs the row as dropped.
    pub fn saveBridgeCall(self: *Session, record: types.BridgeCallRecord) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open) return error.NoOpenTurn;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        _ = try self.write(&.{.{ .item = .{ .type = bridge_call_type, .data = try encodeBridgeCall(a, record) } }});
    }

    /// Marks the open turn as one that stopped between steps for an
    /// upgrade's restart, after its record was saved clean. The next launch
    /// continues it as the same turn (`interruptedRequest`). Returns false
    /// when no turn is open, or when the open turn is a failed one left open
    /// (D98), which writes nothing.
    pub fn markYielded(self: *Session) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open or self.turn_stale) return false;
        _ = try self.write(&.{.{ .item = .{ .type = yielded_type, .data = "{}" } }});
        return true;
    }

    /// Gives the session the host's flag that says the person cancelled the
    /// open turn, and starts the cancel marker, which writes the turn's
    /// `turn_cancelling` mark once the flag is set and the host calls
    /// `wakeCancelMarker` (D108). The host sets the flag only for a cancel
    /// the person or a parent asked for, never for a close or a shutdown, and
    /// clears it before it opens the next turn. `flag` outlives the session.
    pub fn watchCancel(self: *Session, flag: *const std.atomic.Value(bool)) void {
        self.cancel_intent.store(flag, .release);
        // The sessions that watch a cancel own the marker: the end of the
        // last one stops it (`destroyInner`, `RULES.md` R3.9).
        if (!self.watches_cancel) {
            self.watches_cancel = true;
            cancel_marker.hold();
        }
        if (!cancel_marker.start(markCancelledTurns)) {
            debug_trace.logf("session", "event=sessions_v2_cancel_marker_unavailable session={s} marks=at_close", .{self.id()});
        }
    }

    /// `watchCancel`, and the session sets `synced` once the cancel's mark
    /// is synced, for a host that shows "Cancelling" until then
    /// (`tests/tla/recovery/Resume.tla` ShownCancelKept). `synced` outlives
    /// the session, and the host clears it before it opens the next turn.
    pub fn watchCancelSynced(self: *Session, flag: *const std.atomic.Value(bool), synced: *std.atomic.Value(bool)) void {
        self.cancel_synced.store(synced, .release);
        self.watchCancel(flag);
    }

    const MarkResult = enum { none, written, busy };

    /// For the cancel marker: writes the open turn's cancel mark when its
    /// host flag is set and no mark is there yet. Never waits for a lock.
    fn markCancelled(self: *Session) MarkResult {
        const flag = self.cancel_intent.load(.acquire) orelse return .none;
        if (!flag.load(.seq_cst)) return .none;
        // A test can leave every mark to the close.
        if (write_test_controls.cancelMarkDeferred() and !closing_marks.load(.seq_cst)) return .none;
        const io = io_mod.getIo();
        if (!self.mutex.tryLock()) return .busy;
        defer self.mutex.unlock(io);
        if (!self.cancelNeedsMarkLocked()) return .none;
        if (!self.host.write_lock.tryLock()) return .busy;
        defer self.host.write_lock.unlock(io);
        self.writeCancelMarkHeld();
        return .written;
    }

    /// The open turn is one the person cancelled and has no mark yet. The
    /// flag is read under this session's lock, after which no turn of the
    /// host's next prompt can open, so a flag set for an ended turn never
    /// marks the next one.
    /// A turn the close marked closed takes no cancel mark: a cancel that
    /// came after the close's mark loses to it, and the next launch
    /// continues the turn (`tests/tla/recovery/HeadlessClose.tla`
    /// LateCancelLoses, CloseResumes).
    fn cancelNeedsMarkLocked(self: *const Session) bool {
        if (!self.turn_open or self.turn_stale or self.turn_cancel_marked or self.turn_closing_marked) return false;
        const flag = self.cancel_intent.load(.acquire) orelse return false;
        return flag.load(.seq_cst);
    }

    /// The open turn is one the person cancelled, marked or not.
    fn cancelAskedLocked(self: *const Session) bool {
        return self.turn_cancel_marked or self.cancelNeedsMarkLocked();
    }

    /// For the session's own close: writes the open turn's cancel mark when
    /// the person cancelled it and the marker has not, and reports whether
    /// the person cancelled it.
    fn markCancelledForClose(self: *Session) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.cancelAskedLocked()) return false;
        if (self.turn_cancel_marked) return true;
        self.host.write_lock.lockUncancelable(io);
        defer self.host.write_lock.unlock(io);
        self.writeCancelMarkHeld();
        return true;
    }

    /// Writes and syncs the open turn's cancel mark; the caller holds this
    /// session's lock and `host.write_lock`. A failed write is traced and
    /// not tried again, so the turn's own end, or the next launch's repair
    /// of an open turn, decides.
    fn writeCancelMarkHeld(self: *Session) void {
        self.turn_cancel_marked = true;
        _ = self.writeLocked(&.{.turn_cancelling}) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_cancel_mark_failed session={s} err={s}", .{ self.id(), @errorName(err) });
            return;
        };
        debug_trace.logf("session", "event=sessions_v2_cancel_marked session={s} turn={d}", .{ self.id(), self.last_turn });
        if (self.cancel_synced.load(.acquire)) |synced| synced.store(true, .seq_cst);
        write_test_controls.noteCancelMarkSynced();
    }

    /// Writes the close mark into the open turn, once, and leaves the turn
    /// open; from then on the session refuses every other thread's end of a
    /// turn that did not complete (`closing`, `admit`). Called by
    /// `closeOpenTurns` under the registry lock, and by `close`. A turn the
    /// person cancelled gets no close mark: its cancel mark decides, and a
    /// cancel that reached the session after the close's wait for the marks,
    /// but before this lock, gets its mark here (CloseKeepsCancel). Returns
    /// whether it wrote the close mark.
    fn markClosing(self: *Session) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=session_busy", .{self.id()});
            return false;
        }
        defer self.mutex.unlock(io);
        if (!io_mod.lockWithin(&self.host.write_lock, io_mod.close_wait_ms)) {
            debug_trace.logf("session", "event=sessions_v2_closing_skipped session={s} reason=write_busy", .{self.id()});
            return false;
        }
        defer self.host.write_lock.unlock(io);
        // Under the write lock, which `admit` reads it under: from here
        // on no end of a turn that did not complete lands, whatever the turn.
        self.closing = true;
        if (!self.turn_open or self.turn_stale or self.turn_closing_marked) return false;
        // The cancel's mark is no end of the turn, so `admit` lets it through.
        if (self.cancelAskedLocked()) {
            if (!self.turn_cancel_marked) self.writeCancelMarkHeld();
            return false;
        }
        _ = self.writeLocked(&.{.{ .item = .{ .type = closing_type, .data = "{}" } }}) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_closing_failed session={s} err={s}", .{ self.id(), @errorName(err) });
            return false;
        };
        self.turn_closing_marked = true;
        return true;
    }

    /// Says the next turn this session opens continues the turn that yielded
    /// before it, whose execution `base` is as the yielded checkpoint holds
    /// it; null says it continues nothing. Those pieces are in the log
    /// already, so a continuation whose first write starts with them writes
    /// only what follows (`continuedSkip`). A yielded checkpoint's results
    /// already have output handles, so `withResultFiles` stores no blob here.
    /// A base that cannot be read leaves the copy format, which is always safe.
    /// `crashes` is the continued turn's abrupt deaths so far, which its marker
    /// carries (`Continuation.crashes`).
    pub fn setContinuesYielded(self: *Session, base: ?*const types.ExecutionMemory, crashes: u8) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const execution = base orelse {
            // The caller put the yielded turn back into the history, so its number returns too (RULES R1.8).
            self.giveUpContinuation();
            return;
        };
        self.clearContinuation();
        // The caller took the yielded turn out of the history, so its number
        // leaves `turn_numbers` too (RULES R1.8). Taken even in the copy format,
        // which then numbers its own turn.
        var from: ?u64 = null;
        const newest = if (self.turn_numbers.items.len > 0) self.turn_numbers.items[self.turn_numbers.items.len - 1] else null;
        if (newest) |number| {
            _ = self.turn_numbers.pop();
            from = number;
        } else {
            debug_trace.logf("session", "event=sessions_v2_continued_number_missing session={s}", .{self.id()});
        }
        self.continuation = .{ .marker_pending = true, .crashes = crashes, .from = from, .trim = self.trim };
        const identities = self.baseIdentities(withoutDisplayRecords(execution.*)) catch |err| {
            debug_trace.logf("session", "event=sessions_v2_continued_base_unavailable session={s} err={s} dropped=base", .{ self.id(), @errorName(err) });
            return;
        };
        self.continuation.?.base = identities;
    }

    /// Ends a continuation that did not reach fx's history, such as one whose
    /// commit failed. Its open log turn is dropped (`dropOpenTurn`): it closes
    /// as superseded, which readers drop whole, so the stopped turn stands
    /// again for a resume (`interruptedRequest`) and the next turn continues
    /// nothing. The stopped turn's number goes back into `turn_numbers`, the
    /// caller puts the turn back as it took it, and fx's cut is the one the
    /// give-up's superseded item says, which a reload reads too
    /// (`givenUpStart`). A supersede that cannot be written leaves the turn
    /// open and stale, so the next write closes it first (D98).
    pub fn endFailedContinuation(self: *Session) void {
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = end: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :end self.endFailedContinuationLocked();
        };
        _ = holdIfRefused(result) catch |err| {
            // The turn stays open for the close to mark (`holdIfRefused`
            // held a refused drop), or stale for the next write to close.
            debug_trace.logf("session", "event=sessions_v2_failed_continuation_left_open session={s} err={s}", .{ self.id(), @errorName(err) });
        };
    }

    /// `endFailedContinuation`, with `mutex` held. Returns the drop's error.
    fn endFailedContinuationLocked(self: *Session) !void {
        var dropped: anyerror!void = {};
        const start = self.givenUpStart();
        if (self.turn_open and self.open_continued) {
            // Dropped as any turn fx leaves out is, with its captures and no
            // marker for the next turn.
            self.dropOpenTurnLocked("failed_continuation") catch |err| {
                // A drop the close refused leaves a turn that is not stale:
                // the close marks it, and the next launch continues it.
                if (err != error.TurnEndHeld) self.turn_stale = true;
                dropped = err;
            };
        }
        self.trim = if (start.keep_tool_steps != 0 or start.keep_steering != 0)
            .{ .turn = start.keep_from_turn, .tool_steps = start.keep_tool_steps, .steering = start.keep_steering }
        else
            .{};
        debug_trace.logf("session", "event=sessions_v2_given_up_start session={s} keep_from={?d} tool_steps={d} steering={d}", .{ self.id(), start.keep_from_turn, start.keep_tool_steps, start.keep_steering });
        self.giveUpContinuation();
        return dropped;
    }

    /// Ends the continuation without its turn: the stopped turn's number goes
    /// back into `turn_numbers`, as the caller puts the turn back (RULES R1.8).
    fn giveUpContinuation(self: *Session) void {
        const from = self.continuedFrom();
        self.clearContinuation();
        if (from) |number| self.turn_numbers.append(self.alloc, number) catch |err|
            debug_trace.logf("session", "event=sessions_v2_continued_number_lost session={s} err={s}", .{ self.id(), @errorName(err) });
    }

    /// Forgets the continuation, once its turn commits or fx gives it up.
    fn clearContinuation(self: *Session) void {
        if (self.continuation) |*continuation| continuation.deinit(self.alloc);
        self.continuation = null;
    }

    /// The stopped turn's log number the continuation took, if any.
    fn continuedFrom(self: *const Session) ?u64 {
        const continuation = self.continuation orelse return null;
        return continuation.from;
    }

    /// The continuation whose marker the next turn this session opens starts
    /// with, if any.
    fn markedContinuation(self: *Session) ?*Continuation {
        const continuation = if (self.continuation) |*value| value else return null;
        return if (continuation.marker_pending) continuation else null;
    }

    /// Where fx's history starts once it leaves the open continuation out:
    /// the kept turns, then the stopped turn as fx took it, with the cut it
    /// had when the continuation began. A compaction inside the continuation
    /// that kept no turn before the stopped one cut its chain, and that cut
    /// goes with the continuation. One value: the give-up's superseded item
    /// carries it, fx's history takes its cut from it, and a reload starts
    /// there (`tests/tla/session/HistoryReadBack.tla` LiveIsReload).
    fn givenUpStart(self: *const Session) HistoryStart {
        const from = self.continuedFrom();
        const first: ?u64 = for (self.turn_numbers.items) |number| {
            if (number) |kept| break kept;
        } else from;
        const kept = first orelse return .{};
        const chain_first = from != null and kept == from.?;
        const trim = if (chain_first) self.continuation.?.trim else self.trim;
        if (trim.turn != kept) return .{ .keep_from_turn = kept };
        return .{ .keep_from_turn = kept, .keep_tool_steps = trim.tool_steps, .keep_steering = trim.steering };
    }

    /// Saves `status` in the open turn as a `model_recovery` item. With no
    /// turn open, nothing is written and the caller logs the status as
    /// dropped.
    pub fn saveModelRecovery(self: *Session, status: types.RouteRecoveryStatus) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (!self.turn_open) return error.NoOpenTurn;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
        var out: std.Io.Writer.Allocating = .init(a);
        try status.report(&label_buf).writeJson(&out.writer);
        _ = try self.write(&.{.{ .item = .{ .type = model_recovery_type, .data = out.written() } }});
    }

    /// The record's item, and after it, when the write goes before a send
    /// fx made on its own, that send's `own_resend` item. The record keeps
    /// the form every fx reads (`parseRecoveryRecord`).
    fn appendRecoveryItems(self: *Session, a: Allocator, items: *std.ArrayList(sm.Event), record: types.RecoveryRecordWrite) !void {
        const bytes: []u8 = switch (record) {
            .keep => return,
            .save => |value| try recoveryRecordData(a, value.record),
            .clear => try a.dupe(u8, "{\"record\":null}"),
        };
        try items.append(a, .{ .item = try self.itemAs(a, recovery_type, bytes) });
        if (record != .save) return;
        const resend = record.save.own_resend orelse return;
        try items.append(a, .{ .item = try self.itemAs(a, own_resend_type, try ownResendData(a, resend)) });
    }

    /// The model request a crash or a close left unfinished in the newest
    /// turn: the record of its newest `recovery` piece, null when its
    /// response had arrived or none was saved, and when it was saved. Null
    /// when the newest turn ended otherwise, has no prompt, or completed.
    /// Whether every turn ran in `workspace` (`sm.Session.ranOnlyIn`).
    pub fn ranOnlyIn(self: *Session, workspace: []const u8) !bool {
        return self.handle.ranOnlyIn(self.alloc, workspace);
    }

    pub const PendingAcceptedImage = struct {
        id: usize,
        path: []u8,
        media_type: []u8,
        snapshot_path: []u8,
        snapshot_sha256: []u8,

        pub fn deinit(self: PendingAcceptedImage, alloc: Allocator) void {
            alloc.free(self.path);
            alloc.free(self.media_type);
            alloc.free(self.snapshot_path);
            alloc.free(self.snapshot_sha256);
        }
    };

    /// Accepted prompts read from the session log. Caller owns `ids`, `texts`,
    /// `images`, and `unreadable_ids`, and frees them with `deinit(alloc)`.
    pub const PendingAcceptedInputs = struct {
        ids: []u64,
        texts: [][]u8,
        images: [][]PendingAcceptedImage,
        unreadable_ids: []u64 = &.{},

        pub fn deinit(self: *PendingAcceptedInputs, alloc: Allocator) void {
            for (self.texts) |t| alloc.free(t);
            alloc.free(self.texts);
            for (self.images) |list| {
                for (list) |img| img.deinit(alloc);
                alloc.free(list);
            }
            alloc.free(self.images);
            alloc.free(self.ids);
            alloc.free(self.unreadable_ids);
            self.* = undefined;
        }
    };

    /// Records `input_accepted` without fsync and returns the assigned id,
    /// strictly above `last_seq` and any earlier id on this handle. Texts larger
    /// than `max_inline_piece_bytes` are stored as a session blob like `itemAs`
    /// when the session is live on disk. Allocates no returned memory.
    pub fn recordInputAccepted(self: *Session, text: []const u8) !u64 {
        return self.recordInputAcceptedWithImages(text, &.{});
    }

    /// As `recordInputAccepted`, also storing snapshot file references (never
    /// image bytes) for each attachment that has a snapshot path and SHA-256.
    pub fn recordInputAcceptedWithImages(
        self: *Session,
        text: []const u8,
        images: []const types.ImageAttachment,
    ) !u64 {
        if (comptime !durable_sessions_enabled) return 0;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const known_last_seq = blk: {
            self.host.write_lock.lockUncancelable(io_mod.getIo());
            defer self.host.write_lock.unlock(io_mod.getIo());
            break :blk self.last_seq;
        };
        const next_from_seq = std.math.add(u64, known_last_seq, 1) catch return error.InvalidArgument;
        const input_id = @max(self.next_input_id, next_from_seq);

        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const image_refs = try buildAcceptedImageRefs(a, images);

        if (text.len > max_inline_piece_bytes) {
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
            if (self.handle.putBlob(text)) |hash| {
                const refs = [_][]const u8{&hash};
                _ = try self.write(&.{.{ .input_accepted = .{
                    .id = input_id,
                    .text = try blobRefData(a, &hash),
                    .blobs = &refs,
                    .images = image_refs,
                } }});
                self.next_input_id = input_id +| 1;
                return input_id;
            } else |err| switch (err) {
                // Before turn 1, the session is held in memory without a blobs directory.
                error.InvalidTransition => {},
                else => return err,
            }
        }
        _ = try self.write(&.{.{ .input_accepted = .{
            .id = input_id,
            .text = text,
            .images = image_refs,
        } }});
        self.next_input_id = input_id +| 1;
        return input_id;
    }

    fn buildAcceptedImageRefs(
        a: Allocator,
        images: []const types.ImageAttachment,
    ) ![]const sm.Body.InputAcceptedImage {
        if (images.len == 0) return &.{};
        var refs: std.ArrayList(sm.Body.InputAcceptedImage) = .empty;
        for (images) |img| {
            const snap_path = img.snapshot_path orelse {
                debug_trace.logf("session", "event=input_accepted_image_skipped id={d} reason=no_snapshot_path", .{img.id});
                continue;
            };
            const snap_sha = img.snapshot_sha256 orelse {
                debug_trace.logf("session", "event=input_accepted_image_skipped id={d} reason=no_snapshot_sha256", .{img.id});
                continue;
            };
            if (img.id == 0 or img.path.len == 0 or img.media_type.len == 0) continue;
            try refs.append(a, .{
                .id = img.id,
                .path = img.path,
                .media_type = img.media_type,
                .snapshot_path = snap_path,
                .snapshot_sha256 = snap_sha,
            });
        }
        return refs.items;
    }

    /// Records `input_withdrawn` for `input_id`. Allocates no returned memory.
    pub fn recordInputWithdrawn(self: *Session, input_id: u64) !void {
        if (comptime !durable_sessions_enabled) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        _ = try self.write(&.{.{ .input_withdrawn = .{ .id = input_id } }});
    }

    /// Records `input_withdrawn` for all `ids` in one batch write. Allocates
    /// only internal scratch memory.
    pub fn recordInputsWithdrawn(self: *Session, ids: []const u64) !void {
        if (comptime !durable_sessions_enabled) return;
        if (ids.len == 0) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const events = try arena.allocator().alloc(sm.Event, ids.len);
        for (ids, events) |input_id, *event| event.* = .{ .input_withdrawn = .{ .id = input_id } };
        _ = try self.write(events);
    }

    /// A reader of this session's log for background pending-input restore.
    /// Retains the session's `BlobHost` and never touches `*Session`, so the
    /// session can close while the background scan runs.
    pub fn pendingInputsReader(self: *Session) PendingInputsReader {
        if (comptime !durable_sessions_enabled) {
            return .{
                .store = self.store,
                .host = self.host,
                .up_to_seq = null,
            };
        }
        BlobHost.retain(self.host);
        return .{
            .store = self.store,
            .host = self.host,
            .up_to_seq = self.opened_last_seq,
        };
    }

    fn scanPendingAcceptedInputs(
        src: Source,
        alloc: Allocator,
        up_to_seq: ?u64,
        cancel_requested: ?*const std.atomic.Value(bool),
    ) !PendingAcceptedInputs {
        if (comptime !durable_sessions_enabled) return .{};
        const AcceptedItem = struct {
            id: u64,
            text: ?[]u8 = null,
            images: []PendingAcceptedImage = &.{},
            unreadable_err: ?anyerror = null,
        };
        var accepted: std.ArrayList(AcceptedItem) = .empty;
        var moved = false;
        errdefer if (!moved) {
            for (accepted.items) |item_entry| {
                if (item_entry.text) |t| alloc.free(t);
                for (item_entry.images) |img| img.deinit(alloc);
                alloc.free(item_entry.images);
            }
            accepted.deinit(alloc);
        };
        var settled: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer settled.deinit(alloc);

        var from: sm.From = .start;
        while (true) {
            if (cancel_requested) |flag| {
                if (flag.load(.acquire)) return error.PendingInputRestoreCancelled;
            }
            var page = try src.readTo(alloc, from, .forward, replay_page_lines);
            defer page.deinit();
            var reached_limit = false;
            for (page.entries) |entry| {
                if (up_to_seq) |limit| {
                    if (entry.seq > limit) {
                        reached_limit = true;
                        break;
                    }
                }
                const body = entry.body orelse continue;
                switch (body) {
                    .input_accepted => |a| {
                        if (acceptedInputText(src, alloc, a)) |copy| {
                            if (dupePendingAcceptedImages(alloc, a.images)) |imgs| {
                                accepted.append(alloc, .{ .id = a.id, .text = copy, .images = imgs }) catch |append_err| {
                                    alloc.free(copy);
                                    for (imgs) |img| img.deinit(alloc);
                                    alloc.free(imgs);
                                    return append_err;
                                };
                            } else |err| {
                                alloc.free(copy);
                                switch (err) {
                                    error.InvalidSessionFormat => try accepted.append(alloc, .{ .id = a.id, .unreadable_err = err }),
                                    else => return err,
                                }
                            }
                        } else |err| switch (err) {
                            error.InvalidSessionFormat => try accepted.append(alloc, .{ .id = a.id, .unreadable_err = err }),
                            else => return err,
                        }
                    },
                    .input_delivered, .input_withdrawn => |r| {
                        try settled.put(alloc, r.id, {});
                    },
                    else => {},
                }
            }
            if (reached_limit) break;
            if (page.damaged) return error.Corrupt;
            from = .{ .at = page.next orelse break };
        }

        var pending_count: usize = 0;
        var unreadable_count: usize = 0;
        for (accepted.items) |item_entry| {
            if (settled.contains(item_entry.id)) continue;
            if (item_entry.text != null) {
                pending_count += 1;
            } else {
                unreadable_count += 1;
            }
        }
        const ids = try alloc.alloc(u64, pending_count);
        errdefer alloc.free(ids);
        const texts = try alloc.alloc([]u8, pending_count);
        errdefer alloc.free(texts);
        const images_out = try alloc.alloc([]PendingAcceptedImage, pending_count);
        errdefer alloc.free(images_out);
        const unreadable_ids = try alloc.alloc(u64, unreadable_count);
        moved = true;

        var out: usize = 0;
        var bad_out: usize = 0;
        for (accepted.items) |item_entry| {
            if (settled.contains(item_entry.id)) {
                if (item_entry.text) |t| alloc.free(t);
                for (item_entry.images) |img| img.deinit(alloc);
                alloc.free(item_entry.images);
            } else if (item_entry.text) |t| {
                ids[out] = item_entry.id;
                texts[out] = t;
                images_out[out] = item_entry.images;
                out += 1;
            } else {
                const err = item_entry.unreadable_err orelse error.InvalidSessionFormat;
                debug_trace.logf("session", "event=accepted_input_unreadable id={d} err={s}", .{ item_entry.id, @errorName(err) });
                unreadable_ids[bad_out] = item_entry.id;
                bad_out += 1;
            }
        }
        accepted.deinit(alloc);
        return .{
            .ids = ids,
            .texts = texts,
            .images = images_out,
            .unreadable_ids = unreadable_ids,
        };
    }

    fn dupePendingAcceptedImages(
        alloc: Allocator,
        refs: []const sm.Body.InputAcceptedImage,
    ) ![]PendingAcceptedImage {
        if (refs.len == 0) return &.{};
        const out = try alloc.alloc(PendingAcceptedImage, refs.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |img| img.deinit(alloc);
            alloc.free(out);
        }
        for (refs) |ref| {
            const img_id = std.math.cast(usize, ref.id) orelse return error.InvalidSessionFormat;
            const path = try alloc.dupe(u8, ref.path);
            errdefer alloc.free(path);
            const media_type = try alloc.dupe(u8, ref.media_type);
            errdefer alloc.free(media_type);
            const snapshot_path = try alloc.dupe(u8, ref.snapshot_path);
            errdefer alloc.free(snapshot_path);
            const snapshot_sha256 = try alloc.dupe(u8, ref.snapshot_sha256);
            out[built] = .{
                .id = img_id,
                .path = path,
                .media_type = media_type,
                .snapshot_path = snapshot_path,
                .snapshot_sha256 = snapshot_sha256,
            };
            built += 1;
        }
        return out;
    }

    fn acceptedInputText(src: Source, alloc: Allocator, accepted: sm.Body.InputAccepted) ![]u8 {
        if (blobRefOf(accepted.text)) |hash| {
            const listed = for (accepted.blobs) |ref| {
                if (std.mem.eql(u8, ref, hash)) break true;
            } else false;
            if (listed) {
                return src.store.manager.getBlob(alloc, src.id, hash) catch |err| switch (err) {
                    error.NotFound, error.Corrupt => {
                        debug_trace.logf("session", "event=sessions_v2_blob_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                        return error.InvalidSessionFormat;
                    },
                    else => |e| return e,
                };
            }
        }
        return alloc.dupe(u8, accepted.text);
    }

    /// The request of the log's newest turn when a crash or a closed window
    /// stopped it, read back from its end. Turns closed as superseded after
    /// it, such as a continuation that failed (`endFailedContinuation`), are
    /// passed over, since readers drop them whole. Null when no turn is open
    /// and the newest other turn did not stop that way, or has no prompt.
    pub fn interruptedRequest(self: *Session) !?InterruptedRequest {
        var state = try self.handle.state(self.alloc);
        defer state.deinit(self.alloc);
        if (state.last_interrupted == null or state.open_turn != null) return null;
        var found: InterruptedRequest = .{ .record = null, .saved_ms = 0 };
        var record_seen = false;
        var has_prompt = false;
        var marked_closed = false;
        var yield_scan: YieldScan = .{};
        // The newest end read, until the line before it shows whether its
        // turn was superseded; the superseded turn passed over; the turn read.
        var newest_end: ?sm.Body.Interrupted = null;
        var passing: ?u64 = null;
        var stopped: ?sm.Body.Interrupted = null;
        var stale: StaleRecord = .{};
        var from: sm.From = .end;
        scan: while (true) {
            var page = try self.source().readTo(self.alloc, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (stale.ended != null) {
                    if (try stale.read(self, page.arena.allocator(), body)) break :scan;
                    continue;
                }
                if (stopped == null) {
                    if (passing) |turn| {
                        if (body == .turn_started and body.turn_started.turn == turn) passing = null;
                        continue;
                    }
                    if (newest_end) |ended| {
                        newest_end = null;
                        if (body == .item and std.mem.eql(u8, body.item.type, superseded_type)) {
                            passing = ended.turn;
                            continue;
                        }
                        switch (ended.reason) {
                            .crash, .closed => {},
                            .cancel, .failed => {
                                stale.ended = ended;
                                if (try stale.read(self, page.arena.allocator(), body)) break :scan;
                                continue;
                            },
                        }
                        stopped = ended;
                    } else switch (body) {
                        .turn_interrupted => |ended| {
                            newest_end = ended;
                            continue;
                        },
                        .turn_committed, .turn_started => return null,
                        else => continue,
                    }
                }
                switch (body) {
                    .turn_started => |started| if (started.turn == stopped.?.turn) break :scan,
                    .item => |piece| {
                        yield_scan.item(piece.type);
                        if (found.saved_ms == 0) found.saved_ms = entry.ts_ms;
                        if (std.mem.eql(u8, piece.type, itemType(.turn_completed).?)) return null;
                        if (std.mem.eql(u8, piece.type, itemType(.user).?)) has_prompt = true;
                        if (std.mem.eql(u8, piece.type, closing_type)) marked_closed = true;
                        if (std.mem.eql(u8, piece.type, continued_type)) {
                            found.crashes = continuedCrashes(page.arena.allocator(), try self.source().pieceData(page.arena.allocator(), piece));
                        }
                        if (record_seen or !std.mem.eql(u8, piece.type, recovery_type)) continue;
                        record_seen = true;
                        found.saved_ms = entry.ts_ms;
                        found.record = parseRecoveryRecord(try self.source().pieceData(page.arena.allocator(), piece));
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        if (stale.ended) |ended| {
            // The turn's end wins over a record saved in it: an end that took
            // the session's lock between a close's save and its mark is a real
            // end, so the record that save left clean is stale. Nothing
            // resumes the turn, and no crash is counted
            // (`tests/tla/recovery/HeadlessClose.tla` CloseResumes).
            if (stale.record) |record| debug_trace.logf("session", "event=sessions_v2_stale_record_ignored session={s} turn={d} end={t} clean={}", .{ self.id(), ended.turn, ended.reason, recovery_rules.closedCleanly(record) });
            return null;
        }
        if (!has_prompt) return null;
        found.yielded = yield_scan.yielded();
        // A close marks the turn, or saves its request clean; a closed
        // window ends it as closed.
        const clean_close = if (found.record) |record| recovery_rules.closedCleanly(record) else false;
        const closed = stopped.?.reason == .closed or marked_closed or clean_close;
        const stop: recovery_rules.Stop = if (found.yielded) .yield else if (closed) .close else .crash;
        found.crashes = recovery_rules.crashesAfter(found.crashes, stop);
        return found;
    }

    /// What `interruptedRequest` reads of a newest turn that ended `cancel`
    /// or `failed`: the record of its newest record piece, if it holds one.
    const StaleRecord = struct {
        ended: ?sm.Body.Interrupted = null,
        record: ?[32]u8 = null,
        seen: bool = false,

        /// Reads one line of the ended turn, newest first. True once it
        /// reached the turn's start.
        fn read(stale: *StaleRecord, session: *Session, a: Allocator, body: sm.Body) !bool {
            switch (body) {
                .turn_started => |started| return started.turn == stale.ended.?.turn,
                .item => |piece| if (!stale.seen and std.mem.eql(u8, piece.type, recovery_type)) {
                    stale.seen = true;
                    stale.record = parseRecoveryRecord(try session.source().pieceData(a, piece));
                },
                else => {},
            }
            return false;
        }
    };

    /// See `interruptedRequest`.
    pub const InterruptedRequest = struct {
        record: ?[32]u8,
        /// `ts` of the line that saved the record, or of the turn's newest
        /// piece when no record was saved.
        saved_ms: u64,
        /// The turn's newest item is the yield marker: it stopped between
        /// steps for an upgrade's restart, and continues as the same turn.
        yielded: bool = false,
        /// The turn's abrupt deaths so far, this one included when it crashed.
        /// Saturates at 255 (`tests/tla/recovery/Recovery.tla` CrashLoopStops).
        crashes: u8 = 0,
    };

    /// The step whose calls are running: its calls in their saved form, and
    /// the text of the message that issued them.
    pub const Running = struct {
        calls: []const types.ToolCall = &.{},
        assistant: ?[]const u8 = null,
    };

    /// Saves the calls not yet saved as running in the open turn, which the
    /// pieces above have just opened if it was not. A step's first save also
    /// keeps its message's text as an `assistant_running` item (D51). Not
    /// its provider replay, which binds to all of that message's calls.
    fn saveRunning(self: *Session, a: Allocator, running: Running) !void {
        var batch: std.ArrayList(sm.Event) = .empty;
        var ids: std.ArrayList([]const u8) = .empty;
        for (running.calls) |call| {
            if (self.isRunning(call.id)) continue;
            const bytes = try encodePiece(a, .{ .tool_call = conversationToolCall(call) });
            try batch.append(a, .{ .item = try self.itemAs(a, running_type, bytes) });
            try ids.append(a, call.id);
        }
        if (batch.items.len == 0) return;
        const text = running.assistant orelse "";
        if (text.len > 0) {
            const bytes = try encodePiece(a, .{ .assistant = .{ .text = text } });
            try batch.insert(a, 0, .{ .item = try self.itemAs(a, running_assistant_type, bytes) });
        }
        _ = try self.write(batch.items);
        try self.running.ensureUnusedCapacity(self.alloc, ids.items.len);
        for (ids.items) |call_id| self.running.appendAssumeCapacity(try self.alloc.dupe(u8, call_id));
    }

    fn isRunning(self: *const Session, call_id: []const u8) bool {
        return containsId(self.running.items, call_id);
    }

    /// A copy of `execution` in which each tool result has what the commit
    /// gives it (`session_log.externalizeConversationTurnResults`): the same
    /// preview, and, without a result file, the same handle and size, so its
    /// streamed piece is the committed one. A result backed only by its
    /// command replay has no file before then. Each file is written once a
    /// turn.
    fn withResultFiles(self: *Session, a: Allocator, execution: types.ExecutionMemory) !types.ExecutionMemory {
        var copy = execution;
        copy.tool_steps = try a.dupe(types.ToolExecutionStep, execution.tool_steps);
        for (copy.tool_steps) |*step| {
            step.tool_results = try a.dupe(types.PersistedToolResult, step.tool_results);
            for (step.tool_results) |*result| {
                // A result its tool already stored, such as a clipped
                // read_tool_result page, still gets the commit's preview.
                if (result.preview == null) result.preview = try result_store.previewText(a, result.output, result_store.preview_bytes);
                if (result.output_handle != null) continue;
                const handle = self.stored_results.get(result.tool_call_id) orelse blk: {
                    const stored = try result_store.storeLargeResultManaged(self.alloc, try self.capabilityLocked(), result.tool_call_id, result.tool_name, result.output);
                    errdefer self.alloc.free(stored);
                    const key = try self.alloc.dupe(u8, result.tool_call_id);
                    errdefer self.alloc.free(key);
                    try self.stored_results.put(self.alloc, key, stored);
                    break :blk stored;
                };
                // Copied: a superseded turn frees the cache before its pieces are written.
                result.output_handle = try a.dupe(u8, handle);
                result.stored_output_bytes = result.output.len;
            }
        }
        return copy;
    }

    /// Appends `events` (already encoded) as items, then `tail`, starting
    /// the turn first if none is open. One durable batch, except that a
    /// blob needs a published session with an open turn before it. Either
    /// way one write, under one hold of `host.write_lock` and one `admit`.
    /// Writes `events` as the open turn's items, opening it first if it is
    /// not open. When the user piece is among them and someone other than
    /// the user wrote it, an `author` item follows it, once: a stream writes
    /// each piece once, and a superseded turn is written afresh.
    /// `opener` is the capture token of the turn written, as for
    /// `openTurnLocked`.
    fn writePieces(self: *Session, a: Allocator, events: []const Event, encoded: []const []u8, tail: []const sm.Event, author: types.MessageAuthor, opener: u64) !void {
        const io = io_mod.getIo();
        self.host.write_lock.lockUncancelable(io);
        defer self.host.write_lock.unlock(io);
        // One decision for every batch, blob, and line of this write, before
        // any of it lands; only `tail` can end the turn (`admit`).
        const admitted = try self.admit(tail);
        // Encoded before the turn opens: an item above the inline limit goes
        // to a blob, which needs a published session (`itemAs`).
        const reviews = try a.alloc(?[]u8, events.len);
        for (events, reviews) |event, *review| review.* = try encodeFileReview(a, event);
        const displays = try a.alloc(?[]u8, events.len);
        for (events, displays) |event, *display| display.* = try encodeToolDisplayOutput(a, event);
        var batch: std.ArrayList(sm.Event) = .empty;
        if (!self.turn_open) {
            try batch.append(a, .turn_started);
            if (self.markedContinuation()) |continuation| try batch.append(a, try continuedItem(a, continuation.extends(), continuation.crashes));
            // Held start captures go with the line that starts the turn (D98).
            try self.appendHeldStarts(a, &batch, opener);
            const needs_blob = for (encoded, reviews, displays) |bytes, review, display| {
                if (bytes.len > max_inline_piece_bytes) break true;
                if (review) |data| if (data.len > max_inline_piece_bytes) break true;
                if (display) |data| if (data.len > max_inline_piece_bytes) break true;
            } else false;
            if (needs_blob) {
                _ = try self.writeHeld(admitted, batch.items);
                self.startedTurn(opener);
                batch.clearRetainingCapacity();
            }
        }
        for (events, encoded, reviews, displays) |event, bytes, review, display| {
            // Before the interruption, which ends the turn when replay reads it.
            if (try encodeCancelledCommand(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, cancelled_command_type, data) });
            }
            if (try encodeCancelledWait(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, cancelled_wait_type, data) });
            }
            try batch.append(a, .{ .item = try self.item(a, std.meta.activeTag(event), bytes) });
            if (comptime durable_sessions_enabled) {
                switch (event) {
                    .user => |u| if (u.input_id) |input_id| try batch.append(a, .{ .input_delivered = .{ .id = input_id } }),
                    .steering => |s| if (s.input_id) |input_id| try batch.append(a, .{ .input_delivered = .{ .id = input_id } }),
                    else => {},
                }
            }
            if (review) |data| try batch.append(a, .{ .item = try self.itemAs(a, file_review_type, data) });
            if (try encodeSubagentStarted(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, subagent_started_type, data) });
            }
            if (try encodeOpenedRecord(a, event)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, opened_record_type, data) });
            }
            if (display) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, tool_display_output_type, data) });
            }
            if (event == .user and author != .user) {
                try batch.append(a, .{ .item = try self.itemAs(a, author_type, try encodeAuthor(a, author)) });
            }
            if (try takenReportData(a, event, author)) |data| {
                try batch.append(a, .{ .item = try self.itemAs(a, child_report_type, data) });
            }
        }
        try batch.appendSlice(a, tail);
        if (batch.items.len == 0) return;
        _ = try self.writeHeld(admitted, batch.items);
        if (!self.turn_open) self.startedTurn(opener);
    }

    /// A turn started on disk for `opener`; it holds that capture token's
    /// starts (`appendHeldStarts`).
    fn startedTurn(self: *Session, opener: u64) void {
        self.last_turn += 1;
        self.turn_open = true;
        self.turn_closing_marked = false;
        self.turn_cancel_marked = false;
        registerOpenTurn(self);
        // A cancel that came while the turn's first write ran found no open
        // turn to mark, and the marker went back to its wait: wake it now.
        if (self.cancelNeedsMarkLocked()) cancel_marker.wake();
        self.turn_token = opener;
        // The marker was written with this turn when it continues a yielded one.
        const marked = self.markedContinuation();
        self.open_extends = if (marked) |continuation| continuation.extends() else false;
        self.open_continued = marked != null;
        self.open_cut_copy = false;
        if (marked) |continuation| continuation.marker_pending = false;
        if (opener != 0) self.markStartsWritten(opener);
    }

    fn markStartsWritten(self: *Session, opener: u64) void {
        for (self.captures.items) |*capture| {
            if (capture.turn == opener and capture.place == .start) capture.written = true;
        }
    }

    /// A continuation's marker: `extends` when the yielded turn's pieces are in
    /// the log before it; otherwise `{}`, the copy format, where the turn's
    /// pieces follow in full. A count above 0 adds `"crashes":N`, which older
    /// readers ignore (`continuedExtends`, `continuedCrashes`). `a` owns the data.
    fn continuedItem(a: Allocator, extends: bool, crashes: u8) !sm.Event {
        if (crashes == 0) return .{ .item = .{ .type = continued_type, .data = if (extends) continued_extends_data else "{}" } };
        const data = if (extends)
            try a.print("{{\"extends\":true,\"crashes\":{d}}}", .{crashes})
        else
            try a.print("{{\"crashes\":{d}}}", .{crashes});
        return .{ .item = .{ .type = continued_type, .data = data } };
    }

    /// The identities of the pieces `base` builds, as its yielded turn wrote
    /// them: the same pieces `appendProgressWithRecord` builds for it, after
    /// the user piece. Caller owns the list. A result whose blob is missing
    /// stops the list there, as the progress rebuild does.
    fn baseIdentities(self: *Session, base: types.ExecutionMemory) !std.ArrayList(PieceIdentity) {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var events: std.ArrayList(Event) = .empty;
        session_event.appendExecutionConversationEvents(a, &events, try self.withResultFiles(a, base)) catch |err| switch (err) {
            error.ConversationArtifactRequired => {},
            else => return err,
        };
        var identities: std.ArrayList(PieceIdentity) = .empty;
        errdefer {
            freePieceIdentities(self.alloc, identities.items);
            identities.deinit(self.alloc);
        }
        for (events.items) |event| {
            const identity = try pieceIdentity(self.alloc, event);
            errdefer if (identity.call_id) |call_id| self.alloc.free(call_id);
            try identities.append(self.alloc, identity);
        }
        return identities;
    }

    /// Drops the continuation's base, if one is under way (`Continuation.clearBase`).
    fn clearContinuedBase(self: *Session) void {
        if (self.continuation) |*continuation| continuation.clearBase(self.alloc);
    }

    /// How many of `events`' pieces after the user piece the continuing turn
    /// must not write: the base's pieces, which the log holds in the yielded
    /// turn already. They match one for one, or the turn is written in full
    /// (`continued_mismatch`), a copy the reader drops whole. Caller holds the
    /// mutex and `events` starts with the user piece.
    fn continuedSkip(self: *Session, events: []const Event) !usize {
        const continuation = self.continuation orelse return 0;
        const base = continuation.base.items;
        if (base.len == 0) return 0;
        if (events.len >= 1 + base.len and samePieces(events[1 .. 1 + base.len], base)) {
            debug_trace.logf("session", "event=sessions_v2_continued_extends session={s} base={d} written={d}", .{ self.id(), base.len, events.len - base.len });
            return base.len;
        }
        debug_trace.logf("session", "event=sessions_v2_continued_mismatch session={s} base={d} events={d} dropped=base_copy", .{ self.id(), base.len, events.len });
        if (self.turn_open) try self.supersedeOpenTurn("continued_mismatch");
        self.markContinuationAgain();
        return 0;
    }

    /// The continuation's turn is written afresh as a full copy, so the next
    /// turn this session opens starts with its marker again, without `extends`.
    fn markContinuationAgain(self: *Session) void {
        const continuation = if (self.continuation) |*value| value else return;
        continuation.clearBase(self.alloc);
        continuation.marker_pending = true;
    }

    // -- a conversion's import (D56) -----------------------------------------

    /// Writes a turn as v1 framed it: its pieces, then its end. One v1
    /// never ended gets the end v1's next writable open gives it, a failed
    /// interruption.
    fn importFramed(self: *Session, a: Allocator, events: []const Event, open: bool) !void {
        const all = if (open) try std.mem.concat(a, Event, &.{ events, &.{.{ .interrupted = .{ .reason = .failed } }} }) else events;
        // v1 had subagent results only as tool results: every turn is the user's.
        try self.importTurn(a, all, .user);
    }

    /// Writes a whole turn with its bodies as blobs, as a commit does.
    fn importWhole(self: *Session, a: Allocator, turn: types.HistoryTurn) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var copy = turn;
        const stores = switch (copy) {
            .assistant => |entry| storesBodies(entry.execution),
            .interrupted => |entry| storesBodies(entry.execution),
            .compacted_summary => return error.InvalidConversationFrame,
        };
        if (stores) try self.openTurnLocked(0);
        try session_log.externalizeConversationTurnResults(a, &copy, try self.capabilityLocked());
        var events: std.ArrayList(Event) = .empty;
        try session_event.appendHistoryTurnConversationEvents(a, &events, copy);
        try self.importTurn(a, events.items, openingAuthor(copy));
    }

    /// Saves each image of `events`' user items as this session's blob, as
    /// a turn's start saves a prompt's (D89), so a converted session names
    /// its images by blob too. An image the store refuses keeps its bytes
    /// inline. The caller holds the mutex.
    fn saveImportedImages(self: *Session, events: []const Event) !void {
        for (events) |event| switch (event) {
            .user => |user| for (user.images) |image| {
                const bytes = image.inline_data orelse continue;
                const digest = image.snapshot_sha256 orelse continue;
                _ = self.savePromptImageLocked(bytes, digest) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    debug_trace.logf("session", "event=sessions_v2_prompt_image_inline session={s} image={d} reason={s}", .{ self.id(), image.id, @errorName(err) });
                    continue;
                };
            },
            else => {},
        };
    }

    /// `events`, a turn's pieces, ended by the last one.
    fn importTurn(self: *Session, a: Allocator, turn_events: []const Event, author: types.MessageAuthor) !void {
        if (turn_events.len < 2) return error.InvalidConversationFrame;
        const events = try a.dupe(Event, turn_events);
        try self.saveImportedImages(events);
        const encoded = try a.alloc([]u8, events.len);
        for (events, encoded) |event, *bytes| bytes.* = try self.encodeEvent(a, event);
        const end: sm.Event = switch (events[events.len - 1]) {
            .turn_completed => .turn_committed,
            .interrupted => |interruption| .{ .turn_interrupted = switch (interruption.reason) {
                .cancelled => .cancel,
                .failed => .failed,
            } },
            else => return error.InvalidConversationFrame,
        };
        try self.writePieces(a, events, encoded, &.{end}, author, 0);
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
    }

    /// Lets go of an import, published or not. A published one is opened
    /// again as any session is.
    fn dropImport(self: *Session) void {
        // Before the handle goes, as in `close`.
        unregisterOpenTurn(self);
        if (builtin.is_test) if (test_handle_closing) |hook| hook();
        self.host.detach();
        self.handle.release();
        self.destroyInner();
    }

    /// How many of `encoded` the open turn already holds. A streamed piece
    /// that differs from the final turn is a bug, except one case: a turn
    /// that decided its effort again after a compaction inside it changes
    /// its saved `turn_effort` piece (D106). Either way the stale turn is
    /// closed as superseded and the whole turn is written afresh, never
    /// mixed, so the trace line names it a mismatch.
    /// `phase` and `results`, the rebuild's tool result count, only name
    /// the decision in the session trace, which the driver of
    /// `tests/tla/session/TurnStreamTrace.tla` replays.
    fn streamedPrefix(self: *Session, encoded: []const []u8, phase: StreamPhase, results: usize) !usize {
        // A failed turn left open is never the one to continue (D98).
        if (self.turn_open and self.turn_stale) try self.supersedeOpenTurn("failed_turn");
        const streamed = self.streamed.items;
        const held = if (self.turn_open) streamed.len else 0;
        const reparsed: ?usize = if (self.turn_open) reparsedPrefix(self.alloc, streamed, encoded) else 0;
        debug_trace.logf("session", "event=sessions_v2_stream session={s} phase={s} held={d} kept={d} results={d} reparsed={d}", .{
            self.id(), @tagName(phase), held, if (reparsed != null) held else 0, results, reparsed orelse 0,
        });
        if (!self.turn_open) return 0;
        if (reparsed != null) return streamed.len;
        debug_trace.logf("session", "event=sessions_v2_stream_mismatch session={s} streamed={d} final={d} dropped=stale_turn", .{ self.id(), streamed.len, encoded.len });
        try self.supersedeOpenTurn("stream_mismatch");
        return 0;
    }

    /// Drops the open turn, if one is open, as a superseded turn: readers drop
    /// it whole and nothing resumes it. A host calls this when it leaves a
    /// turn out of its history, so the turn never closes as interrupted. Its
    /// held workspace captures go with it, and a continuation it was does not
    /// mark the next turn as one (D98).
    pub fn dropOpenTurn(self: *Session, reason: []const u8) !void {
        if (builtin.is_test) if (test_before_turn_end_lock) |hook| hook();
        const result = drop: {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            break :drop self.dropOpenTurnLocked(reason);
        };
        return holdIfRefused(result);
    }

    /// `dropOpenTurn`, with `mutex` held.
    fn dropOpenTurnLocked(self: *Session, reason: []const u8) !void {
        if (!self.turn_open) return;
        const token = self.turn_token;
        // The supersede marks the open turn's captures as not written, so they are counted first.
        const dropped = self.droppedCaptureCounts(token);
        // A continuation fx leaves out is given up: its close says where the history starts now.
        if (self.open_continued) self.given_up_start = self.givenUpStart();
        try self.supersedeOpenTurn(reason);
        if (token != 0) {
            self.logDroppedCaptures("dropped_turn", dropped);
            self.clearCapturesOf(token);
            if (self.capture_turn == token) self.capture_turn = 0;
            if (self.ended_turn == token) self.ended_turn = 0;
        }
        if (self.continuation) |*continuation| continuation.marker_pending = false;
    }

    /// Closes the open turn as superseded, which readers drop whole; the
    /// next write starts the turn afresh, with its start captures again
    /// (D98). A given-up continuation's close carries its history start
    /// (`given_up_start`), also when a later write closes it.
    fn supersedeOpenTurn(self: *Session, reason: []const u8) !void {
        debug_trace.logf("session", "event=sessions_v2_turn_superseded session={s} reason={s}", .{ self.id(), reason });
        const was_continued = self.open_continued;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const data = if (self.given_up_start) |start| try jsonValue(arena.allocator(), start) else "{}";
        _ = try self.write(&.{
            .{ .item = .{ .type = superseded_type, .data = data } },
            .{ .turn_interrupted = .failed },
        });
        self.given_up_start = null;
        self.supersedes += 1;
        self.turn_open = false;
        unregisterOpenTurn(self);
        self.turn_stale = false;
        self.open_extends = false;
        self.open_continued = false;
        self.open_cut_copy = false;
        self.turn_token = 0;
        self.clearStreamed();
        for (self.captures.items) |*capture| capture.written = false;
        // RULES R1.8: the fresh turn that replaces a superseded continuation is a
        // continuation too, in the copy format, so the reader drops the held
        // turn and the copy keeps its own number. The next write that opens a
        // turn reads the pending marker (`markedContinuation`, from
        // `openTurnLocked` and `writePieces`), so both paths write it.
        if (was_continued) self.markContinuationAgain();
    }

    /// One piece as an item; a large one goes to a blob.
    fn item(self: *Session, a: Allocator, kind: PieceKind, bytes: []u8) !sm.Piece {
        return self.itemAs(a, itemType(kind) orelse return error.InvalidConversationFrame, bytes);
    }

    fn itemAs(self: *Session, a: Allocator, item_type: []const u8, bytes: []u8) !sm.Piece {
        if (bytes.len <= max_inline_piece_bytes) return .{ .type = item_type, .data = bytes };
        const hash = try self.handle.putBlob(bytes);
        const hash_copy = try a.dupe(u8, &hash);
        const refs = try a.alloc([]const u8, 1);
        refs[0] = hash_copy;
        return .{
            .type = item_type,
            .data = try blobRefData(a, hash_copy),
            .blobs = refs,
        };
    }

    // -- compaction ----------------------------------------------------------

    /// Records a compaction. The history after it starts with the summary,
    /// then the retained turns, which the log already holds.
    pub fn commitCompaction(
        self: *Session,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: bool,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const cut = retained_from orelse types.ContextHistoryCut{ .turns = self.turn_numbers.items.len };
        const first_kept = turnSlot(self.turn_numbers.items, cut.turns);
        var keep_from: ?u64 = null;
        // Whether `keep_from` is the turn the cut falls in.
        var cut_turn = false;
        for (self.turn_numbers.items[first_kept..], 0..) |number, slot| {
            if (number) |n| {
                keep_from = n;
                cut_turn = slot == 0;
                break;
            }
        }
        // A failed turn left open is not the active turn: its fresh turn is
        // not on disk yet (D98).
        if (keep_from == null and active_prefix and self.turn_open and !self.turn_stale) {
            // An open `extends` continuation is its chain's turn, numbered by its first turn (RULES R1.8).
            keep_from = if (self.open_extends) self.continuedFrom() orelse self.last_turn else self.last_turn;
            cut_turn = true;
        }
        // A cut inside a turn counts from where fx's view of that turn starts,
        // past what an earlier compaction inside it covered (D87).
        const trim: Trim = if (!cut_turn) .{} else if (self.trim.turn == keep_from) .{
            .turn = keep_from,
            .tool_steps = self.trim.tool_steps + cut.tool_steps,
            .steering = self.trim.steering + cut.steering,
        } else .{ .turn = keep_from, .tool_steps = cut.tool_steps, .steering = cut.steering };
        if (trim.tool_steps != 0 or trim.steering != 0) {
            debug_trace.logf("session", "event=sessions_v2_compaction_cut session={s} turn={?d} tool_steps={d} steering={d}", .{ self.id(), trim.turn, trim.tool_steps, trim.steering });
        }
        const data: CompactedData = .{
            .summary = .{ .text = summary.summary },
            .removed_turn_count = summary.removed_turn_count,
            .compaction_count = summary.compaction_count,
            .keep_from_turn = keep_from,
            .keep_tool_steps = trim.tool_steps,
            .keep_steering = trim.steering,
        };
        _ = self.write(&.{.{ .compacted = try jsonValue(arena.allocator(), data) }}) catch |err| {
            // Some or all of the line may be in the log, and the session
            // refuses every later write (D29, D40): only a reopen reads what
            // the log holds, so every host says to reopen.
            if (writeMayHaveLanded(err)) {
                debug_trace.logf("session", "event=sessions_v2_compaction_uncertain session={s} err={s}", .{ self.id(), @errorName(err) });
                return error.SessionPersistenceUncertain;
            }
            return err;
        };
        self.trim = if (trim.tool_steps != 0 or trim.steering != 0) trim else .{};
        // fx's history is now the summary, then the retained turns.
        var kept: std.ArrayList(?u64) = .empty;
        errdefer kept.deinit(self.alloc);
        try kept.append(self.alloc, null);
        try kept.appendSlice(self.alloc, self.turn_numbers.items[first_kept..]);
        self.turn_numbers.deinit(self.alloc);
        self.turn_numbers = kept;
    }

    /// Where fx's raw history turn `turn` sits in `numbers`. A compaction cut
    /// counts only raw turns, while `numbers` also holds the summary's slot.
    /// Returns `numbers.len` when the history has no such turn.
    fn turnSlot(numbers: []const ?u64, turn: usize) usize {
        var seen: usize = 0;
        for (numbers, 0..) |number, slot| {
            if (number == null) continue;
            if (seen == turn) return slot;
            seen += 1;
        }
        return numbers.len;
    }

    // -- settings ------------------------------------------------------------

    pub fn setPreferences(self: *Session, preferences: session_codec.DurableSessionPreferences) !void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        _ = try self.write(&.{.{ .set = .{ .key = .prefs, .value = try encodePreferences(arena.allocator(), preferences, self.instructions) } }});
    }

    // -- children (D22) ------------------------------------------------------

    /// Every child of this session as its log folds them, in first-spawn
    /// order. Free with `freeChildren`.
    pub fn children(self: *Session, alloc: Allocator) ![]Child {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        return childrenOf(alloc, &state);
    }

    /// The children this session had at the end of the turn before
    /// `before_turn`, a `ForkPoint.turn`, each as its newest work stood
    /// then: what `fork` can copy (D97). Free with `freeChildren`.
    pub fn forkChildren(self: *Session, alloc: Allocator, before_turn: u64) ![]Child {
        if (before_turn == 0) return error.InvalidForkPoint;
        var state = try self.store.manager.stateAt(self.id(), .{ .turn = before_turn - 1 });
        defer state.deinit(self.store.manager.gpa);
        return childrenOf(alloc, &state);
    }

    fn childrenOf(alloc: Allocator, state: *const sm.State) ![]Child {
        const out = try alloc.alloc(Child, state.children.items.len);
        var built: usize = 0;
        errdefer {
            for (out[0..built]) |child| freeChild(alloc, child);
            alloc.free(out);
        }
        for (state.children.items) |child| {
            const id_copy = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id_copy);
            const work_copy = try alloc.dupe(u8, child.work_id);
            errdefer alloc.free(work_copy);
            const spawn_copy = if (child.spawn_data) |data| try alloc.dupe(u8, data) else null;
            errdefer if (spawn_copy) |data| alloc.free(data);
            out[built] = .{
                .id = id_copy,
                .work_id = work_copy,
                .open = child.open,
                .outcome = child.outcome,
                .spawn_data = spawn_copy,
                .finish_data = if (child.finish_data) |data| try alloc.dupe(u8, data) else null,
                .seq = child.seq,
            };
            built += 1;
        }
        return out;
    }

    /// Appends child lines as one durable batch. The manager refuses a spawn
    /// while that child has unfinished work, and a finish for other work.
    pub fn appendChildLines(self: *Session, lines: []const ChildLine) !void {
        if (lines.len == 0) return;
        const events = try self.alloc.alloc(sm.Event, lines.len);
        defer self.alloc.free(events);
        for (lines, events) |line, *event| event.* = switch (line) {
            .spawned => |spawned| .{ .child_spawned = .{ .child = spawned.child, .work_id = spawned.work_id, .data = spawned.data } },
            .finished => |finished| .{ .child_finished = .{ .child = finished.child, .work_id = finished.work_id, .outcome = finished.outcome, .data = finished.data } },
        };
        _ = try self.write(events);
    }

    pub fn setPermissions(self: *Session, state: session_permission_state.State) !void {
        const value = try session_codec.encodePermissionState(self.alloc, state);
        defer self.alloc.free(value);
        _ = try self.write(&.{.{ .set = .{ .key = .permissions, .value = value } }});
    }

    // -- an ACP client's settings (D46) ---------------------------------------

    /// The system prompt the ACP client gave this session, or null. Caller
    /// owns it.
    pub fn clientPrompt(self: *Session, alloc: Allocator) !?[]u8 {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).client_prompt orelse return null;
        return try alloc.dupe(u8, try decodeSavedText(sa, raw));
    }

    /// Keeps the ACP client's system prompt with the session; the same
    /// prompt again writes nothing.
    pub fn setClientPrompt(self: *Session, text: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        try self.putSetting(scratch.allocator(), .client_prompt, try jsonString(scratch.allocator(), text));
    }

    /// The MCP tool identities this session recorded for replay, as their
    /// JSON object, or null. Caller owns it.
    pub fn toolIdentities(self: *Session, alloc: Allocator) !?[]u8 {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const raw = (try self.handle.state(scratch.allocator())).tool_identities orelse return null;
        return try alloc.dupe(u8, raw);
    }

    /// Keeps the session's tool identity record, a JSON object; the same
    /// record again writes nothing.
    pub fn setToolIdentities(self: *Session, record_json: []const u8) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        try self.putSetting(scratch.allocator(), .tool_identities, record_json);
    }

    /// Writes `key` only when its value changed, in `sa`.
    fn putSetting(self: *Session, sa: Allocator, key: sm.SetKey, value: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const state = try self.handle.state(sa);
        const current = switch (key) {
            .client_prompt => state.client_prompt,
            .tool_identities => state.tool_identities,
            else => unreachable,
        };
        if (current) |stored| if (std.mem.eql(u8, stored, value)) return;
        _ = try self.write(&.{.{ .set = .{ .key = key, .value = value } }});
    }

    /// Adds one model reply's provider usage to the session's totals and
    /// writes them as `set usage`, so a run that is killed or times out
    /// keeps the usage of every reply it received (D92). A reply with no
    /// counts writes nothing.
    pub fn recordUsage(self: *Session, reply: types.Usage) !void {
        if (std.meta.eql(reply, types.Usage{})) return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        var total = self.usage orelse try self.savedUsage(sa);
        total.add(reply);
        const value = try std.json.Stringify.valueAlloc(sa, total, .{});
        _ = try self.write(&.{.{ .set = .{ .key = .usage, .value = value } }});
        self.usage = total;
    }

    /// The totals the log's newest `set usage` holds. A value written
    /// before D92, or one fx cannot read, counts from zero.
    fn savedUsage(self: *Session, sa: Allocator) !types.Usage {
        const raw = (try self.handle.state(sa)).usage orelse return .{};
        return decodeUsage(sa, raw) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                debug_trace.logf("session", "event=sessions_v2_usage_reset session={s} reason={s} dropped=saved_usage", .{ self.id(), @errorName(err) });
                return .{};
            },
        };
    }

    /// A title the user chose. It differs from the derived one, so a
    /// generated title never replaces it.
    pub fn rename(self: *Session, title: []const u8) !void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const value = try jsonString(self.alloc, title);
        defer self.alloc.free(value);
        _ = try self.write(&.{.{ .set = .{ .key = .title, .value = value } }});
        self.titled = true;
    }

    /// v1's rule: a generated title never replaces one the user chose, only
    /// none or the one derived from the first message.
    pub fn installGeneratedTitle(self: *Session, history: []const types.HistoryTurn, title: []const u8) !bool {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var state = try self.handle.state(a);
        defer state.deinit(a);
        if (state.title) |raw| {
            const current = try decodeSavedText(a, raw);
            var display = try session_display_metadata.deriveFromHistory(a, history);
            defer display.deinit(a);
            if (!display.present or !std.mem.eql(u8, current, display.title)) {
                debug_trace.logf("session", "event=title_generation_apply result=dropped reason=user_title_present", .{});
                return false;
            }
        }
        _ = try self.write(&.{.{ .set = .{ .key = .title, .value = try jsonString(a, title) } }});
        self.titled = true;
        return true;
    }

    // -- resume --------------------------------------------------------------

    /// Rebuilds fx's history and settings from the open log (`restoreFrom`),
    /// and keeps what later appends compare against: the last turn, the turn
    /// behind each history entry, and the stored usage and language.
    pub fn restore(self: *Session, alloc: Allocator) !Restored {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const state = try self.handle.state(sa);
        self.last_turn = state.last_turn;
        self.turn_numbers.clearRetainingCapacity();
        var restored = try restoreFrom(self.source(), alloc, sa, state, .{ .alloc = self.alloc, .list = &self.turn_numbers, .trim = &self.trim });
        errdefer restored.deinit(alloc);
        if (self.first_title) |value| self.alloc.free(value);
        self.first_title = null;
        if (self.root and state.title == null) {
            if (try deriveTitle(sa, restored.history)) |title| self.first_title = try self.alloc.dupe(u8, title);
        }
        if (state.language != null) {
            const owned = try self.alloc.dupe(u8, restored.language.view());
            if (self.language) |old| self.alloc.free(old);
            self.language = owned;
        }
        return restored;
    }

    /// Hands `visitor.append` every turn in the log, oldest first, as v1's
    /// conversation reader does: a compaction hides no turn from the
    /// transcript. Each turn is freed after its call, and pages are freed as
    /// they are read, so memory stays bounded by one page and one turn.
    /// Leaves the state resume keeps untouched. It reads only through the
    /// manager's thread-safe handle and changes no adapter state, so it
    /// takes no lock: a visitor may call back into this session, as the app
    /// does to read a command replay's side file while it draws a turn.
    pub fn visitHistory(self: *Session, alloc: Allocator, visitor: anytype) !void {
        var sink: VisitorSink(@TypeOf(visitor), .skip) = .{ .alloc = alloc, .visitor = visitor };
        try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
    }

    /// What a `visitHistory` reader does at a compaction summary. The
    /// transcript shows turns only, as v1's does, so a summary is never handed
    /// to the visitor.
    const AtSummary = enum {
        /// Replay on past it.
        skip,
        /// End the replay with `error.CycleEnd`: one cycle has been read.
        end_cycle,
    };

    /// The replay sink behind the `visitHistory` readers: hands each turn to
    /// the visitor, frees it, and counts it.
    fn VisitorSink(comptime Visitor: type, comptime at_summary: AtSummary) type {
        return struct {
            alloc: Allocator,
            visitor: Visitor,
            turns: usize = 0,

            fn turn(sink: *@This(), value: types.HistoryTurn, _: ?u64) !void {
                defer types.freeHistoryTurn(sink.alloc, value);
                sink.turns += 1;
                try sink.visitor.append(value);
            }

            fn summary(_: *@This(), _: []const u8) !void {
                switch (at_summary) {
                    .skip => {},
                    .end_cycle => return error.CycleEnd,
                }
            }
        };
    }

    /// `visitHistory` from the newest compaction on: the turns the transcript
    /// window holds after a resume (`transcript_window_shell.zig`), which are
    /// the blocks that finished after that compaction. Ctrl+O reads the older
    /// cycles from the log. Without a compaction it visits every turn. When no
    /// turn finished after the newest compaction, it visits the cycle before
    /// it instead and returns true: the window holds that cycle until the next
    /// turn ends, as it does live.
    pub fn visitHistorySinceCompaction(self: *Session, alloc: Allocator, visitor: anytype) !bool {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const state = try self.handle.state(scratch.allocator());
        var sink: VisitorSink(@TypeOf(visitor), .skip) = .{ .alloc = alloc, .visitor = visitor };
        const offset = state.compaction_offset orelse {
            try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
            return false;
        };
        const compaction: sm.Cursor = .{ .offset = offset, .seq = state.last_compaction_seq orelse return error.InvalidSessionFormat };
        try replay(self.source(), alloc, alloc, .{ .at = try self.source().cycleStart(scratch.allocator(), compaction) }, offset, ReplaySink.init(&sink));
        if (sink.turns > 0) return false;
        // The newest cycle has no turn yet: the cycle before it, read across
        // the newest compaction line, whose summary this sink ignores.
        const previous = (try self.previousCompactionCursor(alloc, compaction)).cursor;
        const from: sm.From = if (previous) |cursor| .{ .at = try self.source().cycleStart(scratch.allocator(), cursor) } else .start;
        try replay(self.source(), alloc, alloc, from, if (previous) |cursor| cursor.offset else null, ReplaySink.init(&sink));
        return sink.turns > 0;
    }

    /// What `previousCompactionCursor` found before a compaction line.
    pub const PreviousCompaction = struct {
        /// The compaction line, or null when the log starts first.
        cursor: ?sm.Cursor,
        /// The backward read stopped at a damaged line first: `cursor` is
        /// null, and the cycles from the damage back cannot be found.
        damaged: bool = false,
    };

    /// Where the cycle that ends at the compaction line `before` starts: the
    /// compaction line before it, read backward a page at a time, or none
    /// when the log starts first. With `before` null, the newest compaction
    /// line, from the folded state. Ctrl+O walks older cycles this way, so it
    /// reads only as much of the log as the cycles it shows.
    pub fn previousCompactionCursor(self: *Session, alloc: Allocator, before: ?sm.Cursor) !PreviousCompaction {
        const end = before orelse {
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            const state = try self.handle.state(scratch.allocator());
            const offset = state.compaction_offset orelse return .{ .cursor = null };
            return .{ .cursor = .{ .offset = offset, .seq = state.last_compaction_seq orelse return error.InvalidSessionFormat } };
        };
        const src = self.source();
        var from: sm.From = .{ .at = end };
        while (true) {
            var page = try src.readTo(alloc, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                if (entry.offset >= end.offset) continue;
                if (entry.kind == .compacted) return .{ .cursor = .{ .offset = entry.offset, .seq = entry.seq } };
            }
            if (page.damaged) {
                debug_trace.logf("session", "event=sessions_v2_cycle_scan_damaged session={s} before={d} dropped=older_cycles", .{ src.id, end.offset });
                return .{ .cursor = null, .damaged = true };
            }
            from = .{ .at = page.next orelse return .{ .cursor = null } };
        }
    }

    /// A reader of this session's log that another thread can keep after
    /// this call returns, such as the one that reads a cycle for Ctrl+O.
    /// Caller owns it; free it with `CycleReader.deinit` on any thread.
    pub fn cycleReader(self: *Session, alloc: Allocator) !CycleReader {
        const files_path = try alloc.dupe(u8, self.files_path);
        errdefer alloc.free(files_path);
        BlobHost.retain(self.host);
        return .{ .alloc = alloc, .store = self.store, .host = self.host, .files_path = files_path };
    }

    /// This open's report lines, the first time it is asked, so the reports
    /// a restart left owed are posted once however often its subagent host
    /// is enabled again. Null after that, and when the session has no
    /// subagents. Strings live in `arena`.
    pub fn pendingReportLines(self: *Session, arena: Allocator) !?[]ReportLine {
        if (self.reports_handed_out) return null;
        self.reports_handed_out = true;
        const folded = try self.children(arena);
        if (folded.len == 0) return null;
        return try self.reportLines(arena);
    }

    /// What this session's log says about its subagents' reports, oldest
    /// first: every work spawned and finished, with fx's data, and every
    /// report it took (`child_report`). Read from the start, past any
    /// compaction, since a report can stay owed across one. A fork's lines up
    /// to its fork point are its source's, and so are the subagents and
    /// reports they name, so they are left out, as the session manager does
    /// (`Identity.forkSeq`). Strings live in `arena`.
    pub fn reportLines(self: *Session, arena: Allocator) ![]ReportLine {
        const src = self.source();
        var lines: std.ArrayList(ReportLine) = .empty;
        var from: sm.From = .start;
        // Set from line 1, the session's `session_created`, as `stateAt` reads it: a later one does not move it.
        var fork_seq: u64 = 0;
        while (true) {
            var page = try src.read(arena, from, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (entry.seq == 1 and body == .session_created) {
                    if (body.session_created.forked_from) |origin| fork_seq = origin.seq;
                }
                if (entry.seq <= fork_seq) continue;
                switch (body) {
                    .child_spawned => |line| try lines.append(arena, .{ .spawned = .{
                        .child = try arena.dupe(u8, line.child),
                        .work_id = try arena.dupe(u8, line.work_id),
                        .data = if (line.data) |data| try arena.dupe(u8, data) else null,
                    } }),
                    .child_finished => |line| try lines.append(arena, .{ .finished = .{
                        .child = try arena.dupe(u8, line.child),
                        .work_id = try arena.dupe(u8, line.work_id),
                        .outcome = line.outcome,
                        .data = if (line.data) |data| try arena.dupe(u8, data) else null,
                    } }),
                    .item => |piece| {
                        if (!std.mem.eql(u8, piece.type, child_report_type)) continue;
                        const data = try src.pieceData(arena, piece);
                        const taken = (try decodeChildReport(arena, data)) orelse {
                            debug_trace.logf("session", "event=sessions_v2_child_report_unreadable session={s}", .{src.id});
                            continue;
                        };
                        try lines.append(arena, .{ .taken = .{ .child = taken.child, .work_id = taken.work_id } });
                    },
                    else => {},
                }
            }
            from = .{ .at = page.next orelse break };
        }
        return lines.toOwnedSlice(arena);
    }

    /// A prompt a fork can start before: the turn it opened and its text.
    pub const ForkPoint = struct {
        turn: u64,
        prompt: []u8,
    };

    /// Every prompt in the log, oldest first, for `fork` (D58): the turns the
    /// user or a parent agent opened. A turn a subagent's report or message
    /// opened is no prompt to fork before (D103).
    /// Caller owns the slice and each prompt; free with `freeForkPoints`.
    pub fn forkPoints(self: *Session, alloc: Allocator) ![]ForkPoint {
        const Sink = struct {
            alloc: Allocator,
            points: std.ArrayList(ForkPoint) = .empty,

            fn turn(sink: *@This(), value: types.HistoryTurn, number: ?u64) !void {
                defer types.freeHistoryTurn(sink.alloc, value);
                const user = switch (value) {
                    .assistant => |entry| entry.user,
                    .interrupted => |entry| entry.user,
                    .compacted_summary => return,
                };
                if (user.author == .child) return;
                const prompt = try sink.alloc.dupe(u8, user.text);
                errdefer sink.alloc.free(prompt);
                try sink.points.append(sink.alloc, .{ .turn = number orelse return error.InvalidConversationFrame, .prompt = prompt });
            }

            fn summary(_: *@This(), _: []const u8) !void {}
        };
        var sink: Sink = .{ .alloc = alloc };
        errdefer {
            for (sink.points.items) |point| alloc.free(point.prompt);
            sink.points.deinit(alloc);
        }
        try replay(self.source(), alloc, alloc, .start, null, ReplaySink.init(&sink));
        return sink.points.toOwnedSlice(alloc);
    }

    pub fn freeForkPoints(alloc: Allocator, points: []const ForkPoint) void {
        for (points) |point| alloc.free(point.prompt);
        alloc.free(points);
    }

    pub const Fork = struct {
        /// The fork holds every turn before this one (a `ForkPoint.turn`).
        before_turn: u64,
        workspace: []const u8,
        host: Host,
        /// The title the source shows; the fork gets it marked as a fork.
        title: ?[]const u8 = null,
        /// The children the fork takes a copy of, from `forkChildren` (D97).
        children: []const ChildCopy = &.{},
    };

    pub const ChildCopy = sm.ChildCopy;

    /// A new session holding this one's log up to the end of the turn before
    /// `options.before_turn`, under a new id (D58). The manager copies the
    /// lines and hard-links the blobs; this session is never written. The
    /// caller owns the fork, open for writing.
    pub fn fork(self: *Session, alloc: Allocator, options: Fork) !*Session {
        if (options.before_turn == 0) return error.InvalidForkPoint;
        io_mod.e2eFailIfDurableMutationAttempted();
        const handle = try self.store.manager.openFork(.{
            .source = self.id(),
            .at = .{ .turn = options.before_turn - 1 },
            .workspace = options.workspace,
            .host = options.host,
            .children = options.children,
        });
        errdefer handle.release();
        const copy = try init(alloc, self.store, handle, false);
        errdefer copy.destroyInner();
        try copy.openMoved();
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const state = try handle.state(arena.allocator());
        copy.last_turn = state.last_turn;
        copy.opened_last_seq = state.last_seq;
        copy.last_seq = state.last_seq;
        if (options.title) |title| try copy.rename(try forkTitle(arena.allocator(), title));
        traceWiring("Fork", copy.id(), "", copy.store.pid);
        return copy;
    }

    /// The session as v1's `DurableSessionState`, for hosts that restore
    /// through it, and its stored title. Caller owns both.
    pub fn durableState(self: *Session, alloc: Allocator, workspace: []const u8) !Resumed {
        var restored = try self.restore(alloc);
        defer restored.deinit(alloc);
        return resumedOf(alloc, &restored, self.id(), workspace);
    }

    pub const Info = struct {
        /// The stored title, decoded; owned by the caller.
        title: ?[]u8,
        /// The time of the newest message (D110); 0 before the publish.
        updated_ms: i64,
    };

    /// What a host shows about the open session.
    pub fn info(self: *Session, alloc: Allocator) !Info {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const st = try self.handle.state(sa);
        const title = if (st.title) |raw| try alloc.dupe(u8, try decodeSavedText(sa, raw)) else null;
        return .{ .title = title, .updated_ms = std.math.cast(i64, st.updated_ms) orelse 0 };
    }

    fn source(self: *Session) Source {
        return .{ .store = self.store, .id = self.id(), .handle = self.handle, .host = self.host, .files_path = self.files_path };
    }

    // -- the move off the side folder (D47) -----------------------------------

    /// Makes an older session one manager folder (D47,
    /// `tests/tla/session_manager/MoveSideFiles.tla`) on its first writable
    /// open, then loads the map its old handles resolve through. Every body
    /// in the side folder becomes a blob, the map from each old name to its
    /// blob is one more blob, and one batch records the map, every moved
    /// blob, and the client's settings from the old files.
    /// Then the terminal folder moves to `~/.fx/terminal/{id}` and the side
    /// folder goes. Each step can be repeated, so a crash at any point
    /// redoes the move on the next open.
    fn openMoved(self: *Session) !void {
        try self.moveSideFiles();
        try self.loadMovedMap();
        try self.loadRecords();
    }

    fn moveSideFiles(self: *Session) !void {
        var files_root = (try self.store.openProfileFolder(files_dir_name)) orelse return;
        defer files_root.close();
        const bodies = blk: {
            var side = (try io_mod.openVerifiedPrivateDirIfPresent(&files_root, self.id())) orelse return;
            defer side.close();
            break :blk try self.moveOut(&side);
        };
        files_root.dir.deleteTree(io_mod.getIo(), self.id()) catch |err| {
            // The next open redoes the move; every step is repeatable.
            debug_trace.logf("session", "event=sessions_v2_move_folder_kept session={s} err={s}", .{ self.id(), @errorName(err) });
            return;
        };
        debug_trace.logf("session", "event=sessions_v2_moved session={s} bodies={d}", .{ self.id(), bodies });
    }

    /// Every step of the move but the side folder's removal, in the order
    /// `tests/tla/session_manager/MoveSideFiles.tla` checks; returns how many bodies moved.
    fn moveOut(self: *Session, side: *io_mod.VerifiedDir) !usize {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const lines = try sideFileLines(scratch.allocator(), self.handle, side, &moved_body_folders, &.{}, &.{});
        {
            self.mutex.lockUncancelable(io_mod.getIo());
            defer self.mutex.unlock(io_mod.getIo());
            _ = try self.write(lines.events);
        }

        try self.moveTerminalFolder(side);
        return lines.bodies;
    }

    /// Renames `side/terminal` to `~/.fx/terminal/{id}/terminal`, the layout
    /// the terminal store keeps (D45). A terminal folder already there was
    /// moved by an earlier try.
    fn moveTerminalFolder(self: *Session, side: *io_mod.VerifiedDir) !void {
        const io = io_mod.getIo();
        _ = side.dir.statFile(io, terminal_dir_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return err,
        };
        var root = try self.store.makeProfileFolder(terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, self.id());
        defer owner.close();
        if (owner.dir.statFile(io, terminal_dir_name, .{ .follow_symlinks = false })) |_| {
            debug_trace.logf("session", "event=sessions_v2_move_terminal_kept session={s} reason=already_moved", .{self.id()});
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        try std.Io.Dir.rename(side.dir, terminal_dir_name, owner.dir, terminal_dir_name, io);
        io_mod.syncVerifiedDir(owner.dir) catch |err| debug_trace.logf("session", "event=sessions_v2_move_terminal_unsynced session={s} err={s}", .{ self.id(), @errorName(err) });
    }

    /// Reads the map a moved session's old names resolve through, once.
    fn loadMovedMap(self: *Session) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).moved_files orelse return;
        const map_hash = try decodeMapRef(sa, raw);
        const bytes = self.store.manager.getBlob(sa, self.id(), map_hash) catch |err| switch (err) {
            // A lost or damaged map damages the session, as a lost blob
            // does (D39); its old handles read as gone.
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_moved_map_unreadable session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
            else => |e| return e,
        };
        const map = try decodeBlobMap(sa, bytes);
        const host = self.host;
        try host.moved.ensureUnusedCapacity(host.alloc, @intCast(map.map.count()));
        for (map.map.keys(), map.map.values()) |key, value| {
            const hash = value.text;
            if (key.len > movedKeyMax or hash.len != artifact_digest.blob_hex_bytes) return error.InvalidSessionFormat;
            if (host.moved.contains(key)) continue;
            host.moved.putAssumeCapacity(try host.alloc.dupe(u8, key), hash[0..artifact_digest.blob_hex_bytes].*);
        }
    }

    /// Reads the compactor's records map (D50), once, as `loadMovedMap` reads
    /// the move's.
    fn loadRecords(self: *Session) !void {
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const sa = scratch.allocator();
        const raw = (try self.handle.state(sa)).compaction_records orelse return;
        const map_hash = try decodeMapRef(sa, raw);
        const bytes = self.store.manager.getBlob(sa, self.id(), map_hash) catch |err| switch (err) {
            // A lost or damaged map damages the session, as a lost blob
            // does (D39); its records read as gone.
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_records_map_unreadable session={s} err={s}", .{ self.id(), @errorName(err) });
                return;
            },
            else => |e| return e,
        };
        const map = try decodeBlobMap(sa, bytes);
        const host = self.host;
        host.mutex.lockUncancelable(io_mod.getIo());
        defer host.mutex.unlock(io_mod.getIo());
        try host.records.ensureUnusedCapacity(host.alloc, map.map.count());
        for (map.map.keys(), map.map.values()) |name, value| {
            const hash = value.text;
            session_child_store.SessionChildCapability.validateManagedName(name) catch return error.InvalidSessionFormat;
            if (hash.len != artifact_digest.blob_hex_bytes) return error.InvalidSessionFormat;
            if (host.records.contains(name)) continue;
            host.records.putAssumeCapacity(try host.alloc.dupe(u8, name), hash[0..artifact_digest.blob_hex_bytes].*);
        }
    }
};

/// The side-folder layouts an older session kept its bodies in (D47); the
/// first three are `movedFolder`'s, and `images` holds prompt images.
/// The folders whose files become blobs on a move or a conversion. A
/// converted v1 session's images go inside its prompts instead (D44).
const body_folders = [_][]const u8{ "tool-results", "logs/commands", "artifacts/web-fetch" };
const moved_body_folders = body_folders ++ [_][]const u8{"images"};

const SideFileLines = struct {
    events: []const sm.Event,
    bodies: usize,
};

/// The `set` lines that carry a side folder into `handle` (D46, D47): each
/// file of `folders` but those `left_out` names (`{folder}/{name}`, D62),
/// and each of `stored` (results an older format kept inline), put as a
/// blob and named in the moved map, which is one more blob, and the ACP
/// client's files. In `a`.
/// Whether `stored` holds the result body named `handle`.
fn storedInline(stored: []const v1_conversion.Stored, handle: []const u8) bool {
    const prefix = "tool-results/";
    for (stored) |entry| {
        if (entry.key.len == prefix.len + handle.len and std.mem.startsWith(u8, entry.key, prefix) and std.mem.endsWith(u8, entry.key, handle)) return true;
    }
    return false;
}

fn sideFileLines(a: Allocator, handle: sm.Session, side: *io_mod.VerifiedDir, folders: []const []const u8, stored: []const v1_conversion.Stored, left_out: []const []const u8) !SideFileLines {
    const io = io_mod.getIo();
    var bodies: std.ArrayList(Body) = .empty;
    var dirs: std.ArrayList(std.Io.Dir) = .empty;
    defer for (dirs.items) |dir| dir.close(io);
    for (folders) |folder| try listFolder(a, handle, side, folder, &dirs, &bodies);
    var kept: usize = 0;
    for (bodies.items) |body| {
        for (left_out) |key| {
            if (std.mem.eql(u8, key, body.key)) break;
        } else {
            bodies.items[kept] = body;
            kept += 1;
        }
    }
    bodies.shrinkRetainingCapacity(kept);
    try putBodies(handle, bodies.items);
    var moved: collections.StringArrayMap([]const u8) = .empty;
    try moved.ensureTotalCapacity(a, bodies.items.len + stored.len);
    for (bodies.items) |body| moved.putAssumeCapacity(body.key, try a.dupe(u8, &body.hash));
    for (stored) |body| moved.putAssumeCapacity(body.key, try a.dupe(u8, &(try handle.putBlob(body.bytes))));
    var map_json: std.Io.Writer.Allocating = .init(a);
    try text_utils.writeJsonCompact(moved, &map_json.writer);
    const map_hash = try a.dupe(u8, &(try handle.putBlob(map_json.written())));

    var events: std.ArrayList(sm.Event) = .empty;
    const value = try a.print("{{\"map\":\"{s}\"}}", .{map_hash});
    // One line per chunk of blobs keeps each line well under the limit;
    // the last one names the map, so the value is the same on each.
    var refs: std.ArrayList([]const u8) = .empty;
    try refs.appendSlice(a, moved.values());
    try refs.append(a, map_hash);
    var rest = refs.items;
    while (rest.len > 0) {
        const take = @min(rest.len, moved_refs_per_line);
        try events.append(a, .{ .set = .{ .key = .moved_files, .value = value, .blobs = rest[0..take] } });
        rest = rest[take..];
    }
    if (try readSideFile(a, side, moved_client_prompt_file, moved_client_prompt_max)) |text| {
        if (std.unicode.utf8ValidateSlice(text)) {
            try events.append(a, .{ .set = .{ .key = .client_prompt, .value = try jsonString(a, text) } });
        } else debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} file={s} reason=not_utf8", .{ handle.id(), moved_client_prompt_file });
    }
    if (try readSideFile(a, side, moved_tool_identities_file, moved_tool_identities_max)) |record| {
        if (try isJsonObject(a, record)) {
            try events.append(a, .{ .set = .{ .key = .tool_identities, .value = record } });
        } else debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} file={s} reason=not_a_json_object", .{ handle.id(), moved_tool_identities_file });
    }
    return .{ .events = events.items, .bodies = moved.count() };
}

/// A side file to put as a blob, named `key` (`{folder}/{name}`) in the
/// moved map.
const Body = struct {
    dir: std.Io.Dir,
    name: []const u8,
    key: []const u8,
    hash: BlobHost.Hash = undefined,
};

/// Lists each regular file of `side/{folder}`, keeping the folder open in
/// `dirs`. Anything else there is not fx's and is left for the side
/// folder's removal, with a trace.
fn listFolder(a: Allocator, handle: sm.Session, side: *io_mod.VerifiedDir, folder: []const u8, dirs: *std.ArrayList(std.Io.Dir), bodies: *std.ArrayList(Body)) !void {
    const io = io_mod.getIo();
    try dirs.ensureUnusedCapacity(a, 1);
    const dir = side.dir.openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    dirs.appendAssumeCapacity(dir);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or entry.name.len > 160) {
            debug_trace.logf("session", "event=sessions_v2_move_dropped session={s} folder={s} kind={s}", .{ handle.id(), folder, @tagName(entry.kind) });
            continue;
        }
        try bodies.append(a, .{ .dir = dir, .name = try a.dupe(u8, entry.name), .key = try a.print("{s}/{s}", .{ folder, entry.name }) });
    }
}

const PutBodyError = sm.AppendError || OpenRegularError || std.Io.File.StatError;
/// What `io_mod.openExistingReadOnlyRegularFile` can return.
const OpenRegularError = @typeInfo(@typeInfo(@TypeOf(io_mod.openExistingReadOnlyRegularFile)).@"fn".return_type.?).error_union.error_set;

/// Puts `bodies` as blobs, a few at a time: each waits on its own syncs
/// (D44), which then overlap.
fn putBodies(handle: sm.Session, bodies: []Body) PutBodyError!void {
    const Putter = struct {
        handle: sm.Session,
        bodies: []Body,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(bool) = .init(false),
        failure: PutBodyError = undefined,
        mutex: std.Io.Mutex = .init,

        fn run(putter: *@This()) void {
            while (!putter.failed.load(.acquire)) {
                const index = putter.next.fetchAdd(1, .monotonic);
                if (index >= putter.bodies.len) return;
                putter.put(&putter.bodies[index]) catch |err| {
                    putter.mutex.lockUncancelable(io_mod.getIo());
                    defer putter.mutex.unlock(io_mod.getIo());
                    if (!putter.failed.load(.monotonic)) putter.failure = err;
                    putter.failed.store(true, .release);
                };
            }
        }

        fn put(putter: *@This(), body: *Body) PutBodyError!void {
            const io = io_mod.getIo();
            var file = try io_mod.openExistingReadOnlyRegularFile(body.dir, body.name, .no_follow);
            defer file.close(io);
            body.hash = try putter.handle.putBlobFile(file, (try file.stat(io)).size);
        }
    };
    var putter: Putter = .{ .handle = handle, .bodies = bodies };
    var threads: [3]?std.Thread = @splat(null);
    for (&threads, 1..) |*thread, count| {
        if (bodies.len <= count) break;
        // Without a thread the others, and this one, do its share.
        thread.* = std.Thread.spawn(.{}, Putter.run, .{&putter}) catch null;
    }
    putter.run();
    for (threads) |thread| if (thread) |value| value.join();
    if (putter.failed.load(.acquire)) return putter.failure;
}
/// The side files an ACP client's settings came from, as `acp`'s
/// `client_instructions.file_name` and `tool_call_identities.file_name`
/// name them under the `client` folder (D46).
pub const moved_client_prompt_file = "client/system-prompt.txt";
pub const moved_tool_identities_file = "client/mcp-tool-identities.json";
const moved_client_prompt_max = 64 * 1024;
const moved_tool_identities_max = 256 * 1024;
/// Blobs listed on one `moved_files` line: about 270 KiB of hashes.
const moved_refs_per_line = 4096;

/// A side file's bytes, or null when it is missing; at most `max_bytes`.
fn readSideFile(a: Allocator, side: *io_mod.VerifiedDir, name: []const u8, max_bytes: usize) !?[]u8 {
    // Never waits on a FIFO or other special file put in its place.
    var file = io_mod.openExistingReadOnlyRegularFile(side.dir, name, .no_follow) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(a, &file, max_bytes + 1) catch |err| switch (err) {
        error.StreamTooLong => {
            debug_trace.logf("session", "event=sessions_v2_move_dropped file={s} reason=too_large", .{name});
            return null;
        },
        else => err,
    };
}

fn isJsonObject(a: Allocator, bytes: []const u8) Allocator.Error!bool {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return parsed == .object;
}

/// Where replay reads a log: an open session's own handle, or the store by
/// id without a lock, as for a finished child's result.
const Source = struct {
    store: *Store,
    id: []const u8,
    handle: ?sm.Session = null,
    /// An open session's blobs, for a moved session's old names (D47).
    host: ?*BlobHost = null,
    /// Where that session kept its side files before the move.
    files_path: ?[]const u8 = null,

    fn read(src: Source, sa: Allocator, from: sm.From, limit: usize) !sm.Page {
        return src.readTo(sa, from, .forward, limit);
    }

    fn readTo(src: Source, sa: Allocator, from: sm.From, direction: sm.Direction, limit: usize) !sm.Page {
        if (builtin.is_test) _ = test_read_to_count.fetchAdd(1, .monotonic);
        if (src.handle) |handle| return handle.read(sa, from, direction, limit);
        // A `CycleReader` on another thread: through the host, which knows
        // whether the session is still open.
        if (src.host) |host| return host.readLog(sa, from, direction, limit);
        return src.store.manager.read(sa, src.id, from, direction, limit);
    }

    /// Where the display cycle opened by the compaction line `compaction`
    /// starts: the `turn_started` of a turn still open at that line, so a turn
    /// the compaction splits (an overflow compacts after the prompt) shows
    /// whole, or the compaction line itself.
    fn cycleStart(src: Source, sa: Allocator, compaction: sm.Cursor) !sm.Cursor {
        var from: sm.From = .{ .at = compaction };
        while (true) {
            var page = try src.readTo(sa, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                if (entry.offset >= compaction.offset) continue;
                const body = entry.body orelse continue;
                switch (body) {
                    .turn_started => return .{ .offset = entry.offset, .seq = entry.seq },
                    .turn_committed, .turn_interrupted => return compaction,
                    else => {},
                }
            }
            from = .{ .at = page.next orelse return compaction };
        }
    }

    /// The cursor of `turn`'s `turn_started`, reading back from `before`.
    fn findTurnStart(src: Source, sa: Allocator, before: sm.Cursor, turn: u64) !sm.Cursor {
        var from: sm.From = .{ .at = before };
        while (true) {
            var page = try src.readTo(sa, from, .backward, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                if (body == .turn_started and body.turn_started.turn == turn) return .{ .offset = entry.offset, .seq = entry.seq };
            }
            const next = page.next orelse {
                // A damaged line hides the turn's start: the session is
                // damaged, which a resume refuses (D39).
                if (page.damaged) {
                    debug_trace.logf("session", "event=sessions_v2_kept_turn_unreadable session={s} turn={d} reason=damaged_line", .{ src.id, turn });
                    return error.InvalidSessionFormat;
                }
                return error.InvalidConversationFrame;
            };
            from = .{ .at = next };
        }
    }

    /// The history start the give-up of the continuation that holds the
    /// compaction line at `line`, in log turn `turn`, wrote
    /// (`Session.givenUpStart`); null for a continuation that ended any other
    /// way, or whose superseded item an older fx wrote as `{}`. A write that
    /// read back changed closes the continuation's log turn as superseded and
    /// writes it again as a copy that opens with the marker (D106), so the
    /// read follows that copy to the turn that ends the continuation, as
    /// `replay` joins it.
    fn givenUpStart(src: Source, sa: Allocator, line: sm.Cursor, turn: u64) !?HistoryStart {
        var current = turn;
        // `current` closed as superseded with no start; the next turn
        // carries the continuation on only when it opens with the marker.
        var closed_without_start = false;
        var next_turn: ?u64 = null;
        var from: sm.From = .{ .at = line };
        while (true) {
            var page = try src.read(sa, from, replay_page_lines);
            defer page.deinit();
            for (page.entries) |entry| {
                const body = entry.body orelse continue;
                switch (body) {
                    .item => |piece| {
                        if (next_turn) |opened| if (piece.turn == opened) {
                            if (!std.mem.eql(u8, piece.type, continued_type)) return null;
                            current = opened;
                            next_turn = null;
                            closed_without_start = false;
                            continue;
                        };
                        if (piece.turn != current or !std.mem.eql(u8, piece.type, superseded_type)) continue;
                        const data = try src.pieceData(sa, piece);
                        const start = json_decode.parseFromSliceLeaky(HistoryStart, sa, data, .{ .ignore_unknown_fields = true }) catch |err| {
                            debug_trace.logf("session", "event=sessions_v2_given_up_start_unreadable session={s} turn={d} err={s}", .{ src.id, current, @errorName(err) });
                            return null;
                        };
                        if (start.keep_from_turn != null) return start;
                        closed_without_start = true;
                    },
                    .turn_started => |opened| if (closed_without_start) {
                        if (next_turn != null) return null;
                        next_turn = opened.turn;
                    },
                    .turn_interrupted => |ended| if (ended.turn == current and !closed_without_start) return null,
                    .turn_committed => |ended| if (ended.turn == current) return null,
                    else => {},
                }
            }
            from = .{ .at = page.next orelse return null };
        }
    }

    /// `user` with the blob path of each image an older session kept in its
    /// side folder (D47), as a v2 session's own prompt images have it
    /// (D89). Other images are unchanged; one whose blob is gone keeps its
    /// old path, as a lost snapshot does.
    fn withMovedImages(src: Source, pa: Allocator, user: session_event.ConversationUser) !session_event.ConversationUser {
        const host = src.host orelse return user;
        const files_path = src.files_path orelse return user;
        if (host.moved.count() == 0) return user;
        var images: ?[]types.ImageAttachment = null;
        for (user.images, 0..) |image, index| {
            if (image.inline_data != null) continue;
            const path = image.snapshot_path orelse continue;
            if (path.len <= files_path.len + 1 or !std.mem.startsWith(u8, path, files_path) or path[files_path.len] != '/') continue;
            const hash = host.moved.get(path[files_path.len + 1 ..]) orelse continue;
            // The image is its own blob now, which readers load and the
            // model's note names (D89).
            const blob_path = src.store.manager.blobPath(pa, src.id, &hash) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    debug_trace.logf("session", "event=sessions_v2_moved_image_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                    continue;
                },
            };
            if (images == null) images = try pa.dupe(types.ImageAttachment, user.images);
            images.?[index].blob_path = blob_path;
        }
        const list = images orelse return user;
        return .{ .text = user.text, .images = list, .work_id = user.work_id };
    }

    /// A `user` item, each image saved as its own blob given only that
    /// blob's path, from which readers load its bytes when they need them
    /// (D89). A fork reads the blobs it hard-linked here too.
    fn decodeUser(src: Source, pa: Allocator, data: []const u8) !session_event.ConversationUser {
        const wire = try json_decode.text_only.parseFromSliceLeaky(WireUser, pa, data, .{ .allocate = .alloc_if_needed });
        const images = try wire.toImages(pa);
        for (wire.images, images) |image, *out| {
            const hash = image.blob orelse continue;
            out.blob_path = src.store.manager.blobPath(pa, src.id, hash) catch |err| return imageBlobFailed(src, image.id, err);
        }
        return .{ .text = wire.text, .images = images, .work_id = wire.work_id };
    }

    /// An image blob the log names that is gone or misnamed damages the
    /// session, as a piece's blob does (D39). One whose bytes were damaged is
    /// found by `verify`, and by any reader, which checks them against the
    /// image's digest (D89).
    fn imageBlobFailed(src: Source, image_id: usize, err: sm.BlobError) (sm.BlobError || error{InvalidSessionFormat}) {
        return switch (err) {
            error.NotFound, error.Corrupt, error.InvalidArgument => {
                debug_trace.logf("session", "event=sessions_v2_prompt_image_unreadable session={s} image={d} err={s}", .{ src.id, image_id, @errorName(err) });
                return error.InvalidSessionFormat;
            },
            else => |e| e,
        };
    }

    /// A piece's bytes, from its blob when the line holds a reference. The
    /// item may list more blobs, the stores' bodies (D44); the reference is
    /// the one its data names.
    fn pieceData(src: Source, pa: Allocator, piece: sm.Body.Piece) ![]const u8 {
        const hash = blobRefOf(piece.data) orelse return piece.data;
        const listed = for (piece.blobs) |ref| {
            if (std.mem.eql(u8, ref, hash)) break true;
        } else false;
        if (!listed) return piece.data;
        return src.store.manager.getBlob(pa, src.id, hash) catch |err| switch (err) {
            // A blob the log names that is gone or damaged damages the
            // session, as a bad line does (D39).
            error.NotFound, error.Corrupt => {
                debug_trace.logf("session", "event=sessions_v2_blob_unreadable session={s} err={s}", .{ src.id, @errorName(err) });
                return error.InvalidSessionFormat;
            },
            else => |e| return e,
        };
    }
};

/// A session's log as a background thread reads it (`Session.cycleReader`).
/// It holds the session's blob host, so it reads through the open session
/// while it is open and through the process's manager after it closes, as a
/// background reader's capability does (D44). It never touches the
/// `Session`, which may close and free while the reader works.
pub const CycleReader = struct {
    alloc: Allocator,
    store: *Store,
    host: *BlobHost,
    files_path: []u8,

    pub fn deinit(self: *CycleReader) void {
        self.alloc.free(self.files_path);
        BlobHost.release(self.host);
        self.* = undefined;
    }

    fn source(self: *const CycleReader) Source {
        return .{ .store = self.store, .id = self.host.id, .host = self.host, .files_path = self.files_path };
    }

    /// `visitHistory` over one compaction cycle: the turns after the
    /// compaction line at `start`, or from the log's start when null, up to
    /// the next compaction line. A turn the next compaction splits is not
    /// visited; the next cycle shows it whole (`cycleStart`). Returns true
    /// when reading stopped at a damaged line, so turns are missing.
    pub fn visitHistoryCycle(self: *const CycleReader, alloc: Allocator, start: ?sm.Cursor, visitor: anytype) !bool {
        return visitCycle(self.source(), alloc, start, visitor);
    }
};

/// A session's log as a background thread scans it for pending accepted
/// inputs (`Session.pendingInputsReader`). Holds `BlobHost` and never touches
/// `*Session`.
pub const PendingInputsReader = struct {
    store: *Store,
    host: *BlobHost,
    up_to_seq: ?u64,

    pub fn deinit(self: *PendingInputsReader) void {
        if (comptime !durable_sessions_enabled) {
            self.* = undefined;
            return;
        }
        BlobHost.release(self.host);
        self.* = undefined;
    }

    fn source(self: *const PendingInputsReader) Source {
        return .{ .store = self.store, .id = self.host.id, .host = self.host };
    }

    /// Caller owns the returned `PendingAcceptedInputs` and frees it with `deinit(alloc)`.
    pub fn read(
        self: *const PendingInputsReader,
        alloc: Allocator,
        cancel_requested: ?*const std.atomic.Value(bool),
    ) !Session.PendingAcceptedInputs {
        if (comptime !durable_sessions_enabled) return .{};
        return Session.scanPendingAcceptedInputs(self.source(), alloc, self.up_to_seq, cancel_requested);
    }
};

/// Writes the shared count phrase used by TUI and ACP restore notices.
pub fn writeUndeliveredPromptPrefix(writer: *std.Io.Writer, prompt_count: usize) !void {
    if (comptime !durable_sessions_enabled) return;
    if (prompt_count == 1) {
        try writer.writeAll("1 prompt you sent before fx stopped was not delivered");
    } else {
        try writer.print("{d} prompts you sent before fx stopped were not delivered", .{prompt_count});
    }
}

/// Formats the shared failure notice used when pending-input restore scanning fails.
pub fn formatPendingRestoreFailedNotice(alloc: Allocator, err: anyerror) Allocator.Error![]u8 {
    if (comptime !durable_sessions_enabled) return alloc.dupe(u8, "");
    var plain_buf: [96]u8 = undefined;
    return alloc.print(
        "Couldn't restore prompts sent before fx stopped: {s}.",
        .{types.plainErrorText(@errorName(err), &plain_buf)},
    );
}

/// The turns of one compaction cycle from `src`, each handed to
/// `visitor.append` and freed after it returns (`CycleReader.visitHistoryCycle`).
fn visitCycle(src: Source, alloc: Allocator, start: ?sm.Cursor, visitor: anytype) !bool {
    var sink: Session.VisitorSink(@TypeOf(visitor), .end_cycle) = .{ .alloc = alloc, .visitor = visitor };
    const from: sm.From = if (start) |cursor| .{ .at = try src.cycleStart(alloc, cursor) } else .start;
    const skip_offset: ?u64 = if (start) |cursor| cursor.offset else null;
    var damaged = false;
    var replay_sink = ReplaySink.init(&sink);
    replay_sink.damaged = &damaged;
    replay(src, alloc, alloc, from, skip_offset, replay_sink) catch |err| switch (err) {
        error.CycleEnd => {},
        else => |other| return other,
    };
    return damaged;
}

// ---------------------------------------------------------------------------
// Converting v1 sessions (D55 to D61, `tests/tla/session_manager/V1Conversion.tla`)

/// A conversion that runs past this tells the host why the open is slow.
const slow_conversion_ns: i128 = 150 * std.time.ns_per_ms;
pub const slow_conversion_text = "Converting this session from the previous session format…";

/// What v2 keeps of a converted member's v1 source (`set v1_source`): the
/// fingerprint its removal checks (D60), and what its copy left out (D56,
/// D62), the first `max_records` files by name and how many in all, which
/// its v1 folder keeps and no removal then takes. The fingerprint is empty
/// then, so an older fx, which removes a v1 folder whose fingerprint
/// matches, never takes that folder either.
const V1Source = struct {
    fingerprint: json_decode.Text = .{ .text = "" },
    left_out: []const Record = &.{},
    left_out_total: usize = 0,

    const Record = struct { file: json_decode.Text, cause: LeftOut.Cause, bytes: u64 = 0 };
    /// The most files a copy names, which keeps its line far below the
    /// log's limit; the v1 folder keeps every file.
    const max_records = 32;

    fn leftOutCount(source: V1Source) usize {
        return @max(source.left_out_total, source.left_out.len);
    }

    fn keeps(source: V1Source) bool {
        return source.leftOutCount() > 0;
    }
};

/// A file a conversion leaves out, which the member's v1 folder keeps: a
/// side file larger than one v2 blob (D62), hosted terminal state the copy
/// can't take (D56), or, in salvage, a side file a kept result names that
/// is not what it records (D74).
pub const LeftOut = struct {
    /// The family member that kept it in v1.
    member: []u8,
    /// Its path in that member's v1 folder.
    file: []u8,
    /// Its size, for `too_large`.
    bytes: u64,
    cause: Cause,

    pub const Cause = enum {
        /// A side file larger than one v2 blob (D62).
        too_large,
        /// Hosted terminal state that is not a folder or a regular file,
        /// such as a link or a FIFO (D56).
        not_regular,
        /// Hosted terminal state that does not open (D56).
        unreadable,
        /// Hosted terminal state nested deeper than the copy goes (D56).
        too_deep,
        /// A side file a kept result names that is missing or not what the
        /// result records, which salvage does not copy (D74).
        unavailable,
    };

    fn deinit(entry: LeftOut, alloc: Allocator) void {
        alloc.free(entry.member);
        alloc.free(entry.file);
    }

    /// What a host tells the user about it.
    fn note(entry: LeftOut, alloc: Allocator, root_id: []const u8) ![]u8 {
        const why = try entry.reason(alloc);
        defer alloc.free(why);
        if (std.mem.eql(u8, entry.member, root_id))
            return alloc.print("This session was converted without {s} because {s}. Its earlier folder ~/.fx/sessions/{s} keeps it.", .{ entry.file, why, entry.member });
        return alloc.print("This session was converted without {s} of its subagent {s} because {s}. Its earlier folder ~/.fx/sessions/{s} keeps it.", .{ entry.file, entry.member, why, entry.member });
    }

    /// Why the copy left it out, as a clause. Caller owns it.
    pub fn reason(entry: LeftOut, alloc: Allocator) ![]u8 {
        return switch (entry.cause) {
            .too_large => alloc.print("it is {d} bytes, more than the {d} the new store keeps in one file", .{ entry.bytes, sm.max_blob_bytes }),
            .not_regular => alloc.dupe(u8, "it is not a file or folder"),
            .unreadable => alloc.dupe(u8, "it can't be read"),
            .too_deep => alloc.dupe(u8, "it is nested deeper than the copy goes"),
            .unavailable => alloc.dupe(u8, "it is missing or not what its result records"),
        };
    }
};

/// One family's conversion, in the order `tests/tla/session_manager/V1Conversion.tla` checks:
/// lock every member or answer busy (CBegin); once locked, see whether
/// another process converted it meanwhile, then sweep what a crashed try
/// left (CSweep, D61); stage every member, any unreadable one refusing the
/// whole family with nothing half converted (CStage); publish the children
/// and then the root (CPublishChild, CPublishRoot); remove the v1 folder of
/// each member still the copy converted, under its lock (CDelete).
const Conversion = struct {
    store: *Store,
    alloc: Allocator,
    /// The host the converted session records as its creator. An import is
    /// no host's work, so its publish stamps no host's open time (D104).
    host: Host,
    started: i128,
    /// Who hears what this conversion says: the store's hook unless an
    /// open off the UI thread gave its own (`Session.resumeSessionOffThread`).
    notice: ?Store.Notice,
    noticed: bool = false,
    members: usize = 0,
    turns: usize = 0,
    files: usize = 0,
    /// Every file this conversion left out, of every member (D56, D62).
    left_out: std.ArrayList(LeftOut) = .empty,

    const Outcome = enum { converted, held };

    fn deinit(c: *Conversion) void {
        for (c.left_out.items) |entry| entry.deinit(c.alloc);
        c.left_out.deinit(c.alloc);
    }

    /// A member ready to publish, or a child an earlier try already
    /// published, reused as it is (TLA `Orphan`).
    const Staged = struct {
        id: []const u8,
        session: ?*Session,
        /// Whether its v1 state goes once the root is published (TLA
        /// `Unchanged`): copied in this run, or reused while its v1 copy is
        /// the one converted.
        unchanged: bool = true,
        /// Whether its v1 folder keeps something its copy left out (TLA
        /// `keeps`), which then stays.
        keeps: bool = false,
    };

    /// A member the first pass checked (D62): a child an earlier try
    /// published, reused as it is, or one to stage, whose read only a family
    /// of one keeps, so that family is read once.
    const Checked = union(enum) {
        reused: Staged,
        read: ?v1_conversion.Member,
    };

    fn family(c: *Conversion, root_id: []const u8, wait_ms: u64) !Outcome {
        const store = c.store;
        store.problem = .{};
        var v1 = try session_store.Store.initReadOnlyFromHome(c.alloc, store.home, "/");
        defer v1.deinit(c.alloc);
        const kind = v1_conversion.kindOf(&v1, c.alloc, root_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                v1_conversion.kindProblem(&v1, c.alloc, root_id, err, &store.problem) catch {};
                c.traceUnreadable(root_id, root_id);
                return error.InvalidSessionFormat;
            },
        };
        if (kind != .root) return error.SessionNotFound;
        var locks = v1_conversion.lockFamily(c.alloc, &v1, root_id, wait_ms, &store.problem) catch |err| {
            switch (err) {
                error.SessionBusy => debug_trace.logf("convert", "action=Busy session={s}", .{root_id}),
                error.InvalidSessionFormat => c.traceUnreadable(root_id, root_id),
                // A member folder others can write, which `problem` names
                // with its fix (D61): unreadable, as a damaged one is.
                error.PrivateStatePermissionsUnsupported => {
                    c.traceUnreadable(root_id, root_id);
                    return error.InvalidSessionFormat;
                },
                // Another process converted it while this one waited, and
                // removed its v1 folder once v2 held it (D61).
                error.SessionNotFound => if (holdsV2(store, c.alloc, root_id)) return traceHeld(root_id),
                else => {},
            }
            return err;
        };
        defer locks.release();
        if (holdsV2(store, c.alloc, root_id)) return traceHeld(root_id);
        try c.sweep(&v1, &locks);

        // Every member to copy is checked before any is staged, keeping
        // nothing (TLA CStage, D62), so one v1 cannot read refuses the family
        // with nothing staged; then each is read again and staged in turn,
        // so memory holds one member at a time.
        const members = locks.members.items;
        var checked: std.ArrayList(Checked) = .empty;
        defer {
            for (checked.items) |*item| if (item.* == .read) if (item.read) |*member| member.deinit();
            checked.deinit(c.alloc);
        }
        try checked.ensureTotalCapacity(c.alloc, members.len);
        for (members, 0..) |*member, index| checked.appendAssumeCapacity(try c.check(&v1, member, root_id, index == 0, members.len == 1));

        var staged: std.ArrayList(Staged) = .empty;
        defer staged.deinit(c.alloc);
        errdefer for (staged.items) |member| c.discard(member);
        defer for (staged.items) |member| if (member.session) |session| session.dropImport();
        try staged.ensureTotalCapacity(c.alloc, members.len);
        // The children first: the root's child lines name them.
        for (members[1..], checked.items[1..]) |*member, *item| {
            const instructions = childInstructionsOf(locks.registry, member.id);
            staged.appendAssumeCapacity(try c.stage(&v1, item, member, .{ .child = .{ .parent = root_id, .instructions = instructions } }));
        }
        const has_log = try c.alloc.alloc(bool, locks.registry.children.len);
        defer c.alloc.free(has_log);
        for (locks.registry.children, has_log) |child, *logged| logged.* = locks.isMember(child.id);
        staged.appendAssumeCapacity(try c.stage(&v1, &checked.items[0], &members[0], .{ .root = .{ .registry = &locks.registry, .has_log = has_log } }));
        c.phase();

        for (staged.items, 0..) |member, index| {
            const session = member.session orelse continue;
            try session.handle.publishImport();
            const root = index == staged.items.len - 1;
            debug_trace.logf("convert", "action={s} session={s} member={s}", .{ if (root) "PublishedRoot" else "PublishedChild", root_id, member.id });
        }
        c.phase();
        // The root's v1 state first, so v1 stops listing the family.
        removeMember(&v1, root_id, staged.items[staged.items.len - 1]);
        for (staged.items[0 .. staged.items.len - 1]) |member| removeMember(&v1, root_id, member);
        c.members = members.len;
        return .converted;
    }

    /// A salvage of a v1 root (D64; `tests/tla/session_manager/V1Conversion.tla`
    /// SBegin, SFinish): under the family's locks, v1's own recovery reads
    /// the start of the root it keeps, which is written under a fresh id as
    /// a root of its own and published. No v1 file is written.
    fn salvage(c: *Conversion, root_id: []const u8) !Recovered {
        const store = c.store;
        store.problem = .{};
        var v1 = try session_store.Store.initReadOnlyFromHome(c.alloc, store.home, "/");
        defer v1.deinit(c.alloc);
        if (try v1_conversion.kindOfRecorded(&v1, c.alloc, root_id, &store.problem) != .root) return error.SessionNotFound;
        var locks = try v1_conversion.lockFamily(c.alloc, &v1, root_id, 0, &store.problem);
        defer locks.release();
        const locked = &locks.members.items[0];
        // A session the converter reads whole needs no salvage, as v1's
        // recover finds once it has brought an older format up to date.
        if (v1_conversion.readMember(c.alloc, &v1, locked, &store.problem, .required)) |whole| {
            var read = whole;
            read.deinit();
            return error.SessionRecoveryNotNeeded;
        } else |err| if (err == error.OutOfMemory) return err;
        store.problem = .{};
        // A conversation that only its saved rules keep from converting is
        // copied whole without them (D72); anything else is salvaged as v1
        // salvaged it.
        var member = v1_conversion.readMember(c.alloc, &v1, locked, &store.problem, .drop_unreadable) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => salvaged: {
                store.problem = .{};
                break :salvaged try v1_conversion.readSalvage(c.alloc, &v1, locked, &store.problem);
            },
        };
        defer member.deinit();
        try c.findLeftOut(root_id, locked);
        try c.checkKeptFiles(root_id, locked, &member);
        var id: [sm.new_id_len]u8 = undefined;
        sm.newId(io_mod.getIo(), &id);
        const handle = store.manager.openImport(.{ .id = &id, .workspace = member.workspace, .host = c.host, .created_ms = member.created_ms }) catch |err|
            return conversionStorageFailed("salvage", err);
        const session = Session.init(c.alloc, store, handle, false) catch |err| {
            handle.release();
            c.discardStaging(&id);
            return err;
        };
        session.root = false;
        defer session.dropImport();
        errdefer c.discardStaging(&id);
        var arena = std.heap.ArenaAllocator.init(c.alloc);
        defer arena.deinit();
        var registry = try child_state.Registry.init(arena.allocator(), &id);
        try c.writeMember(session, &member, locked, .{ .root = .{ .registry = &registry, .has_log = &.{} } }, &.{}, 0);
        try session.handle.publishImport();
        debug_trace.logf("convert", "action=Salvaged session={s} copy={s} turns={d} rules_dropped={}", .{ root_id, &id, member.turns, member.rules_dropped });
        return .{
            .id = try c.alloc.dupe(u8, &id),
            .history_len = member.steps.len,
            .files_complete = c.left_out.items.len == 0,
            .permission_rules_dropped = member.rules_dropped,
        };
    }

    /// Copies `<v1>/terminal` to `~/.fx/terminal/{id}/terminal` (D45), over
    /// what a crashed try left there, whatever its folders' modes, as v1
    /// opened them (it made each private). An entry the copy can't take is
    /// left out, and the member's v1 folder keeps it (D56, D62). A copy, not
    /// a move: a conversion that stops leaves v1 whole.
    fn copyTerminalState(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked) !void {
        const io = io_mod.getIo();
        var source = (io_mod.openRealDirIfPresent(&locked.dir, terminal_dir_name) catch |err|
            return c.leaveOut(root_id, locked.id, terminal_dir_name, .unreadable, err)) orelse return;
        defer source.close();
        var root = try c.store.makeProfileFolder(terminal_dir_name);
        defer root.close();
        var owner = try io_mod.openOrCreateVerifiedPrivateDir(&root, locked.id);
        defer owner.close();
        try owner.dir.deleteTree(io, terminal_dir_name);
        var target = try io_mod.openOrCreateVerifiedPrivateDir(&owner, terminal_dir_name);
        defer target.close();
        try c.copyTerminalTree(root_id, locked.id, &source, &target, terminal_dir_name, 0);
    }

    /// Copies the folders and regular files below `source`, at `path` in
    /// the member's v1 folder. An entry that is neither, one that does not
    /// open, or one nested deeper than `max_copy_depth` is left out. A write
    /// that fails fails the copy.
    fn copyTerminalTree(
        c: *Conversion,
        root_id: []const u8,
        member_id: []const u8,
        source: *io_mod.VerifiedDir,
        target: *io_mod.VerifiedDir,
        path: []const u8,
        depth: usize,
    ) (ConversionStorageError || Allocator.Error)!void {
        const io = io_mod.getIo();
        var it = source.dir.iterate();
        while (it.next(io) catch |err| return c.leaveOut(root_id, member_id, path, .unreadable, err)) |entry| {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const sub = std.mem.print(&buffer, "{s}/{s}", .{ path, entry.name }) catch return conversionStorageFailed("terminal", error.NameTooLong);
            switch (entry.kind) {
                .directory => {
                    if (depth + 1 == max_copy_depth) {
                        try c.leaveOut(root_id, member_id, sub, .too_deep, null);
                        continue;
                    }
                    var from = (io_mod.openRealDirIfPresent(source, entry.name) catch |err| {
                        try c.leaveOut(root_id, member_id, sub, .unreadable, err);
                        continue;
                    }) orelse continue;
                    defer from.close();
                    var to = io_mod.openOrCreateVerifiedPrivateDir(target, entry.name) catch |err| return conversionStorageFailed("terminal", err);
                    defer to.close();
                    try c.copyTerminalTree(root_id, member_id, &from, &to, sub, depth + 1);
                },
                .file => {
                    var file = io_mod.openExistingReadOnlyRegularFile(source.dir, entry.name, .no_follow) catch |err| {
                        try c.leaveOut(root_id, member_id, sub, .unreadable, err);
                        continue;
                    };
                    defer file.close(io);
                    copyOpenedFile(&file, target.dir, entry.name) catch |err| return conversionStorageFailed("terminal", err);
                },
                else => try c.leaveOut(root_id, member_id, sub, .not_regular, null),
            }
        }
    }

    /// Records `file`, which it takes, in `member_id`'s v1 folder as left
    /// out of its copy. `file` is freed when that fails.
    fn addLeftOut(c: *Conversion, member_id: []const u8, file: []u8, bytes: u64, cause: LeftOut.Cause) Allocator.Error!void {
        errdefer c.alloc.free(file);
        try c.left_out.ensureUnusedCapacity(c.alloc, 1);
        const member = try c.alloc.dupe(u8, member_id);
        c.left_out.appendAssumeCapacity(.{ .member = member, .file = file, .bytes = bytes, .cause = cause });
    }

    /// `addLeftOut` for hosted terminal state, naming it in the trace.
    fn leaveOut(c: *Conversion, root_id: []const u8, member_id: []const u8, file: []const u8, cause: LeftOut.Cause, err: ?anyerror) Allocator.Error!void {
        try c.addLeftOut(member_id, try c.alloc.dupe(u8, file), 0, cause);
        debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} cause={s} err={s}", .{ root_id, member_id, file, @tagName(cause), if (err) |value| @errorName(value) else "none" });
    }

    fn traceHeld(root_id: []const u8) Outcome {
        debug_trace.logf("convert", "action=Held session={s}", .{root_id});
        return .held;
    }

    /// Removes a published member's v1 folder while it is the copy converted
    /// (CDelete), unless it keeps something its copy left out (D56, D62),
    /// which then stays only there.
    fn removeMember(v1: *session_store.Store, root_id: []const u8, member: Staged) void {
        if (!member.unchanged or member.keeps) {
            debug_trace.logf("convert", "action=KeptV1 session={s} member={s} reason={s}", .{ root_id, member.id, if (member.keeps) "left_out" else "changed" });
            return;
        }
        _ = v1_conversion.removeFolder(v1, member.id, "converted");
    }

    /// Empties the trash and drops the unpublished staging of every member
    /// and of each child the root names whose folder is gone (TLA CSweep),
    /// under the family's locks (D61).
    fn sweep(c: *Conversion, v1: *session_store.Store, locks: *const v1_conversion.Family) !void {
        const root_id = locks.members.items[0].id;
        v1_conversion.emptyTrash(c.alloc, v1);
        for (locks.members.items) |member| try c.sweepOne(root_id, member.id);
        for (locks.absent.items) |id| try c.sweepOne(root_id, id);
        debug_trace.logf("convert", "action=Swept session={s} members={d} absent={d}", .{ root_id, locks.members.items.len, locks.absent.items.len });
    }

    fn sweepOne(c: *Conversion, root_id: []const u8, id: []const u8) !void {
        c.store.manager.discardImport(id) catch |err| switch (err) {
            error.InvalidArgument => return c.refuse(root_id, id, "the session id {s} is not one the new store can keep", .{id}),
            else => return conversionStorageFailed("sweep", err),
        };
    }

    const Role = union(enum) {
        root: struct { registry: *const child_state.Registry, has_log: []const bool },
        child: struct { parent: []const u8, instructions: ?[]const u8 },
    };

    /// Checks one locked member, or finds the child an earlier try
    /// published. Keeps its read only when `keep`.
    fn check(c: *Conversion, v1: *session_store.Store, locked: *v1_conversion.Locked, root_id: []const u8, is_root: bool, keep: bool) !Checked {
        if (!is_root) if (try c.reusedOrphan(locked)) |kept| return .{ .reused = kept };
        var member = try c.load(v1, locked, root_id);
        errdefer member.deinit();
        try c.findLeftOut(root_id, locked);
        c.phase();
        if (keep) return .{ .read = member };
        member.deinit();
        return .{ .read = null };
    }

    fn load(c: *Conversion, v1: *session_store.Store, locked: *v1_conversion.Locked, root_id: []const u8) !v1_conversion.Member {
        return v1_conversion.readMember(c.alloc, v1, locked, &c.store.problem, .required) catch |err| {
            if (err == error.InvalidSessionFormat) c.traceUnreadable(root_id, locked.id);
            return err;
        };
    }

    /// Records each side file larger than one v2 blob, which the conversion
    /// leaves out (D62), naming it in the trace. A side folder it cannot
    /// list refuses the family before anything is staged.
    fn findLeftOut(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked) !void {
        const io = io_mod.getIo();
        for (body_folders) |folder| {
            var dir = locked.dir.dir.openDir(io, folder, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return c.refuse(root_id, locked.id, "{s} can't be opened ({s})", .{ folder, @errorName(err) }),
            };
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch |err| return c.refuse(root_id, locked.id, "{s} can't be listed ({s})", .{ folder, @errorName(err) })) |entry| {
                if (entry.kind != .file) continue;
                const stat = dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err|
                    return c.refuse(root_id, locked.id, "{s}/{s} can't be read ({s})", .{ folder, entry.name, @errorName(err) });
                if (stat.size <= sm.max_blob_bytes) continue;
                const file = try c.alloc.print("{s}/{s}", .{ folder, entry.name });
                try c.addLeftOut(locked.id, file, stat.size, .too_large);
                debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} bytes={d} limit={d}", .{ root_id, locked.id, file, stat.size, sm.max_blob_bytes });
            }
        }
    }

    /// Leaves out each side file a kept result names that is missing, not
    /// the size its record gives, or not the bytes the digest in its name
    /// gives, which v1's recover would not copy (D74). The copy's result
    /// then says its content is unavailable, and the recovery says so.
    fn checkKeptFiles(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked, member: *const v1_conversion.Member) !void {
        for (member.steps) |step| switch (step) {
            .framed => |framed| for (framed.events) |event| switch (event) {
                .tool_result => |result| {
                    try c.checkKeptFile(root_id, locked, "tool-results", result.artifact_ref, ".txt", result.stored_bytes);
                    if (result.command_replay_ref) |ref| try c.checkKeptFile(root_id, locked, "logs/commands", ref, ".bin", result.command_replay_bytes);
                },
                else => {},
            },
            .whole => |whole| {
                const execution = switch (whole.turn) {
                    .assistant => |entry| entry.execution,
                    .interrupted => |entry| entry.execution,
                    .compacted_summary => continue,
                };
                for (execution.tool_steps) |tool_step| for (tool_step.tool_results) |result| {
                    const handle = result.output_handle orelse continue;
                    // An older format's inline result, which the conversion
                    // writes itself.
                    if (storedInline(member.stored, handle)) continue;
                    try c.checkKeptFile(root_id, locked, "tool-results", handle, ".txt", result.stored_output_bytes);
                };
            },
            .compacted => {},
        };
    }

    fn checkKeptFile(c: *Conversion, root_id: []const u8, locked: *v1_conversion.Locked, folder: []const u8, name: []const u8, suffix: []const u8, expected_bytes: ?u64) !void {
        if (name.len == 0) return;
        for (c.left_out.items) |entry| {
            if (std.mem.eql(u8, entry.member, locked.id) and entry.file.len == folder.len + 1 + name.len and
                std.mem.startsWith(u8, entry.file, folder) and std.mem.endsWith(u8, entry.file, name)) return;
        }
        const io = io_mod.getIo();
        const why: []const u8 = why: {
            var dir = locked.dir.dir.openDir(io, folder, .{ .follow_symlinks = false }) catch break :why "missing";
            defer dir.close(io);
            var file = io_mod.openExistingReadOnlyRegularFile(dir, name, .no_follow) catch break :why "missing";
            defer file.close(io);
            const stat = file.stat(io) catch break :why "unreadable";
            if (expected_bytes) |bytes| if (stat.size != bytes) break :why "not the size its result records";
            if (!artifact_digest.hasContentDigest(name, suffix)) return;
            var hash = std.crypto.hash.sha2.Sha256.init(.{});
            var buffer: [16 * 1024]u8 = undefined;
            var offset: u64 = 0;
            while (offset < stat.size) {
                const count: usize = @intCast(@min(buffer.len, stat.size - offset));
                const read = file.readPositionalAll(io, buffer[0..count], offset) catch break :why "unreadable";
                if (read != count) break :why "unreadable";
                hash.update(buffer[0..count]);
                offset += count;
            }
            if (artifact_digest.handleMatchesContentDigest(name, suffix, hash.finalResult())) return;
            break :why "not the bytes its name records";
        };
        const file = try c.alloc.print("{s}/{s}", .{ folder, name });
        try c.addLeftOut(locked.id, file, 0, .unavailable);
        debug_trace.logf("convert", "action=LeftOut session={s} member={s} file={s} reason=\"{s}\"", .{ root_id, locked.id, file, why });
    }

    /// Reads a checked member again unless its read was kept, and writes it
    /// as an import, unpublished; its read is freed either way.
    fn stage(c: *Conversion, v1: *session_store.Store, checked: *Checked, locked: *v1_conversion.Locked, role: Role) !Staged {
        const store = c.store;
        const kept = switch (checked.*) {
            .reused => |reused| return reused,
            .read => |*kept| kept,
        };
        if (kept.* == null) kept.* = try c.load(v1, locked, rootOf(role, locked.id));
        const member = &kept.*.?;
        defer {
            member.deinit();
            kept.* = null;
        }
        const handle = store.manager.openImport(.{
            .id = locked.id,
            .workspace = member.workspace,
            .host = c.host,
            .role = if (role == .root) .root else .child,
            .parent = if (role == .child) role.child.parent else null,
            .created_ms = member.created_ms,
        }) catch |err| switch (err) {
            error.Exists => return c.refuse(rootOf(role, locked.id), locked.id, "the session {s} was deleted from the new store", .{locked.id}),
            error.Busy => return error.SessionBusy,
            else => return conversionStorageFailed("import", err),
        };
        const session = Session.init(c.alloc, store, handle, false) catch |err| {
            handle.release();
            c.discardStaging(locked.id);
            return err;
        };
        session.root = false;
        errdefer {
            session.dropImport();
            c.discardStaging(locked.id);
        }
        try c.copyTerminalState(rootOf(role, locked.id), locked);
        var records: std.ArrayList(V1Source.Record) = .empty;
        defer records.deinit(c.alloc);
        var total: usize = 0;
        for (c.left_out.items) |entry| {
            if (!std.mem.eql(u8, entry.member, locked.id)) continue;
            total += 1;
            if (records.items.len < V1Source.max_records) try records.append(c.alloc, .{ .file = .{ .text = entry.file }, .cause = entry.cause, .bytes = entry.bytes });
        }
        if (total > records.items.len) debug_trace.logf("convert", "action=LeftOutUnnamed member={s} named={d} total={d}", .{ locked.id, records.items.len, total });
        try c.writeMember(session, member, locked, role, records.items, total);
        return .{ .id = locked.id, .session = session, .keeps = total > 0 };
    }

    /// A child an earlier try published before it stopped (TLA `Orphan`):
    /// reused as it is, unread, since the sweep cannot take it back without
    /// a tombstone (`tests/tla/session_manager/Catalog.tla` NoResurrection) and its v1 copy may
    /// have changed or been damaged since. Its v1 folder goes only while it
    /// is the copy converted (D60).
    fn reusedOrphan(c: *Conversion, locked: *v1_conversion.Locked) !?Staged {
        var peeked = c.store.manager.peek(c.alloc, locked.id) catch |err| switch (err) {
            error.NotFound => return null,
            else => return conversionStorageFailed("orphan", err),
        };
        defer peeked.deinit(c.alloc);
        var scratch = std.heap.ArenaAllocator.init(c.alloc);
        defer scratch.deinit();
        const a = scratch.allocator();
        const source = try parseV1Source(a, peeked.state.v1_source);
        const unchanged = if (source) |known| std.mem.eql(u8, known.fingerprint.text, &(try v1_conversion.fingerprintOf(a, &locked.dir))) else false;
        const named: []const V1Source.Record = if (source) |known| known.left_out else &.{};
        const total = if (source) |known| known.leftOutCount() else 0;
        // What the earlier try left out, told now as this run tells its own.
        for (named) |record| try c.addLeftOut(locked.id, try c.alloc.dupe(u8, record.file.text), record.bytes, record.cause);
        debug_trace.logf("convert", "action=Reused member={s} v1={s} left_out={d} named={d}", .{ locked.id, if (unchanged) "unchanged" else "kept", total, named.len });
        return .{
            .id = locked.id,
            .session = null,
            .unchanged = unchanged,
            .keeps = total > 0,
        };
    }

    /// Writes `member` into `session`, each batch at its original time
    /// (D59): its turns and compactions, then its settings at the time v1
    /// lists it, among them what its copy left out: `left_out_total` files,
    /// the first of them named in `records`.
    fn writeMember(c: *Conversion, session: *Session, member: *const v1_conversion.Member, locked: *v1_conversion.Locked, role: Role, records: []const V1Source.Record, left_out_total: usize) !void {
        var arena = std.heap.ArenaAllocator.init(c.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var newest = member.created_ms;
        // The v2 turn of each of the member's turns, for `keep_from`.
        var turns: std.ArrayList(u64) = .empty;
        try turns.ensureTotalCapacity(a, member.steps.len);
        // Each turn is encoded in its own scratch, so a long session never
        // holds every turn's encoding at once (D62).
        var step_arena = std.heap.ArenaAllocator.init(c.alloc);
        defer step_arena.deinit();
        for (member.steps) |step| {
            _ = step_arena.reset(.retain_capacity);
            const sa = step_arena.allocator();
            const ts = switch (step) {
                inline else => |value| value.ts_ms,
            };
            newest = @max(newest, ts);
            session.import_ts = newest;
            switch (step) {
                .framed => |turn| try session.importFramed(sa, turn.events, turn.open),
                .whole => |turn| try session.importWhole(sa, turn.turn),
                .compacted => |compacted| {
                    const data: CompactedData = .{
                        .summary = .{ .text = compacted.summary },
                        .removed_turn_count = compacted.removed_turn_count,
                        .compaction_count = compacted.compaction_count,
                        .keep_from_turn = if (compacted.keep_from) |index| turns.items[index] else null,
                        .keep_tool_steps = compacted.keep_tool_steps,
                        .keep_steering = compacted.keep_steering,
                    };
                    _ = try session.write(&.{.{ .compacted = try jsonValue(sa, data) }});
                    continue;
                },
            }
            turns.appendAssumeCapacity(session.last_turn);
        }

        var settings: std.ArrayList(sm.Event) = .empty;
        const instructions = if (role == .child) role.child.instructions else null;
        try settings.append(a, .{ .set = .{ .key = .prefs, .value = try encodePreferences(a, member.preferences, instructions) } });
        try settings.append(a, .{ .set = .{ .key = .permissions, .value = try session_codec.encodePermissionState(a, member.permissions) } });
        try settings.append(a, .{ .set = .{ .key = .language, .value = try jsonString(a, member.language.view()) } });
        if (member.title) |title| try settings.append(a, .{ .set = .{ .key = .title, .value = try jsonString(a, title) } });
        var left_out: std.ArrayList([]const u8) = .empty;
        for (c.left_out.items) |entry| if (std.mem.eql(u8, entry.member, locked.id)) try left_out.append(a, entry.file);
        const side = try sideFileLines(a, session.handle, &locked.dir, &body_folders, member.stored, left_out.items);
        try settings.appendSlice(a, side.events);
        const source: V1Source = .{ .fingerprint = .{ .text = if (left_out_total > 0) "" else &member.fingerprint }, .left_out = records, .left_out_total = left_out_total };
        try settings.append(a, .{ .set = .{ .key = .v1_source, .value = try jsonValue(a, source) } });
        if (role == .root) {
            for (try child_state.v1ImportLines(a, role.root.registry.*, role.root.has_log)) |line| try settings.append(a, switch (line) {
                .spawned => |spawned| .{ .child_spawned = .{ .child = spawned.child, .work_id = spawned.work_id, .data = spawned.data } },
                .finished => |finished| .{ .child_finished = .{ .child = finished.child, .work_id = finished.work_id, .outcome = finished.outcome, .data = finished.data } },
            });
        }
        session.import_ts = @max(newest, member.listed_ms);
        _ = try session.write(settings.items);
        c.turns += member.turns;
        c.files += side.bodies;
    }

    /// Tells the host about each file the conversion left out (D56, D62),
    /// as it tells it the open is slow.
    fn tellLeftOut(c: *Conversion, root_id: []const u8) void {
        const notice = c.notice orelse return;
        for (c.left_out.items) |entry| {
            const text = entry.note(c.alloc, root_id) catch continue;
            defer c.alloc.free(text);
            notice.emit(notice.context, text);
        }
    }

    /// Tells the host once that the open is slow (D61), at a step boundary.
    fn phase(c: *Conversion) void {
        if (c.noticed or io_mod.nanoTimestamp() - c.started < slow_conversion_ns) return;
        c.noticed = true;
        const notice = c.notice orelse return;
        notice.emit(notice.context, slow_conversion_text);
    }

    fn discard(c: *Conversion, member: Staged) void {
        if (member.session != null) c.discardStaging(member.id);
    }

    /// Drops `id`'s staging after a failed try; what stays is swept by the
    /// next one (CSweep).
    fn discardStaging(c: *Conversion, id: []const u8) void {
        c.store.manager.discardImport(id) catch |err| debug_trace.logf("convert", "action=DiscardFailed member={s} err={s}", .{ id, @errorName(err) });
    }

    fn refuse(c: *Conversion, root_id: []const u8, member_id: []const u8, comptime fmt: []const u8, args: anytype) error{InvalidSessionFormat} {
        const refused = c.store.problem.set(fmt, args);
        c.traceUnreadable(root_id, member_id);
        return refused;
    }

    fn traceUnreadable(c: *Conversion, root_id: []const u8, member_id: []const u8) void {
        debug_trace.logf("convert", "action=Unreadable session={s} member={s} reason=\"{s}\"", .{ root_id, member_id, c.store.problem.text() });
    }

    fn rootOf(role: Role, id: []const u8) []const u8 {
        return switch (role) {
            .root => id,
            .child => |child| child.parent,
        };
    }
};

fn childInstructionsOf(registry: child_state.Registry, id: []const u8) ?[]const u8 {
    for (registry.children) |child| if (std.mem.eql(u8, child.id, id)) return switch (child.kind) {
        .one_off => null,
        .persistent => |persistent| if (persistent.instructions.len == 0) null else persistent.instructions,
    };
    return null;
}

/// Whether v2 holds `id`, a damaged copy included: nothing converts over
/// it, nor over one v2 cannot tell about, and the listing shows v2's.
fn holdsV2(store: *Store, alloc: Allocator, id: []const u8) bool {
    var peeked = store.manager.peek(alloc, id) catch |err| switch (err) {
        error.NotFound => return false,
        else => {
            debug_trace.logf("convert", "action=HeldUnknown session={s} err={s}", .{ id, @errorName(err) });
            return true;
        },
    };
    peeked.deinit(alloc);
    return true;
}

fn parseV1Source(a: Allocator, raw: ?[]const u8) Allocator.Error!?V1Source {
    const bytes = raw orelse return null;
    const source = json_decode.parseFromSliceLeaky(V1Source, a, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!source.keeps() and source.fingerprint.text.len != 64) return null;
    return source;
}

/// Removes what a conversion left in v1 for the converted session
/// `root_id` and its children: each member's v1 state, while its v1 copy is
/// what was converted (TLA CClean, D60). A member whose copy left something
/// out (D56, D62), one another process holds, or one that changed keeps
/// it; nothing here fails the open.
fn cleanLeftovers(store: *Store, alloc: Allocator, root_id: []const u8, state: *const sm.State) void {
    if (state.v1_source == null) return;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ids: std.ArrayList([]const u8) = .empty;
    var sources: std.ArrayList(?[]const u8) = .empty;
    if (leftFolder(store, root_id)) {
        ids.append(a, root_id) catch return;
        sources.append(a, state.v1_source) catch return;
    }
    for (state.children.items) |child| {
        if (!leftFolder(store, child.id)) continue;
        const peeked = store.manager.peek(a, child.id) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ child.id, @errorName(err) });
            continue;
        };
        ids.append(a, child.id) catch return;
        sources.append(a, peeked.state.v1_source) catch return;
    }
    if (ids.items.len == 0) return;
    var v1 = session_store.Store.initReadOnlyFromHome(alloc, store.home, "/") catch |err| {
        debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ root_id, @errorName(err) });
        return;
    };
    defer v1.deinit(alloc);
    for (ids.items, sources.items) |id, raw| {
        const source = (parseV1Source(a, raw) catch return) orelse {
            debug_trace.logf("convert", "action=Kept session={s} reason=no_source", .{id});
            continue;
        };
        if (source.keeps()) {
            debug_trace.logf("convert", "action=Kept session={s} reason=left_out", .{id});
            continue;
        }
        var locked = (v1_conversion.tryLockLeftover(alloc, &v1, id) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
            continue;
        }) orelse {
            debug_trace.logf("convert", "action=Kept session={s} reason=busy", .{id});
            continue;
        };
        defer v1_conversion.releaseLocked(alloc, &locked);
        const fingerprint = v1_conversion.fingerprintOf(a, &locked.dir) catch |err| {
            debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
            continue;
        };
        if (!std.mem.eql(u8, &fingerprint, source.fingerprint.text)) {
            debug_trace.logf("convert", "action=Kept session={s} reason=changed", .{id});
            continue;
        }
        if (v1_conversion.removeFolder(&v1, id, "leftover")) debug_trace.logf("convert", "action=Cleaned session={s}", .{id});
    }
}

/// Whether v1 still has a folder for `id`; one that cannot be checked is
/// traced and left for a later open.
fn leftFolder(store: *Store, id: []const u8) bool {
    return v1_conversion.hasFolder(store.home, id) catch |err| {
        debug_trace.logf("convert", "action=CleanRefused session={s} err={s}", .{ id, @errorName(err) });
        return false;
    };
}

/// The newest session of the merged listing in `workspace` (D61). Caller
/// owns it.
/// What a latest lookup that finds nothing says: that there are no saved
/// sessions, or that only ones it can't read are left, as v1 said (D76).
pub fn noLatestError(store: *Store, alloc: Allocator) error{ OutOfMemory, NoSavedSessions, NoReadableSessions } {
    const unreadable = v1_conversion.hasUnreadable(alloc, store.home) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
    return if (unreadable) error.NoReadableSessions else error.NoSavedSessions;
}

fn newestListed(store: *Store, alloc: Allocator, workspace: []const u8) !?[]u8 {
    var page = try listPage(store, alloc, workspace, null, 1);
    defer page.deinit(alloc);
    if (page.summaries.items.len == 0) return null;
    return try alloc.dupe(u8, page.summaries.items[0].id);
}

/// What `fx sessions convert` did (D61).
pub const ConvertReport = struct {
    converted: usize = 0,
    busy: usize = 0,
    unreadable: usize = 0,
    /// One per skipped session, in the order v1 lists its folders.
    skipped: std.ArrayList(Skipped) = .empty,
    /// Each file a converted family was converted without, which its v1
    /// folder keeps (D56, D62).
    left_out: std.ArrayList(LeftOutFile) = .empty,
    /// Each v1 subagent no conversion takes, kept as it is (D88).
    kept_children: []KeptChild = &.{},

    pub const LeftOutFile = struct {
        /// The family's root.
        id: []u8,
        file: LeftOut,
    };

    /// The largest side file a conversion keeps (D62).
    pub const file_limit_bytes: u64 = sm.max_blob_bytes;

    pub const Skipped = struct {
        id: []u8,
        /// `SessionBusy` or `InvalidSessionFormat`.
        code: []const u8,
        /// The file and the reason, for an unreadable one.
        reason: ?[]u8,
    };

    pub fn deinit(report: *ConvertReport, alloc: Allocator) void {
        for (report.skipped.items) |skipped| {
            alloc.free(skipped.id);
            if (skipped.reason) |reason| alloc.free(reason);
        }
        report.skipped.deinit(alloc);
        for (report.left_out.items) |entry| {
            alloc.free(entry.id);
            entry.file.deinit(alloc);
        }
        report.left_out.deinit(alloc);
        freeKeptChildren(alloc, report.kept_children);
        report.* = undefined;
    }

    /// Records `id` as skipped, `code` a static name, and traces it.
    fn skip(report: *ConvertReport, alloc: Allocator, id: []const u8, code: []const u8, reason: ?[]const u8) !void {
        debug_trace.logf("convert", "action=Skipped session={s} code={s} reason=\"{s}\"", .{ id, code, reason orelse "" });
        try report.skipped.ensureUnusedCapacity(alloc, 1);
        const owned_id = try alloc.dupe(u8, id);
        errdefer alloc.free(owned_id);
        const owned_reason = if (reason) |text| try alloc.dupe(u8, text) else null;
        report.skipped.appendAssumeCapacity(.{ .id = owned_id, .code = code, .reason = owned_reason });
        if (std.mem.eql(u8, code, "SessionBusy")) report.busy += 1 else report.unreadable += 1;
    }
};

/// Converts every v1 family v2 does not hold, opening none (TLA
/// `Request("all")`), and cleans what an earlier conversion left of those
/// it does. A busy family is skipped at once, and one that cannot be
/// converted is skipped with its reason; only what would stop every other
/// family too stops the run. Caller owns the report.
pub fn convertAll(store: *Store, alloc: Allocator) !ConvertReport {
    io_mod.e2eFailIfDurableMutationAttempted();
    var report: ConvertReport = .{};
    errdefer report.deinit(alloc);
    const roots = try v1_conversion.rootIds(alloc, store.home);
    defer {
        for (roots) |root| root.deinit(alloc);
        alloc.free(roots);
    }
    var reason: [v1_conversion.Problem.capacity]u8 = undefined;
    for (roots) |root| {
        const id = root.id;
        // A session v2 holds is converted, whatever its leftover v1 folder
        // holds; `cleanLeftovers` keeps one it may not take (D61).
        if (store.manager.peek(alloc, id)) |peeked_value| {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            cleanLeftovers(store, alloc, id, &peeked.state);
            continue;
        } else |err| switch (err) {
            error.NotFound, error.InvalidArgument => {},
            else => {
                try report.skip(alloc, id, "InvalidSessionFormat", std.mem.print(&reason, "the new store can't read its copy ({s})", .{@errorName(err)}) catch null);
                continue;
            },
        }
        if (root.unreadable) |why| {
            try report.skip(alloc, id, "InvalidSessionFormat", why);
            continue;
        }
        var conversion: Conversion = .{ .store = store, .alloc = alloc, .host = .ask, .started = io_mod.nanoTimestamp(), .notice = store.notice };
        defer conversion.deinit();
        const outcome = conversion.family(id, 0) catch |err| switch (err) {
            error.OutOfMemory, error.NoSpaceLeft, error.ReadOnlyFileSystem => return err,
            error.SessionNotFound => continue,
            error.SessionBusy => {
                try report.skip(alloc, id, "SessionBusy", null);
                continue;
            },
            error.InvalidSessionFormat => {
                try report.skip(alloc, id, "InvalidSessionFormat", store.problem.text());
                continue;
            },
            else => {
                try report.skip(alloc, id, "InvalidSessionFormat", std.mem.print(&reason, "the conversion failed ({s})", .{@errorName(err)}) catch null);
                continue;
            },
        };
        if (outcome == .converted) {
            report.converted += 1;
            const ms = @as(f64, @floatFromInt(io_mod.nanoTimestamp() - conversion.started)) / std.time.ns_per_ms;
            debug_trace.logf("convert", "action=Converted session={s} members={d} turns={d} files={d} ms={d:.3}", .{ id, conversion.members, conversion.turns, conversion.files, ms });
            try report.left_out.ensureUnusedCapacity(alloc, conversion.left_out.items.len);
            for (conversion.left_out.items, 0..) |file, index| {
                const owned_root = alloc.dupe(u8, id) catch |err| {
                    // Those moved so far are the report's now.
                    const rest = conversion.left_out.items[index..];
                    @memmove(conversion.left_out.items[0..rest.len], rest);
                    conversion.left_out.shrinkRetainingCapacity(rest.len);
                    return err;
                };
                report.left_out.appendAssumeCapacity(.{ .id = owned_root, .file = file });
            }
            conversion.left_out.clearRetainingCapacity();
        }
    }
    // After every family converted, so a child its root left behind is named.
    report.kept_children = try keptChildren(store, alloc);
    return report;
}

/// A session an older fx saved as a subagent that no conversion takes, and
/// why no fx opens it (D88). Its v1 folder is kept as it is.
pub const KeptChild = struct {
    id: []u8,
    reason: []u8,
    /// Whether its converted copy left something out that its folder
    /// keeps (D62).
    keeps: bool = false,
};

pub fn freeKeptChildren(alloc: Allocator, kept: []KeptChild) void {
    for (kept) |child| {
        alloc.free(child.id);
        alloc.free(child.reason);
    }
    alloc.free(kept);
}

/// Each v1 child whose parent is not a v1 root, with why no fx opens it
/// (D88): one v2 already holds, whose folder a cleanup kept (D60), a child
/// of an earlier subagent, which v1 never let a subagent message, or one
/// whose parent is gone or does not list it. Reads only. Caller owns the
/// result; free it with `freeKeptChildren`.
fn keptChildren(store: *Store, alloc: Allocator) ![]KeptChild {
    var complete = true;
    return keptChildrenUntil(store, alloc, null, &complete);
}

/// `keptChildren`, ended early when `stop` says so; `complete` is then false.
fn keptChildrenUntil(store: *Store, alloc: Allocator, stop: ?sm.Stop, complete: *bool) ![]KeptChild {
    const strays = v1_conversion.strayChildren(alloc, store.home, stop, complete) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            debug_trace.logf("convert", "action=ChildrenUnlisted err={s}", .{@errorName(err)});
            return &.{};
        },
    };
    defer {
        for (strays) |stray| stray.deinit(alloc);
        alloc.free(strays);
    }
    var kept: std.ArrayList(KeptChild) = .empty;
    errdefer {
        for (kept.items) |child| {
            alloc.free(child.id);
            alloc.free(child.reason);
        }
        kept.deinit(alloc);
    }
    try kept.ensureTotalCapacity(alloc, strays.len);
    for (strays) |stray| {
        if (sm.Stop.now(stop)) {
            debug_trace.logf("convert", "action=KeptChildrenCancelled session={s}", .{stray.id});
            complete.* = false;
            break;
        }
        const verdict = try strayReason(store, alloc, stray);
        errdefer alloc.free(verdict.reason);
        debug_trace.logf("convert", "action=KeptChild session={s} reason=\"{s}\"", .{ stray.id, verdict.reason });
        kept.appendAssumeCapacity(.{ .id = try alloc.dupe(u8, stray.id), .reason = verdict.reason, .keeps = verdict.keeps });
    }
    return kept.toOwnedSlice(alloc);
}

const StrayVerdict = struct { reason: []u8, keeps: bool = false };

/// Why no fx opens `stray`, for `keptChildren`, and whether its folder
/// keeps something its converted copy left out. Caller owns the reason.
fn strayReason(store: *Store, alloc: Allocator, stray: v1_conversion.Stray) !StrayVerdict {
    if (store.manager.peek(alloc, stray.id)) |peeked_value| {
        var peeked = peeked_value;
        defer peeked.deinit(alloc);
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const source = try parseV1Source(scratch.allocator(), peeked.state.v1_source);
        return .{ .reason = try convertedReason(alloc, source), .keeps = if (source) |known| known.keeps() else false };
    } else |err| switch (err) {
        error.NotFound, error.InvalidArgument => {},
        error.OutOfMemory => return err,
        else => return .{ .reason = try alloc.print("fx can't read its converted copy ({s}), so this folder stays as it is", .{@errorName(err)}) },
    }
    const parent = stray.parent orelse return .{ .reason = try alloc.dupe(u8, "it names no parent session, so no fx opens it") };
    return .{ .reason = try switch (stray.parent_kind) {
        .child => alloc.print("it is a subagent of the earlier subagent {s}, which no fx opens", .{parent}),
        .unreadable => alloc.print("its parent session {s} can't be read, so it stays with it", .{parent}),
        .absent => if (store.manager.peek(alloc, parent)) |peeked_value| blk: {
            var peeked = peeked_value;
            defer peeked.deinit(alloc);
            break :blk switch (peeked.role) {
                .child => alloc.print("it is a subagent of the earlier subagent {s}, which no fx opens", .{parent}),
                .root => alloc.print("its parent {s} does not list it, so no fx opens it", .{parent}),
            };
        } else |_| alloc.print("its parent session {s} is gone, so no fx opens it", .{parent}),
    } };
}

/// Why a converted subagent's v1 folder stays, from its copy's `source`
/// (D62). Caller owns it.
fn convertedReason(alloc: Allocator, source: ?V1Source) ![]u8 {
    const known = source orelse V1Source{};
    const count = known.leftOutCount();
    if (count == 1 and known.left_out.len == 1) return alloc.print("fx converted it already without {s}, so this folder keeps it", .{known.left_out[0].file.text});
    if (count > 0) return alloc.print("fx converted it already without {d} of its files, so this folder keeps them", .{count});
    return alloc.dupe(u8, "fx converted it already, so anything an older fx added since stays only in this folder");
}

const ConversionStorageError = error{ NoSpaceLeft, AccessDenied, ReadOnlyFileSystem, FileTooBig, SessionStoreUnavailable };

/// A v2 store step of a conversion that failed: its storage cause when it
/// has one (D29), else `SessionStoreUnavailable`.
fn conversionStorageFailed(comptime step: []const u8, err: anyerror) ConversionStorageError {
    debug_trace.logf("convert", "action=StoreFailed step=" ++ step ++ " err={s}", .{@errorName(err)});
    return switch (err) {
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileTooBig => error.FileTooBig,
        else => error.SessionStoreUnavailable,
    };
}

fn copyFailed(id: []const u8, err: anyerror) bool {
    debug_trace.logf("session", "event=sessions_v2_files_copy_incomplete session={s} err={s}", .{ id, @errorName(err) });
    return false;
}

/// Side folders are a few levels deep (a kind, then files); deeper trees
/// are not fx's and are left out.
const max_copy_depth = 8;

/// `openSource` opens each folder below `source`, never through a symlink.
fn copyTree(comptime openSource: anytype, source: *io_mod.VerifiedDir, target: *io_mod.VerifiedDir, depth: usize) bool {
    const io = io_mod.getIo();
    var complete = true;
    var it = source.dir.iterate();
    while (it.next(io) catch |err| return copyFailed("tree", err)) |entry| switch (entry.kind) {
        .directory => {
            if (depth + 1 == max_copy_depth) {
                complete = copyFailed(entry.name, error.TooDeep);
                continue;
            }
            var from = (openSource(source, entry.name) catch |err| {
                complete = copyFailed(entry.name, err);
                continue;
            }) orelse continue;
            defer from.close();
            var to = io_mod.openOrCreateVerifiedPrivateDir(target, entry.name) catch |err| {
                complete = copyFailed(entry.name, err);
                continue;
            };
            defer to.close();
            if (!copyTree(openSource, &from, &to, depth + 1)) complete = false;
        },
        .file => copyFile(source.dir, target.dir, entry.name) catch |err| {
            complete = copyFailed(entry.name, err);
        },
        else => complete = copyFailed(entry.name, error.NotAFile),
    };
    return complete;
}

fn copyFile(from: std.Io.Dir, to: std.Io.Dir, name: []const u8) !void {
    var source = try io_mod.openExistingReadOnlyRegularFile(from, name, .no_follow);
    defer source.close(io_mod.getIo());
    try copyOpenedFile(&source, to, name);
}

fn copyOpenedFile(source: *std.Io.File, to: std.Io.Dir, name: []const u8) !void {
    const io = io_mod.getIo();
    var target = try to.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600), .resolve_beneath = true });
    defer target.close(io);
    var buffer: [16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try source.readPositional(io, &.{&buffer}, offset);
        if (n == 0) break;
        try target.writePositionalAll(io, buffer[0..n], offset);
        offset += n;
    }
}

/// Where `restoreFrom` puts the number of the turn behind each history entry,
/// and what the history leaves out of its first kept turn.
const TurnNumbers = struct {
    alloc: Allocator,
    list: *std.ArrayList(?u64),
    trim: *Trim,
};

/// Rebuilds fx's history and settings from `state` and its log: the newest
/// compaction's summary, then every turn after it (or after the turn it
/// kept). A turn a crash or close ended has no `interruption` item and
/// comes back interrupted: `failed` after a crash, `cancelled` after a
/// close. Caller owns the result.
fn restoreFrom(src: Source, alloc: Allocator, sa: Allocator, state: sm.State, numbers: ?TurnNumbers) !Restored {
    var restored = try settingsFrom(alloc, sa, state);
    errdefer restored.deinit(alloc);

    var history: std.ArrayList(types.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    var from: sm.From = .start;
    var skip_offset: ?u64 = null;
    var covered: types.ContextHistoryCut = .{};
    var keep_from_turn: ?u64 = null;
    if (state.compaction_offset) |offset| {
        const cursor: sm.Cursor = .{ .offset = offset, .seq = state.last_compaction_seq.? };
        var page = try src.read(sa, .{ .at = cursor }, 1);
        defer page.deinit();
        const data = compactedData(&page) orelse {
            debug_trace.logf("session", "event=sessions_v2_compaction_unreadable session={s} offset={d}", .{ src.id, offset });
            return error.InvalidSessionFormat;
        };
        const compacted = try decodeCompacted(sa, data);
        const line_turn = page.entries[0].body.?.compacted.turn;
        try history.ensureUnusedCapacity(alloc, 1);
        if (numbers) |n| try n.list.append(n.alloc, null);
        history.appendAssumeCapacity(.{ .compacted_summary = .{
            .summary = try alloc.dupe(u8, compacted.summary.text),
            .removed_turn_count = compacted.removed_turn_count,
            .compaction_count = compacted.compaction_count,
            .root_user_messages_complete = false,
            .permission_feedback_complete = false,
        } });
        skip_offset = offset;
        from = .{ .at = cursor };
        if (compacted.keep_from_turn) |turn| from = .{ .at = try src.findTurnStart(sa, cursor, turn) };
        covered = .{ .tool_steps = compacted.keep_tool_steps, .steering = compacted.keep_steering };
        keep_from_turn = compacted.keep_from_turn;
        // A continuation fx gave up after this compaction inside it moved the
        // history start, and the superseded item that closed it says where
        // (`Session.givenUpStart`).
        if (line_turn) |turn| if (try src.givenUpStart(sa, cursor, turn)) |start| {
            debug_trace.logf("session", "event=sessions_v2_given_up_start_read session={s} turn={d} keep_from={?d} tool_steps={d} steering={d}", .{ src.id, turn, start.keep_from_turn, start.keep_tool_steps, start.keep_steering });
            keep_from_turn = start.keep_from_turn;
            covered = .{ .tool_steps = start.keep_tool_steps, .steering = start.keep_steering };
            from = .{ .at = try src.findTurnStart(sa, cursor, start.keep_from_turn.?) };
        };
    }
    var sink: RestoreSink = .{ .alloc = alloc, .history = &history, .numbers = numbers };
    var replay_sink = ReplaySink.init(&sink);
    var kept: KeptTurns = .{ .keep_from_turn = keep_from_turn, .keep_tool_steps = covered.tool_steps };
    replay_sink.kept = &kept;
    try replay(src, alloc, sa, from, skip_offset, replay_sink);
    if (skip_offset != null) history.items[0].compacted_summary.kept_turns = kept.count;
    if (numbers) |n| n.trim.* = .{};
    // The cut covers steps of the turn the compaction names. A turn
    // superseded after the cut and written again afresh, as fx wrote one
    // before it saved such turns whole, holds only fx's view after the cut,
    // and trimming it would drop steps the compaction never covered.
    const cut_turn_kept = sink.first_turn == null or sink.first_turn.? == keep_from_turn;
    if ((covered.tool_steps != 0 or covered.steering != 0) and !cut_turn_kept) {
        debug_trace.logf("session", "event=sessions_v2_compaction_cut_superseded session={s} cut_turn={?d} first_kept_turn={?d} tool_steps={d} steering={d}", .{ src.id, keep_from_turn, sink.first_turn, covered.tool_steps, covered.steering });
    } else if (covered.tool_steps != 0 or covered.steering != 0) {
        if (try trimFirstKept(alloc, sa, &history, covered, src.id)) {
            if (numbers) |n| n.trim.* = .{ .turn = n.list.items[1], .tool_steps = covered.tool_steps, .steering = covered.steering };
        }
    }
    restored.history = try history.toOwnedSlice(alloc);
    return restored;
}

/// Leaves out of the first kept turn the steps and steering messages a
/// compaction inside it summarized, as fx's history leaves them out when it
/// compacts (D87). A turn that does not have them stays whole, with a trace
/// line, so a resume is never refused for it. Returns whether it trimmed.
fn trimFirstKept(alloc: Allocator, sa: Allocator, history: *std.ArrayList(types.HistoryTurn), covered: types.ContextHistoryCut, id: []const u8) !bool {
    if (history.items.len < 2) return false;
    const kept = history_range.contextHistoryRange(sa, history.items[1..2], covered, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_compaction_cut_kept_whole session={s} tool_steps={d} steering={d} reason={s}", .{ id, covered.tool_steps, covered.steering, @errorName(err) });
            return false;
        },
    };
    const owned = try types.dupeHistoryTurn(alloc, kept[0]);
    types.freeHistoryTurn(alloc, history.items[1]);
    history.items[1] = owned;
    return true;
}

/// fx's settings from `state`, with an empty history. Caller owns the result.
fn settingsFrom(alloc: Allocator, sa: Allocator, state: sm.State) !Restored {
    const language = if (state.language) |raw| try decodeLanguage(sa, raw) else types.ConversationLanguage.default();
    var restored: Restored = .{
        .history = &.{},
        .language = language,
        .created_at_ms = std.math.cast(i64, state.created_ms) orelse 0,
        .updated_at_ms = std.math.cast(i64, state.updated_ms) orelse 0,
    };
    errdefer restored.deinit(alloc);
    if (state.title) |raw| restored.title = try alloc.dupe(u8, try decodeSavedText(sa, raw));
    if (state.prefs) |raw| restored.preferences = try decodePreferences(alloc, raw);
    if (state.permissions) |raw| restored.permission_state = try session_codec.decodePermissionState(alloc, raw);
    return restored;
}

/// Every turn in the log, oldest first, with each compaction's summary where
/// its line sits, as v1's archive lists them for `fx session {id}` (D32).
/// Pages are freed as they are read. Caller owns the result.
fn detailHistory(src: Source, alloc: Allocator) ![]types.HistoryTurn {
    var history: std.ArrayList(types.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| types.freeHistoryTurn(alloc, turn);
        history.deinit(alloc);
    }
    var sink: DetailSink = .{ .alloc = alloc, .history = &history };
    try replay(src, alloc, alloc, .start, null, ReplaySink.init(&sink));
    return history.toOwnedSlice(alloc);
}

/// Keeps each turn for resume, with the number of the turn that holds it.
const RestoreSink = struct {
    alloc: Allocator,
    history: *std.ArrayList(types.HistoryTurn),
    numbers: ?TurnNumbers,
    /// The log turn the first restored turn came from.
    first_turn: ?u64 = null,
    restored_any: bool = false,

    fn turn(sink: *RestoreSink, value: types.HistoryTurn, number: ?u64) !void {
        errdefer types.freeHistoryTurn(sink.alloc, value);
        try sink.history.ensureUnusedCapacity(sink.alloc, 1);
        if (sink.numbers) |n| try n.list.append(n.alloc, number);
        if (!sink.restored_any) sink.first_turn = number;
        sink.restored_any = true;
        sink.history.appendAssumeCapacity(value);
    }

    /// The newest summary already leads the history (`restoreFrom`).
    fn summary(_: *RestoreSink, _: []const u8) !void {}
};

/// Keeps every turn and each compaction's summary where its line sits,
/// counted as v1's archive counts them: the turns before the summary, and
/// its place among the compactions (D32).
const DetailSink = struct {
    alloc: Allocator,
    history: *std.ArrayList(types.HistoryTurn),
    turns: usize = 0,
    compactions: usize = 0,

    fn turn(sink: *DetailSink, value: types.HistoryTurn, _: ?u64) !void {
        errdefer types.freeHistoryTurn(sink.alloc, value);
        try sink.history.append(sink.alloc, value);
        sink.turns += 1;
    }

    fn summary(sink: *DetailSink, data: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(sink.alloc);
        defer arena.deinit();
        const compacted = try decodeCompacted(arena.allocator(), data);
        const text = try sink.alloc.dupe(u8, compacted.summary.text);
        errdefer sink.alloc.free(text);
        try sink.history.append(sink.alloc, .{ .compacted_summary = .{
            .summary = text,
            .removed_turn_count = sink.turns,
            .compaction_count = sink.compactions + 1,
            .root_user_messages_complete = false,
            .permission_feedback_complete = false,
        } });
        sink.compactions += 1;
    }
};

/// Moves `restored` into v1's `DurableSessionState` with its stored title;
/// `restored` keeps only what it still owns. Caller owns the result.
fn resumedOf(alloc: Allocator, restored: *Restored, id: []const u8, workspace: []const u8) !Resumed {
    const id_copy = try alloc.dupe(u8, id);
    errdefer alloc.free(id_copy);
    const origin = try alloc.dupe(u8, workspace);
    errdefer alloc.free(origin);
    const workspace_copy = try alloc.dupe(u8, workspace);
    errdefer alloc.free(workspace_copy);
    // Every session starts with its preferences (`create`).
    const preferences = restored.preferences orelse return error.InvalidSessionFormat;
    restored.preferences = null;
    const resumed: Resumed = .{
        .state = .{
            .id = id_copy,
            .origin_workspace_root = origin,
            .workspace_root = workspace_copy,
            .created_at_ms = restored.created_at_ms,
            .updated_at_ms = restored.updated_at_ms,
            .conversation_language = restored.language,
            .preferences = preferences,
            .history = restored.history,
            // v1 reloads its totals as zero as well.
            .total_input_tokens = 0,
            .total_output_tokens = 0,
            .permission_state = restored.permission_state orelse .{},
        },
        .title = restored.title,
    };
    restored.history = &.{};
    restored.permission_state = null;
    restored.title = null;
    return resumed;
}

fn lastStarted(entry: sm.Entry) ?u64 {
    return switch (entry.body.?) {
        .item => |piece| piece.turn,
        else => null,
    };
}

// Borrows its context for the synchronous replay call. Turn callbacks take
// ownership even on failure; summary bytes remain owned by the current page.
const ReplaySink = struct {
    context: *anyopaque,
    turn_fn: *const fn (*anyopaque, types.HistoryTurn, ?u64) anyerror!void,
    summary_fn: *const fn (*anyopaque, []const u8) anyerror!void,
    /// Set when reading stopped at a damaged line, so the turns after it
    /// are missing. Null when the caller does not need to know.
    damaged: ?*bool = null,
    /// Counts the turns the skipped compaction kept. Null when the caller
    /// does not need to know.
    kept: ?*KeptTurns = null,

    fn init(sink: anytype) ReplaySink {
        const SinkPtr = @TypeOf(sink);
        const Callbacks = struct {
            fn turn(context: *anyopaque, value: types.HistoryTurn, number: ?u64) anyerror!void {
                const typed: SinkPtr = @ptrCast(@alignCast(context));
                return typed.turn(value, number);
            }

            fn summary(context: *anyopaque, data: []const u8) anyerror!void {
                const typed: SinkPtr = @ptrCast(@alignCast(context));
                return typed.summary(data);
            }
        };
        return .{ .context = @ptrCast(sink), .turn_fn = Callbacks.turn, .summary_fn = Callbacks.summary };
    }

    fn turn(sink: ReplaySink, value: types.HistoryTurn, number: ?u64) anyerror!void {
        return sink.turn_fn(sink.context, value, number);
    }

    fn summary(sink: ReplaySink, data: []const u8) anyerror!void {
        return sink.summary_fn(sink.context, data);
    }
};

/// The turns the compaction `replay` skips kept raw after its summary: the
/// ones whose records began before its line and still hold a step from
/// before it. A turn that ended before the line counts. A turn still open at
/// the line counts when it had more steps before it than the compaction
/// covered: `keep_tool_steps` of the turn `keep_from_turn` names, which the
/// restore leaves out (D87), and none of any later turn. Its steps before the
/// line are the finished ones and the one whose calls were saved running:
/// that step's reply came before the compaction, though its finished pieces
/// may be saved after the line. So a turn that saved only its message, or
/// only steps the summary took, holds nothing from before the summary and
/// does not count, though the compaction kept its message. Turns that began
/// after the line are never kept ones.
const KeptTurns = struct {
    keep_from_turn: ?u64,
    keep_tool_steps: usize,
    count: usize = 0,

    /// Whether the turn open at the compaction's line had a step before it
    /// that the compaction kept. `running_step`: a step whose calls were
    /// saved running has no finished pieces yet.
    fn openKept(self: *const KeptTurns, builder: *const session_log.ConversationTurnBuilder, open_turn: ?u64, running_step: bool) bool {
        if (builder.isIdle()) return false;
        const covered = if (open_turn != null and open_turn == self.keep_from_turn) self.keep_tool_steps else 0;
        const open_step = running_step or builder.pending_replay != null or builder.calls.items.len != 0;
        return builder.steps.items.len + @intFromBool(open_step) > covered;
    }
};

/// Whether a call saved running has neither a finished call nor a result
/// among the open turn's pieces yet.
fn hasUnfinishedRunning(running: []const session_event.ConversationToolCall, represented: []const []const u8) bool {
    for (running) |call| if (!containsId(represented, call.call_id)) return true;
    return false;
}

/// A superseded turn the skipped compaction kept: its prompt, the ids of the
/// calls it saved, and the replies it saved with the provider's state. The
/// write that supersedes it, as fx did before it saved a cut turn whole, or
/// when a cut's view no longer matches the stream (`writeSupersededReference`,
/// `writeCutCopy`), starts a fresh copy: the same prompt, calls, and replies
/// under a new number, so the copy is the kept turn. A turn that only
/// supersedes a failed one has another prompt, or other calls and replies,
/// and is not.
const KeptCopy = struct {
    prompt: []const u8,
    call_ids: []const []const u8,
    /// `replyDigest` of each reply. A reply's text can repeat, as "Done."
    /// does; the provider's state holds its signed reasoning, which no other
    /// reply has. A reply without that state binds nothing to refold.
    replies: []const []const u8,

    /// Copies what `builder`, the superseded turn, and its `running` calls
    /// hold, into `arena`.
    fn of(arena: Allocator, builder: *const session_log.ConversationTurnBuilder, running: []const session_event.ConversationToolCall) !KeptCopy {
        var ids: std.ArrayList([]const u8) = .empty;
        var replies: std.ArrayList([]const u8) = .empty;
        for (builder.steps.items) |step| {
            for (step.tool_calls) |call| try ids.append(arena, try arena.dupe(u8, call.id));
            if (step.provider_replay) |state| try replies.append(arena, try arena.dupe(u8, &replyDigest(state)));
        }
        for (builder.calls.items) |call| try ids.append(arena, try arena.dupe(u8, call.id));
        for (running) |call| try ids.append(arena, try arena.dupe(u8, call.call_id));
        if (builder.pending_replay) |state| try replies.append(arena, try arena.dupe(u8, &replyDigest(state)));
        const prompt = if (builder.user) |user| user.text else "";
        return .{ .prompt = try arena.dupe(u8, prompt), .call_ids = ids.items, .replies = replies.items };
    }

    fn replyDigest(state: types.ProviderReplay) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(state.parts_json, &digest, .{});
        return digest;
    }
};

/// Forgets the kept turn a copy could repeat, once a turn that is not its
/// copy begins or any turn ends.
fn forgetKeptCopy(kept_copy: *?KeptCopy, copy_prompt: *bool, arena: *std.heap.ArenaAllocator) void {
    kept_copy.* = null;
    copy_prompt.* = false;
    _ = arena.reset(.retain_capacity);
}

/// Counts one turn `replay` hands on when the compaction kept it.
fn countKept(sink: ReplaySink, kept: bool) void {
    if (!kept) return;
    if (sink.kept) |counted| counted.count += 1;
}

/// A turn that a yield, a crash, or a closed window stopped, which `replay` holds until
/// the next turn shows whether it continues it.
const HeldTurn = struct {
    turn: types.HistoryTurn,
    number: u64,
    /// The skipped compaction kept it (`KeptTurns`): it ended before the
    /// compaction's line, or was the open turn there with a kept step.
    kept: bool = false,
};

/// Hands `held` to `sink`, which takes it even on failure, and clears it.
fn sinkHeld(sink: ReplaySink, held: *?HeldTurn) !void {
    const value = held.* orelse return;
    held.* = null;
    countKept(sink, value.kept);
    try sink.turn(value.turn, value.number);
}

/// Ends the wait of the held turn, which nothing continued: hands it to
/// `sink` as it is, then the summaries read while it waited.
fn releaseHeld(sink: ReplaySink, held: *?HeldTurn, waiting: *WaitingSummaries) !void {
    try sinkHeld(sink, held);
    try waiting.flush(sink);
}

/// Compaction summaries a replay read while a stopped turn waited for its
/// continuation, or while that continuation ran. Only a turn that stays ends
/// that wait, as only such a turn joins fx's history: a turn fx drops, a
/// continuation fx gives up, or a compaction leaves the stopped turn waiting
/// (`tests/tla/session/HistoryReadBack.tla` LiveIsReload). The summaries go
/// to the sink when the wait ends, in log order (`endStayingTurn`).
const WaitingSummaries = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList([]const u8) = .empty,

    fn init(alloc: Allocator) WaitingSummaries {
        return .{ .arena = std.heap.ArenaAllocator.init(alloc) };
    }

    fn deinit(self: *WaitingSummaries) void {
        self.arena.deinit();
    }

    fn waits(self: *const WaitingSummaries) bool {
        return self.items.items.len > 0;
    }

    /// Keeps a copy of `data`, since the page that holds it is freed.
    fn add(self: *WaitingSummaries, data: []const u8) !void {
        const a = self.arena.allocator();
        try self.items.append(a, try a.dupe(u8, data));
    }

    fn flush(self: *WaitingSummaries, sink: ReplaySink) !void {
        for (self.items.items) |data| try sink.summary(data);
        self.items.clearRetainingCapacity();
    }
};

/// Frees the held turn a continuation in the copy format replaced, once that
/// continuation ended without a supersede, and clears it.
fn dropReplaced(alloc: Allocator, replaced: *?HeldTurn) void {
    const value = replaced.* orelse return;
    replaced.* = null;
    types.freeHistoryTurn(alloc, value.turn);
}

/// Whether a continuation's marker says its yielded turn's pieces are in the
/// log before it. A marker that does not decode says no, the copy format.
fn continuedExtends(a: Allocator, data: []const u8) Allocator.Error!bool {
    const Marker = struct { extends: bool = false };
    const marker = json_decode.parseFromSliceLeaky(Marker, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return marker.extends;
}

/// The crashes a `turn_continued` marker counts: 0 for a marker without one
/// and for data that does not decode, and capped at 255, the most
/// `InterruptedRequest.crashes` holds.
fn continuedCrashes(a: Allocator, data: []const u8) u8 {
    const Marker = struct { crashes: u64 = 0 };
    const marker = json_decode.parseFromSliceLeaky(Marker, a, data, .{ .ignore_unknown_fields = true }) catch return 0;
    return @intCast(@min(marker.crashes, std.math.maxInt(u8)));
}

/// A finished turn as the replay reports it, with its log number.
const JoinedTurn = struct {
    turn: types.HistoryTurn,
    number: ?u64,
    /// It continues a held turn the skipped compaction kept.
    held_kept: bool = false,
};

/// Gives `turn`, a finished turn numbered `number`, its held turn when it
/// continues one: they merge into one turn, numbered as the held turn is
/// (RULES R1.8), and `held` is cleared. Otherwise `turn` and `number` are
/// returned as they are.
fn joinHeld(alloc: Allocator, held: *?HeldTurn, continues_held: *bool, turn: types.HistoryTurn, number: ?u64) !JoinedTurn {
    if (!continues_held.*) return .{ .turn = turn, .number = number };
    continues_held.* = false;
    const value = held.* orelse {
        types.freeHistoryTurn(alloc, turn);
        return error.InvalidConversationFrame;
    };
    held.* = null;
    return .{ .turn = try mergeContinued(alloc, value.turn, turn), .number = value.number, .held_kept = value.kept };
}

/// What becomes of a turn that stays when it ends.
const StayingEnd = union(enum) {
    /// It is final: the sink takes it now.
    final,
    /// A crash or a closed window stopped it: it waits for the next turn,
    /// which may continue it, as the held turn under this number unless it
    /// continues one.
    held: u64,
};

/// Ends `turn`, a turn that stays, numbered `number`, in log order, whatever
/// ends it (`tests/tla/session/HistoryReadBack.tla` DetailInLogOrder): a held
/// turn it does not continue ended first, so it goes to the sink first; the
/// summaries read while a stopped turn waited come next, since this turn
/// ends after them; then the turn itself, joined to the held turn it
/// continues, or, for `.held`, as the new held turn. `kept` says whether the
/// skipped compaction kept it.
fn endStayingTurn(
    alloc: Allocator,
    sink: ReplaySink,
    held: *?HeldTurn,
    waiting: *WaitingSummaries,
    continues_held: *bool,
    turn: types.HistoryTurn,
    number: ?u64,
    kept: bool,
    end: StayingEnd,
) !void {
    if (!continues_held.*) sinkHeld(sink, held) catch |err| {
        types.freeHistoryTurn(alloc, turn);
        return err;
    };
    const joined = try joinHeld(alloc, held, continues_held, turn, number);
    waiting.flush(sink) catch |err| {
        types.freeHistoryTurn(alloc, joined.turn);
        return err;
    };
    switch (end) {
        .final => {
            countKept(sink, kept or joined.held_kept);
            try sink.turn(joined.turn, joined.number);
        },
        .held => |fallback| held.* = .{ .turn = joined.turn, .number = joined.number orelse fallback, .kept = kept or joined.held_kept },
    }
}

/// Drops the open builder of a continuation that never ended. Its held turn
/// stays, and is sunk as it is.
fn abandonContinuation(alloc: Allocator, session_id: []const u8, reason: []const u8, builder: *session_log.ConversationTurnBuilder, continues_held: *bool) void {
    if (!continues_held.*) return;
    continues_held.* = false;
    if (!builder.isIdle()) debug_trace.logf("session", "event=sessions_v2_replay_continuation_abandoned session={s} dropped=continuation_pieces reason={s}", .{ session_id, reason });
    builder.deinit();
    builder.* = session_log.ConversationTurnBuilder.init(alloc);
}

/// Frees a list that a merge moved into its result: only the list itself,
/// since its entries now belong to the result.
fn freeMovedList(comptime T: type, alloc: Allocator, list: []T) void {
    if (list.len > 0) alloc.free(list);
}

/// A new list of `first` then `second`, with their entries copied (not moved:
/// the caller frees the inputs' lists with `freeMovedList`).
fn joinedList(comptime T: type, alloc: Allocator, first: []T, second: []T) ![]T {
    if (first.len + second.len == 0) return &.{};
    const joined = try alloc.alloc(T, first.len + second.len);
    @memcpy(joined[0..first.len], first);
    @memcpy(joined[first.len..], second);
    return joined;
}

/// One turn from `earlier`, the turn that a yield, a crash, or a closed window stopped,
/// and `later`, the turn that continued it. The user message is `earlier`'s,
/// every other field is `later`'s, and the execution memory is both turns' in
/// order. `later`'s steering and context notes count their steps from its own
/// first step, so they move past `earlier`'s steps. Takes both turns; on error
/// it frees both.
fn mergeContinued(alloc: Allocator, earlier: types.HistoryTurn, later: types.HistoryTurn) !types.HistoryTurn {
    var first = earlier;
    var second = later;
    errdefer {
        types.freeHistoryTurn(alloc, first);
        types.freeHistoryTurn(alloc, second);
    }
    if (std.meta.activeTag(first) != .interrupted) return error.InvalidConversationFrame;
    const head: *types.InterruptedHistoryTurn = &first.interrupted;
    const tail: *types.ExecutionMemory = switch (second) {
        .assistant => |*value| &value.execution,
        .interrupted => |*value| &value.execution,
        .compacted_summary => return error.InvalidConversationFrame,
    };
    const head_steps = head.execution.tool_steps.len;

    // Every allocation first: a failure here frees both turns whole.
    const tool_steps = try joinedList(types.ToolExecutionStep, alloc, head.execution.tool_steps, tail.tool_steps);
    errdefer freeMovedList(types.ToolExecutionStep, alloc, tool_steps);
    const files = try joinedList(types.FileEvidence, alloc, head.execution.files, tail.files);
    errdefer freeMovedList(types.FileEvidence, alloc, files);
    const steering = try joinedList(types.PersistedSteering, alloc, head.execution.steering, tail.steering);
    errdefer freeMovedList(types.PersistedSteering, alloc, steering);
    const context_notes = try joinedList(types.PersistedContextNote, alloc, head.execution.context_notes, tail.context_notes);
    errdefer freeMovedList(types.PersistedContextNote, alloc, context_notes);
    const model_calls = try joinedList(types.ModelCallRecord, alloc, head.execution.model_calls, tail.model_calls);
    errdefer freeMovedList(types.ModelCallRecord, alloc, model_calls);
    const bridge_calls = try joinedList(types.BridgeCallRecord, alloc, head.execution.bridge_calls, tail.bridge_calls);
    errdefer freeMovedList(types.BridgeCallRecord, alloc, bridge_calls);

    // Nothing below can fail: the lists are moved, and the inputs' lists freed.
    for (steering[head.execution.steering.len..]) |*entry| entry.after_tool_step_count += head_steps;
    for (context_notes[head.execution.context_notes.len..]) |*note| note.after_tool_step_count += head_steps;
    freeMovedList(types.ToolExecutionStep, alloc, head.execution.tool_steps);
    freeMovedList(types.FileEvidence, alloc, head.execution.files);
    freeMovedList(types.PersistedSteering, alloc, head.execution.steering);
    freeMovedList(types.PersistedContextNote, alloc, head.execution.context_notes);
    freeMovedList(types.ModelCallRecord, alloc, head.execution.model_calls);
    freeMovedList(types.BridgeCallRecord, alloc, head.execution.bridge_calls);
    freeMovedList(types.ToolExecutionStep, alloc, tail.tool_steps);
    freeMovedList(types.FileEvidence, alloc, tail.files);
    freeMovedList(types.PersistedSteering, alloc, tail.steering);
    freeMovedList(types.PersistedContextNote, alloc, tail.context_notes);
    freeMovedList(types.ModelCallRecord, alloc, tail.model_calls);
    freeMovedList(types.BridgeCallRecord, alloc, tail.bridge_calls);
    // The runtime context of the turn that captured it wins, and the other is freed.
    var runtime_context = head.execution.runtime_context;
    if (tail.runtime_context) |texts| {
        if (runtime_context == null) runtime_context = texts else types.freeRuntimeContext(alloc, texts);
    }
    // So does the toolbox menu of the turn that kept it, and the newer note
    // wins (D103).
    var toolbox_menu = head.execution.toolbox_menu;
    if (tail.toolbox_menu) |menu| {
        if (toolbox_menu == null) toolbox_menu = menu else alloc.free(menu.text);
    }
    const toolbox_noted = tail.toolbox_noted orelse head.execution.toolbox_noted;
    const turn_summary = tail.turn_summary orelse head.execution.turn_summary;
    const execution: types.ExecutionMemory = .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = toolbox_noted,
        // The effort and update of the turn that started the chain, as its first request sent them.
        .turn_effort = head.execution.turn_effort orelse tail.turn_effort,
        .effort_update = if (head.execution.turn_effort != null) head.execution.effort_update else tail.effort_update,
        .turn_summary = turn_summary,
        .model_calls = model_calls,
        .bridge_calls = bridge_calls,
    };

    var user = head.user;
    const later_user: *types.UserTurn = switch (second) {
        .assistant => |*value| &value.user,
        .interrupted => |*value| &value.user,
        .compacted_summary => unreachable,
    };
    // A continued child work carries a new work id that replaces the yielded one.
    if (later_user.work_id) |work_id| {
        if (user.work_id) |old| alloc.free(old);
        user.work_id = work_id;
        later_user.work_id = null;
    }
    if (head.assistant) |text| alloc.free(text);
    if (head.tool_call) |call| types.freeToolCall(alloc, call);
    types.freeCompletedToolNames(alloc, head.completed_tool_names);
    if (head.cancelled_command) |presentation| types.freeCancelledCommandPresentation(alloc, presentation);
    if (head.cancelled_wait) |presentation| types.freeCancelledWaitPresentation(alloc, presentation);
    switch (second) {
        .assistant => |value| {
            types.freeUserTurn(alloc, value.user);
            return .{ .assistant = .{
                .user = user,
                .assistant = value.assistant,
                .execution = execution,
                .provider_replay = value.provider_replay,
            } };
        },
        .interrupted => |value| {
            types.freeUserTurn(alloc, value.user);
            return .{ .interrupted = .{
                .user = user,
                .assistant = value.assistant,
                .tool_call = value.tool_call,
                .completed_tool_names = value.completed_tool_names,
                .execution = execution,
                .cancelled_command = value.cancelled_command,
                .cancelled_wait = value.cancelled_wait,
                .terminal_reason = value.terminal_reason,
                .cancellation_origin = value.cancellation_origin,
                .stopped_by_exit = value.stopped_by_exit,
                .yielded = value.yielded,
            } };
        },
        .compacted_summary => unreachable,
    }
}

noinline fn replay(
    src: Source,
    alloc: Allocator,
    sa: Allocator,
    start: sm.From,
    skip_offset: ?u64,
    /// Takes each finished turn, even when it fails: `turn(value, number)`,
    /// and each compaction's stored data where its line sits: `summary(data)`.
    sink: ReplaySink,
) !void {
    var builder = session_log.ConversationTurnBuilder.init(alloc);
    defer builder.deinit();
    var interrupted_item = false;
    var superseded = false;
    // The open turn's newest item is the yield marker, and the open turn
    // started with the marker that it continues a held turn.
    var yield_item = false;
    var continues = false;
    // Whether the open turn's marker says its held turn's pieces are in
    // the log before it, and whether its builder continues `held`.
    var extends = false;
    var continues_held = false;
    var held: ?HeldTurn = null;
    defer if (held) |value| types.freeHistoryTurn(alloc, value.turn);
    var waiting = WaitingSummaries.init(alloc);
    defer waiting.deinit();
    // The held turn a continuation in the copy format replaces, kept until
    // that continuation ends: one superseded, as a failed continuation is
    // (`Session.endFailedContinuation`), gives it back.
    var replaced: ?HeldTurn = null;
    defer if (replaced) |value| types.freeHistoryTurn(alloc, value.turn);
    // Whether reading passed the skipped line, the open turn's number, and
    // whether that compaction kept the open turn (`KeptTurns`).
    var passed_skip = false;
    var open_turn: ?u64 = null;
    var open_kept = false;
    // The superseded kept turn a fresh copy may repeat, and whether the open
    // turn has its prompt, so the calls it saves decide (`KeptCopy`).
    var copy_arena = std.heap.ArenaAllocator.init(alloc);
    defer copy_arena.deinit();
    var kept_copy: ?KeptCopy = null;
    var copy_prompt = false;
    var piece_arena = std.heap.ArenaAllocator.init(alloc);
    defer piece_arena.deinit();
    // The open turn's calls saved as running, and the call ids its pieces
    // already answer or hold (D28).
    var turn_arena = std.heap.ArenaAllocator.init(alloc);
    defer turn_arena.deinit();
    var running: std.ArrayList(session_event.ConversationToolCall) = .empty;
    var represented: std.ArrayList([]const u8) = .empty;
    // The text of the message whose calls are running, until a finished
    // step's own assistant piece supersedes it (D51).
    var running_text: ?[]const u8 = null;
    var from = start;
    while (true) {
        var page = try src.read(sa, from, replay_page_lines);
        defer page.deinit();
        for (page.entries) |entry| {
            _ = piece_arena.reset(.retain_capacity);
            const pa = piece_arena.allocator();
            if (skip_offset) |offset| if (entry.offset == offset) {
                // A held turn ended before this line, so it stays kept; the
                // open one counts when it saved a step the compaction kept.
                passed_skip = true;
                const running_step = running_text != null or hasUnfinishedRunning(running.items, represented.items);
                open_kept = if (sink.kept) |counted| counted.openKept(&builder, open_turn, running_step) else false;
                continue;
            };
            const body = entry.body orelse continue;
            switch (body) {
                .turn_started => |started| {
                    dropReplaced(alloc, &replaced);
                    open_turn = started.turn;
                    open_kept = false;
                    copy_prompt = false;
                    interrupted_item = false;
                    superseded = false;
                    yield_item = false;
                    continues = false;
                    extends = false;
                    _ = turn_arena.reset(.retain_capacity);
                    running = .empty;
                    represented = .empty;
                    running_text = null;
                },
                .item => |piece| {
                    if (std.mem.eql(u8, piece.type, yielded_type)) {
                        yield_item = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, continued_type)) {
                        continues = true;
                        extends = try continuedExtends(pa, try src.pieceData(pa, piece));
                        continue;
                    }
                    // A record decides nothing: one saved after the marker
                    // leaves it standing, and one the next turn saves before
                    // its prompt, as a resume that asks first can, says
                    // nothing of what that turn continues. A request's recovery
                    // status (`saveModelRecovery`) decides nothing either.
                    const is_record = std.mem.eql(u8, piece.type, recovery_type) or
                        std.mem.eql(u8, piece.type, own_resend_type) or
                        std.mem.eql(u8, piece.type, model_recovery_type) or
                        std.mem.eql(u8, piece.type, closing_type);
                    if (!is_record) yield_item = false;
                    if (std.mem.eql(u8, piece.type, superseded_type)) {
                        superseded = true;
                        continue;
                    }
                    // The recovery module's record, which only a launch reads.
                    if (std.mem.eql(u8, piece.type, recovery_type)) continue;
                    // A close's mark, which only a launch reads.
                    if (std.mem.eql(u8, piece.type, closing_type)) continue;
                    // fx sent the request again on its own: the failed call
                    // before it says so in Ctrl+O, even if that send never
                    // settled because fx died.
                    if (std.mem.eql(u8, piece.type, own_resend_type)) {
                        if (try parseOwnResend(pa, try src.pieceData(pa, piece))) |resend| {
                            try builder.noteOwnResend(resend.try_number, resend.cause);
                        } else {
                            debug_trace.logf("session", "event=sessions_v2_own_resend_unreadable session={s} dropped=retry_try", .{src.id});
                        }
                        continue;
                    }
                    // A workspace capture, evidence beside the conversation (D98).
                    if (std.mem.eql(u8, piece.type, workspace_capture_type)) continue;
                    // A model request's recovery status, for reading the log.
                    if (std.mem.eql(u8, piece.type, model_recovery_type)) continue;
                    const ta = turn_arena.allocator();
                    if (std.mem.eql(u8, piece.type, running_type)) {
                        // Kept for the whole turn: copies, not views of the page.
                        const decoded = try decodePiece(ta, .tool_call, try src.pieceData(ta, piece), .alloc_always);
                        // The same depth rule the session builder applies, so a resumed call never holds arguments stringify cannot write.
                        var call = decoded.tool_call;
                        const saved = types.savedArguments(call.arguments_json, call.argument_integrity);
                        call.arguments_json = saved.arguments_json;
                        call.argument_integrity = saved.argument_integrity;
                        try running.append(ta, call);
                        if (copy_prompt and containsId(kept_copy.?.call_ids, call.call_id)) open_kept = true;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, running_assistant_type)) {
                        const value = try decodePiece(ta, .assistant, try src.pieceData(ta, piece), .alloc_always);
                        running_text = value.assistant.text;
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, file_review_type)) {
                        try attachFileReview(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, bridge_call_type)) {
                        try attachBridgeCall(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, cancelled_command_type)) {
                        try noteCancelledCommand(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, cancelled_wait_type)) {
                        try noteCancelledWait(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, subagent_started_type)) {
                        try noteSubagentStarted(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, opened_record_type)) {
                        try noteOpenedRecord(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, tool_display_output_type)) {
                        try noteToolDisplayOutput(src, pa, &builder, piece);
                        continue;
                    }
                    if (std.mem.eql(u8, piece.type, author_type)) {
                        try builder.setUserAuthor(try decodeAuthor(pa, try src.pieceData(pa, piece)));
                        continue;
                    }
                    // A mark for `reportLines`, not part of the conversation.
                    if (std.mem.eql(u8, piece.type, child_report_type)) continue;
                    const kind = pieceKind(piece.type) orelse {
                        debug_trace.logf("session", "event=sessions_v2_unknown_item session={s} type={s} dropped=item", .{ src.id, piece.type });
                        continue;
                    };
                    const data = try src.pieceData(pa, piece);
                    // The builder copies what it keeps, as it does for v1's
                    // reader, so strings may point into the page.
                    if (kind == .user) {
                        const user = try src.withMovedImages(pa, try src.decodeUser(pa, data));
                        var continued_kept = false;
                        if (held) |value| {
                            if (continues and std.mem.eql(u8, value.turn.interrupted.user.text, user.text)) {
                                if (extends) {
                                    // Its pieces are the rest of the held turn: it takes its place at its end.
                                    debug_trace.logf("session", "event=sessions_v2_replay_continued session={s} turn={d} merged=held", .{ src.id, value.number });
                                    continues_held = true;
                                } else {
                                    debug_trace.logf("session", "event=sessions_v2_replay_yielded session={s} turn={d} dropped=yielded_turn reason=continued", .{ src.id, value.number });
                                    continued_kept = value.kept;
                                    dropReplaced(alloc, &replaced);
                                    replaced = value;
                                    held = null;
                                }
                            }
                        }
                        // A turn that begins here began after any skipped
                        // line, so it is a kept one only as a copy of one: a
                        // continuation in the copy format holds its kept held
                        // turn's pieces again, and a fresh copy of a superseded
                        // kept turn its prompt, calls, and replies (`KeptCopy`).
                        open_turn = piece.turn;
                        open_kept = continued_kept;
                        if (kept_copy) |copy| {
                            copy_prompt = std.mem.eql(u8, copy.prompt, user.text);
                            if (!copy_prompt) forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                        }
                        try builder.begin(user);
                        // Its line says when it was sent, for Ctrl+O.
                        builder.user.?.sent_at_ms = std.math.cast(i64, entry.ts_ms) orelse 0;
                        continue;
                    }
                    // A call record only shows in Ctrl+O, so one fx can't
                    // read costs that record, never the session.
                    if (kind == .model_call) {
                        if (try decodeModelCall(pa, data)) |record| {
                            try builder.appendModelCall(record);
                        } else {
                            debug_trace.logf("session", "event=sessions_v2_model_call_unreadable session={s} dropped=call_record", .{src.id});
                        }
                        continue;
                    }
                    switch (try decodePiece(pa, kind, data, .alloc_if_needed)) {
                        // Read above, with its images' blobs.
                        .user => unreachable,
                        // Read above, leaving out one that fails its checks.
                        .model_call => unreachable,
                        .assistant => |value| {
                            running_text = null;
                            try builder.appendAssistant(value);
                            if (copy_prompt and value.provider_replay != null) {
                                const digest = KeptCopy.replyDigest(value.provider_replay.?);
                                if (containsId(kept_copy.?.replies, &digest)) open_kept = true;
                            }
                        },
                        .tool_call => |value| {
                            try builder.appendToolCall(value);
                            try represented.append(ta, try ta.dupe(u8, value.call_id));
                            if (copy_prompt and containsId(kept_copy.?.call_ids, value.call_id)) open_kept = true;
                        },
                        .tool_result => |value| {
                            try builder.appendToolResult(value);
                            try represented.append(ta, try ta.dupe(u8, value.call_id));
                        },
                        .steering => |value| try builder.appendSteering(value.text),
                        .context_note => |value| try builder.appendContextNote(value.text, value.sources),
                        .runtime_context => |value| try builder.setRuntimeContext(value.messages),
                        .turn_effort => |value| try builder.setTurnEffort(value.effort, value.update),
                        .toolbox_menu => |value| try builder.setToolboxMenu(value.text, value.entries_hash),
                        .toolbox_noted => |value| try builder.setToolboxNoted(value),
                        .turn_completed => |value| {
                            dropReplaced(alloc, &replaced);
                            const finished = try presentStoredResults(src, alloc, try builder.finishAssistant(value));
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            // Numbered as its chain's first turn when it continues one (RULES R1.8).
                            try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, finished, lastStarted(entry), !passed_skip or open_kept, .final);
                        },
                        .interrupted => |value| {
                            interrupted_item = true;
                            dropReplaced(alloc, &replaced);
                            const finished = try presentStoredResults(src, alloc, try builder.finishInterrupted(value));
                            forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                            // Numbered as its chain's first turn when it continues one (RULES R1.8).
                            try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, finished, lastStarted(entry), !passed_skip or open_kept, .final);
                        },
                        .context_checkpoint => return error.InvalidConversationFrame,
                    }
                },
                .turn_interrupted => |ended| {
                    if (superseded) {
                        debug_trace.logf("session", "event=sessions_v2_replay_superseded session={s} turn={d} dropped=stale_turn", .{ src.id, ended.turn });
                        // A kept turn's fresh copy follows it; any other
                        // superseded turn leaves nothing a copy keeps.
                        forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                        if (open_kept) kept_copy = try KeptCopy.of(copy_arena.allocator(), &builder, running.items);
                        builder.deinit();
                        builder = session_log.ConversationTurnBuilder.init(alloc);
                        continues_held = false;
                        superseded = false;
                        // The held turn this copy replaced stands again.
                        if (replaced) |value| {
                            replaced = null;
                            if (held == null) {
                                debug_trace.logf("session", "event=sessions_v2_replay_continuation_superseded session={s} turn={d} kept=held_turn", .{ src.id, value.number });
                                held = value;
                            } else types.freeHistoryTurn(alloc, value.turn);
                        }
                        continue;
                    }
                    dropReplaced(alloc, &replaced);
                    if (interrupted_item or builder.isIdle()) continue;
                    var turn = try builder.finishInterrupted(.{ .reason = switch (ended.reason) {
                        .cancel, .closed => .cancelled,
                        .failed, .crash => .failed,
                    } });
                    turn.interrupted.stopped_by_exit = switch (ended.reason) {
                        .crash, .closed => true,
                        .cancel, .failed => false,
                    };
                    const answered = answerRunning(alloc, &turn.interrupted, running.items, represented.items, running_text) catch |err| {
                        types.freeHistoryTurn(alloc, turn);
                        return err;
                    };
                    if (answered > 0) debug_trace.logf("session", "event=sessions_v2_replay_unfinished_tools session={s} turn={d} calls={d}", .{ src.id, ended.turn, answered });
                    var shown = try presentStoredResults(src, alloc, turn);
                    forgetKeptCopy(&kept_copy, &copy_prompt, &copy_arena);
                    // A turn that a yield, a crash, or a closed window stopped
                    // waits for the next turn, which may continue it: one that
                    // continues it repeats its pieces. If none does, it shows as
                    // it ended (`tests/tla/session/TurnStream.tla` Continue).
                    const stopped = ended.reason == .closed or ended.reason == .crash;
                    if (stopped) shown.interrupted.yielded = yield_item;
                    // Numbered, or held, under its chain's first turn number when it continues one (RULES R1.8).
                    try endStayingTurn(alloc, sink, &held, &waiting, &continues_held, shown, ended.turn, !passed_skip or open_kept, if (stopped) .{ .held = ended.turn } else .final);
                },
                .compacted => |line| {
                    // A compaction inside a continuation leaves it going: its
                    // pieces after the line join its held turn at its end. A
                    // compaction read while a stopped turn waits for its
                    // continuation, or while that continuation runs, waits with
                    // it: a later continuation still joins the stopped turn, and
                    // one fx gives up leaves the stopped turn before the summary.
                    if (waiting.waits() or held != null or replaced != null) {
                        try waiting.add(line.data);
                    } else try sink.summary(line.data);
                },
                // A cancel mark decides nothing here: the turn's own end, or
                // the reopen's, follows it (D108).
                .session_created, .turn_committed, .set, .child_spawned, .child_finished, .snapshot, .closed, .input_accepted, .input_delivered, .input_withdrawn, .turn_cancelling => {},
            }
        }
        // Only a replay that reads past the last good line loses lines: one
        // that ends at a compaction first never reaches the damage.
        if (page.damaged) {
            debug_trace.logf("session", "event=sessions_v2_replay_damaged session={s} dropped=lines_after_damage", .{src.id});
            if (sink.damaged) |flag| flag.* = true;
        }
        from = .{ .at = page.next orelse break };
    }
    abandonContinuation(alloc, src.id, "end_of_log", &builder, &continues_held);
    try releaseHeld(sink, &held, &waiting);
    if (!builder.isIdle()) debug_trace.logf("session", "event=sessions_v2_replay_open_turn session={s} dropped=unfinished_pieces", .{src.id});
}

/// `turn` with each stored result shown as v1 showed it: one the model saw
/// cut keeps its preview, wrapped with its handle and stored size so the
/// model knows where the rest is; one it saw whole gets its whole body back
/// from its blob, or a note that the body is unavailable. A converted
/// session's result under its old name is left as saved when no open
/// session can name its blob. Takes `turn`, freeing it on failure.
fn presentStoredResults(src: Source, alloc: Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
    var shown = turn;
    errdefer types.freeHistoryTurn(alloc, shown);
    const execution = switch (shown) {
        .assistant => |*entry| &entry.execution,
        .interrupted => |*entry| &entry.execution,
        .compacted_summary => return shown,
    };
    for (execution.tool_steps) |*step| for (step.tool_results) |*result| {
        const handle = result.output_handle orelse continue;
        if (!result.truncated and result.output.len == result.stored_output_bytes) continue;
        const body = if (result.truncated)
            try result_store.formatStoredResultOutput(alloc, handle, result.preview orelse "", result.stored_output_bytes)
        else
            (storedBody(src, alloc, handle, result.stored_output_bytes) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    debug_trace.logf("session", "event=context_result_unavailable session={s} handle={s} err={s}; marking content unavailable", .{ src.id, handle, @errorName(err) });
                    result.truncated = true;
                    break :blk try alloc.dupe(u8, "Saved tool-result content is unavailable. The complete output could not be restored.");
                },
            }) orelse continue;
        alloc.free(result.output);
        result.output = body;
    };
    return shown;
}

/// A stored result's whole body, from the blob its handle names, or the
/// blob a converted session's map names for its old handle (D47). Null for
/// an old handle when no open session holds that map.
fn storedBody(src: Source, alloc: Allocator, handle: []const u8, len: usize) !?[]u8 {
    const hash: [artifact_digest.blob_hex_bytes]u8 = if (artifact_digest.blobHash(handle)) |named|
        named[0..artifact_digest.blob_hex_bytes].*
    else if (src.host) |host|
        try BlobHost.resolve(host, .tool_results, handle)
    else
        return null;
    const bytes = try src.store.manager.getBlob(alloc, src.id, &hash);
    if (bytes.len != len) {
        alloc.free(bytes);
        return error.StoredSizeMismatch;
    }
    return bytes;
}

/// Which of the two calls of `Session.streamedPrefix` a decision came from.
const StreamPhase = enum { stream, commit };

fn countResults(events: []const Event) usize {
    var count: usize = 0;
    for (events) |event| count += @intFromBool(event == .tool_result);
    return count;
}

/// How many of the open turn's pieces `samePiece` had to parse because the
/// rebuild changed their bytes, or null when one of them no longer stands.
/// A rebuild keeps each tool result's stamp, so this is 0 unless some path
/// lost it (`tests/tla/session/TurnStream.tla` NoReparseOfStamped).
fn reparsedPrefix(alloc: Allocator, streamed: []const []const u8, encoded: []const []const u8) ?usize {
    if (streamed.len > encoded.len) return null;
    var reparsed: usize = 0;
    for (streamed, encoded[0..streamed.len]) |held, bytes| {
        if (std.mem.eql(u8, held, bytes)) continue;
        if (!samePiece(alloc, held, bytes)) return null;
        reparsed += 1;
    }
    return reparsed;
}

/// Whether a streamed piece is the final one. A rebuild keeps each tool
/// result's `created_at_ms`, so the bytes match; a result whose message
/// carries no stamp is stamped again when rebuilt, so that field alone may
/// differ, and the streamed, earlier stamp stands.
fn samePiece(alloc: Allocator, streamed: []const u8, final: []const u8) bool {
    if (std.mem.eql(u8, streamed, final)) return true;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const x = withoutCreatedAt(a, streamed) catch return false;
    const y = withoutCreatedAt(a, final) catch return false;
    return std.mem.eql(u8, x, y);
}

fn withoutCreatedAt(a: Allocator, bytes: []const u8) ![]u8 {
    var value = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    if (value != .object) return error.NotAnObject;
    if (!value.object.swapRemove("created_at_ms")) return error.NoCreatedAt;
    return jsonValue(a, value);
}

/// Gives each call that was saved as running but that `represented` does not
/// name a failed result saying it may have partly run (D28), as one more
/// step of `turn`, so every call keeps its result. That step keeps `text`,
/// the text of the message that issued them (D51). Returns how many.
fn answerRunning(
    alloc: Allocator,
    turn: *types.InterruptedHistoryTurn,
    running: []const session_event.ConversationToolCall,
    represented: []const []const u8,
    text: ?[]const u8,
) !usize {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: std.ArrayList(types.ToolCall) = .empty;
    var results: std.ArrayList(types.PersistedToolResult) = .empty;
    for (running) |call| {
        if (containsId(represented, call.call_id)) continue;
        try calls.append(a, historyToolCall(call));
        try results.append(a, session_codec.answeredResult(call.call_id, call.tool_name, null));
    }
    if (calls.items.len == 0) return 0;
    const owned_calls = try types.dupeToolCallSlice(alloc, calls.items);
    errdefer types.freeToolCallSlice(alloc, owned_calls);
    const owned_results = try types.dupePersistedToolResults(alloc, results.items);
    errdefer types.freePersistedToolResults(alloc, owned_results);
    const owned_text = if (text) |value| try alloc.dupe(u8, value) else null;
    errdefer if (owned_text) |value| alloc.free(value);
    const old = turn.execution.tool_steps;
    const steps = try alloc.alloc(types.ToolExecutionStep, old.len + 1);
    @memcpy(steps[0..old.len], old);
    steps[old.len] = .{ .assistant = owned_text, .tool_calls = owned_calls, .tool_results = owned_results };
    if (old.len > 0) alloc.free(old);
    turn.execution.tool_steps = steps;
    return calls.items.len;
}

fn containsId(ids: []const []const u8, id: []const u8) bool {
    for (ids) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    return false;
}

fn conversationToolCall(call: types.ToolCall) session_event.ConversationToolCall {
    return .{
        .call_id = call.id,
        .tool_name = call.name,
        .arguments_json = call.arguments_json,
        .argument_integrity = call.argument_integrity,
        .provisional_id = call.provisional_id,
        .provider_result = call.provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

fn historyToolCall(call: session_event.ConversationToolCall) types.ToolCall {
    return .{
        .id = call.call_id,
        .name = call.tool_name,
        .arguments_json = call.arguments_json,
        .argument_integrity = call.argument_integrity,
        .provisional_id = call.provisional_id,
        .provider_result = call.provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

// ---------------------------------------------------------------------------
// Listing

const list_page_size: usize = 256;

const NoFirstListing = struct {
    pub fn v2Listed(_: NoFirstListing, _: []const session_store.SessionSummary) void {}
};

/// As `listSummaries`, and first tells `first` (its `v2Listed`) v2's
/// sessions alone, newest first, from one read of the index, before v1's
/// folders are read, which takes longer with many of them. The slice is
/// borrowed for the call.
pub fn listSummariesWith(
    store: *Store,
    alloc: Allocator,
    active_id: ?[]const u8,
    cancel: *const std.atomic.Value(bool),
    first: anytype,
) !std.ArrayList(session_store.SessionSummary) {
    var list: std.ArrayList(session_store.SessionSummary) = .empty;
    errdefer {
        for (list.items) |*summary| summary.deinit(alloc);
        list.deinit(alloc);
    }
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    if (cancel.load(.acquire)) return error.Cancelled;
    {
        // One read of the index, not one per page of it (D62).
        var page = try store.manager.list(alloc, .all, null, std.math.maxInt(usize));
        defer page.deinit();
        try list.ensureTotalCapacity(alloc, page.items.len);
        for (page.items) |item| {
            if (item.role != .root) continue;
            if (active_id) |active| if (std.mem.eql(u8, active, item.id)) continue;
            list.appendAssumeCapacity(try summaryOf(alloc, scratch.allocator(), item));
        }
    }
    session_summary_codec.sortSummariesNewestFirst(list.items);
    first.v2Listed(list.items);
    // And v1's roots not converted yet (D59), which v2 wins on an id.
    if (cancel.load(.acquire)) return error.Cancelled;
    var v1_roots = try v1_conversion.listRoots(alloc, store.home, active_id, cancel);
    defer v1_roots.deinit(alloc);
    var held: collections.StringArrayMap(void) = .empty;
    try held.ensureTotalCapacity(scratch.allocator(), list.items.len);
    for (list.items) |summary| held.putAssumeCapacity(summary.id, {});
    try list.ensureUnusedCapacity(alloc, v1_roots.summaries.items.len);
    var kept: usize = 0;
    for (v1_roots.summaries.items) |summary| {
        if (held.contains(summary.id)) {
            v1_roots.summaries.items[kept] = summary;
            kept += 1;
        } else list.appendAssumeCapacity(summary);
    }
    v1_roots.summaries.shrinkRetainingCapacity(kept);
    // Newest first across both, as `listPage` orders them (D61).
    session_summary_codec.sortSummariesNewestFirst(list.items);
    return list;
}

fn summaryOf(alloc: Allocator, scratch: Allocator, item: sm.Summary) !session_store.SessionSummary {
    const id = try alloc.dupe(u8, item.id);
    errdefer alloc.free(id);
    const workspace = try alloc.dupe(u8, item.workspace);
    errdefer alloc.free(workspace);
    const origin = try alloc.dupe(u8, item.workspace);
    errdefer alloc.free(origin);
    const title: ?[]u8 = if (item.title) |raw|
        try alloc.dupe(u8, try decodeSavedText(scratch, raw))
    else
        null;
    errdefer if (title) |value| alloc.free(value);
    return .{
        .id = id,
        .workspace_root = workspace,
        .origin_workspace_root = origin,
        .title = title,
        .display_metadata_present = title != null,
        .created_at_ms = std.math.cast(i64, item.created_ms) orelse 0,
        .updated_at_ms = std.math.cast(i64, item.updated_ms) orelse 0,
        .conversation_language = if (item.language) |raw| try decodeLanguage(scratch, raw) else types.ConversationLanguage.default(),
        .history_len = @max(item.turns, 1),
    };
}

/// v1's error names for a failed resume, so every host reports the same
/// error whichever backend is on.
/// Whether a failed write may still have reached the log: after any I/O
/// fault, whatever its cause, durability is unknown (D29). A compaction
/// reports such a write as `SessionPersistenceUncertain`
/// (`Session.commitCompaction`).
pub fn writeMayHaveLanded(err: anyerror) bool {
    if (err == error.SessionPersistenceUncertain) return true;
    inline for (comptime @typeInfo(sm.IoFault).error_set.error_names.?) |fault_name| {
        if (err == @field(sm.IoFault, fault_name)) return true;
    }
    return false;
}

const ResumeError = error{ SessionNotFound, NoSavedSessions, NoRememberedSession, SessionBusy, InvalidSessionFormat, UnsupportedSessionFormat, OneOffSessionNotResumable } || sm.OpenError;

fn resumeError(err: sm.OpenError, target: Target) ResumeError {
    return switch (err) {
        error.NotFound => switch (target) {
            .id => error.SessionNotFound,
            .last => error.NoSavedSessions,
            .last_opened => error.NoRememberedSession,
        },
        // A child is resumed only through its parent, and fx says so, as v1
        // did (D71).
        error.ChildSession => error.OneOffSessionNotResumable,
        error.Busy => error.SessionBusy,
        error.Corrupt => error.InvalidSessionFormat,
        error.UnsupportedVersion => error.UnsupportedSessionFormat,
        else => err,
    };
}

/// Item type of a turn closed because its streamed pieces did not match
/// the final turn; resume drops that turn.
const superseded_type = "superseded";
/// The last item of a turn that stopped between steps for an upgrade's
/// restart: the next launch continues it as the same turn
/// (`tests/tla/recovery/Resume.tla` Relaunch).
const yielded_type = "turn_yielded";
/// The first item of the turn that continues a yielded one; replay then
/// drops the yielded turn, whose pieces this turn repeats.
const continued_type = "turn_continued";
/// The item types that mark a turn as continuing an earlier one. The list
/// counts the earlier turn and not this one, so a turn a crash cut off and
/// fx sent again counts once (D111).
const continuation_item_types = [_][]const u8{continued_type};
const continued_extends_data = "{\"extends\":true}";
/// The mark the closer writes into an open turn when fx is closed (`closeOpenTurns`).
/// A launch reads it as a close, not a death (`interruptedRequest`).
const closing_type = "turn_closing";

/// Holds the calling thread when the close refused its end of a turn
/// (`Session.admit`), until the closer ends fx: whatever it would do
/// next, such as close its session, answer its client, or print the error,
/// would say the turn ended, which the close left open
/// (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose). Call it once
/// the session's locks are free, so the close can still mark the session.
/// Outside a close, as in a test that marks a session itself, it returns at
/// once. Returns `result`.
fn holdIfRefused(result: anytype) @TypeOf(result) {
    if (result) |_| {} else |err| {
        if (err == error.TurnEndHeld) close_latch.holdWhileClosing("turn_end");
    }
    return result;
}

/// Whether `events` end a turn that did not complete: a cancel or a failure,
/// and every supersede and drop, which close the turn `failed`. A completed
/// turn ends `turn_committed`, which a close never holds back.
fn endsTurnUnfinished(events: []const sm.Event) bool {
    for (events) |event| if (event == .turn_interrupted) return true;
    return false;
}

/// Whether a turn ends in the yield marker. Feed its log entries newest
/// first: the newest item decides, except a model-recovery status or the mark
/// a close writes into an open turn (`closing_type`), which say nothing of how
/// the turn ended. A turn with no such item did not yield.
const YieldScan = struct {
    verdict: ?bool = null,

    fn item(self: *YieldScan, item_type: []const u8) void {
        if (self.verdict != null) return;
        if (std.mem.eql(u8, item_type, model_recovery_type) or std.mem.eql(u8, item_type, closing_type)) return;
        self.verdict = std.mem.eql(u8, item_type, yielded_type);
    }

    fn done(self: YieldScan) bool {
        return self.verdict != null;
    }

    fn yielded(self: YieldScan) bool {
        return self.verdict orelse false;
    }
};

/// `execution` without its display-only records: the model and bridge calls, which a continuation's rebuild never carries and the yielded turn keeps in its own log turn.
fn withoutDisplayRecords(execution: types.ExecutionMemory) types.ExecutionMemory {
    var copy = execution;
    copy.model_calls = &.{};
    copy.bridge_calls = &.{};
    return copy;
}

fn freePieceIdentities(alloc: Allocator, identities: []const PieceIdentity) void {
    for (identities) |identity| if (identity.call_id) |call_id| alloc.free(call_id);
}

fn pieceIdentity(alloc: Allocator, event: Event) !PieceIdentity {
    return switch (event) {
        .tool_call => |call| .{ .kind = .tool_call, .call_id = try alloc.dupe(u8, call.call_id) },
        .tool_result => |result| .{ .kind = .tool_result, .call_id = try alloc.dupe(u8, result.call_id) },
        else => .{ .kind = std.meta.activeTag(event) },
    };
}

/// Whether `events` are the pieces `base` names, one for one.
fn samePieces(events: []const Event, base: []const PieceIdentity) bool {
    for (events, base) |event, identity| {
        if (std.meta.activeTag(event) != identity.kind) return false;
        const call_id: ?[]const u8 = switch (event) {
            .tool_call => |call| call.call_id,
            .tool_result => |result| result.call_id,
            else => null,
        };
        if ((call_id == null) != (identity.call_id == null)) return false;
        if (call_id) |got| if (!std.mem.eql(u8, got, identity.call_id.?)) return false;
    }
    return true;
}

const SkippedPieces = struct {
    events: []const Event,
    encoded: []const []u8,
};

/// `events` and `encoded` without the `skip` pieces after the user piece,
/// which the log already holds (`continuedSkip`). Arena-owned.
fn withoutSkipped(a: Allocator, events: []const Event, encoded: []const []u8, skip: usize) !SkippedPieces {
    if (skip == 0) return .{ .events = events, .encoded = encoded };
    const kept_events = try a.alloc(Event, events.len - skip);
    const kept_encoded = try a.alloc([]u8, events.len - skip);
    kept_events[0] = events[0];
    kept_encoded[0] = encoded[0];
    @memcpy(kept_events[1..], events[1 + skip ..]);
    @memcpy(kept_encoded[1..], encoded[1 + skip ..]);
    return .{ .events = kept_events, .encoded = kept_encoded };
}
/// A tool call saved before it runs (D28); its data is a `tool_call` piece.
/// The item after a turn's user piece when someone other than the user
/// wrote that message, such as a subagent's report that woke its parent.
/// Older fx drops it as an unknown item and reads the turn as before.
const author_type = "author";

/// The item after a piece that carries a subagent's report into this
/// session's history, `{"child":…,"work_id":…}`: the opening message of a
/// turn the report started, or the steering a boundary took. It marks the
/// report taken (`reportLines`). Older fx drops it as an unknown item.
const child_report_type = "child_report";

const ChildReportData = struct { child: []const u8, work_id: []const u8 };

/// The subagent and work a `child_report` item's data names, or null when
/// it cannot be read. A newer fx's extra fields are ignored. Strings are in
/// `a`.
fn decodeChildReport(a: Allocator, data: []const u8) Allocator.Error!?ChildReportData {
    return json_decode.text_only.parseFromSliceLeaky(ChildReportData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// The `child_report` item's data for `event`, or null when the piece
/// carries no subagent report.
fn takenReportData(a: Allocator, event: Event, author: types.MessageAuthor) !?[]u8 {
    const text = switch (event) {
        .user => |user| if (author == .child) user.text else return null,
        .steering => |steering| steering.text,
        else => return null,
    };
    const sender = (try agent_frame.reportSender(a, text)) orelse return null;
    defer sender.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(ChildReportData{ .child = sender.value.child_id, .work_id = sender.value.work_id }, .{}, &out.writer);
    return out.written();
}

/// The `author` item's data: `{"by":"child"}`.
fn encodeAuthor(a: Allocator, author: types.MessageAuthor) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try text_utils.writeJsonCompact(.{ .by = author }, &out.writer);
    return out.written();
}

/// Who an `author` item names. Anything other than a readable `user` is
/// read as a subagent's, so no item a reader cannot read ever counts as the
/// user's words.
fn decodeAuthor(a: Allocator, data: []const u8) Allocator.Error!types.MessageAuthor {
    const Wire = struct { by: []const u8 };
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .child,
    };
    if (std.mem.eql(u8, wire.by, "user")) return .user;
    if (std.mem.eql(u8, wire.by, "parent")) return .parent;
    return .child;
}

/// Who wrote the message that opened `turn`.
fn openingAuthor(turn: types.HistoryTurn) types.MessageAuthor {
    return switch (turn) {
        .assistant => |entry| entry.user.author,
        .interrupted => |entry| entry.user.author,
        .compacted_summary => .user,
    };
}

/// fx's view of `turn`: after a compaction inside it, only the part after
/// the cut.
fn executionOf(turn: types.HistoryTurn) types.ExecutionMemory {
    return switch (turn) {
        .assistant => |entry| entry.execution,
        .interrupted => |entry| entry.execution,
        .compacted_summary => .{},
    };
}

/// The whole turn the log saves, when a compaction inside `turn` cut
/// steps out of fx's view (`types.savedHistoryTurn`); null otherwise.
fn savedExecutionOf(turn: types.HistoryTurn) ?types.ExecutionMemory {
    return switch (turn) {
        .assistant => |entry| entry.saved_execution,
        .interrupted => |entry| entry.saved_execution,
        .compacted_summary => null,
    };
}

const running_type = "tool_running";
/// The text of the message whose calls are running (D51).
const running_assistant_type = "assistant_running";
/// The recovery module's record for the turn's model request in flight,
/// `{"record":"<64 hex digits>"}`, or `{"record":null}` once the request's
/// response is complete. A launch that finds a turn a crash ended reads
/// the newest one (`interruptedRequest`). Older builds drop the piece as an
/// unknown item.
const recovery_type = "recovery";
/// A model request's recovery status, as `fx ask --json` reports it
/// (`types.RouteRecoveryStatus.Report`), saved when the status's kind or
/// attempt changes and for its outcome, so the log shows when a request
/// failed, why, how long fx waited, and how it ended. No reader of the
/// conversation reads it. Older builds drop the piece as an unknown item.
const model_recovery_type = "model_recovery";

/// `{"try":N,"cause":"Gateway error"}`: the send the write goes before is
/// try N, which the recovery module made on its own after the failure the
/// status line named so. It follows that write's `recovery` item, so a
/// resume names the failed call before it `<cause> · retrying (try N)` even
/// when fx died before the send settled. `cause` is left out when the
/// status line named none, and fx before it wrote none. Older builds drop
/// the piece as an unknown item.
const own_resend_type = "own_resend";

/// What an `own_resend` item says. `cause` is in the arena it was read
/// into, and null when the item has none fx may show.
const OwnResendItem = struct {
    try_number: u32,
    cause: ?[]const u8 = null,
};

/// An `own_resend` item's data for `resend`. Owned by `a`.
fn ownResendData(a: Allocator, resend: types.OwnResend) ![]u8 {
    const Wire = struct { @"try": u16, cause: ?[]const u8 = null };
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(Wire{ .@"try" = resend.try_number, .cause = resend.recordCause() }, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

/// An `own_resend` item, or null for one fx cannot read or one that names
/// no try after the first. A cause that is not text a call record may show
/// (`types.validModelCallText`) is left out, and the try still counts. A
/// newer fx's extra fields are ignored. Only running out of memory is an
/// error.
fn parseOwnResend(arena: Allocator, data: []const u8) Allocator.Error!?OwnResendItem {
    const Wire = struct { @"try": u32, cause: ?std.json.Value = null };
    const parsed = json_decode.parseFromSliceLeaky(Wire, arena, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed.@"try" <= 1) return null;
    var item: OwnResendItem = .{ .try_number = parsed.@"try" };
    if (parsed.cause) |cause| switch (cause) {
        .string => |text| if (types.validModelCallText(text)) {
            item.cause = text;
        },
        else => {},
    };
    return item;
}
/// A `recovery` item's data for a saved record, in the form
/// `parseRecoveryRecord` reads. Owned by `a`.
fn recoveryRecordData(a: Allocator, record: [32]u8) ![]u8 {
    return a.print("{{\"record\":\"{x}\"}}", .{&record});
}

/// The bytes of a `recovery` piece's record; null for a cleared one or one
/// that does not parse, which the recovery module treats as no record.
fn parseRecoveryRecord(data: []const u8) ?[32]u8 {
    const prefix = "{\"record\":\"";
    if (!std.mem.startsWith(u8, data, prefix)) return null;
    const rest = data[prefix.len..];
    if (rest.len != 64 + 2 or !std.mem.eql(u8, rest[64..], "\"}")) return null;
    var record: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&record, rest[0..64]) catch return null;
    return record;
}

/// One repository's workspace capture at a turn's start or end (D98): fx's
/// own JSON object, which no reader of the conversation reads. Older
/// builds drop the piece as an unknown item.
const workspace_capture_type = "workspace_capture";

fn capturePiece(data: []const u8) sm.Piece {
    return .{ .type = workspace_capture_type, .data = data };
}

/// A payload the log can take as one inline item: a JSON object with no
/// space around it, which the manager refuses, and no line break, which
/// would split its line.
fn checkWorkspaceCapture(alloc: Allocator, payload: []const u8) error{ OutOfMemory, InvalidWorkspaceCapture, WorkspaceCaptureTooLarge }!void {
    if (payload.len > max_workspace_capture_bytes) return error.WorkspaceCaptureTooLarge;
    if (payload.len < 2 or payload[0] != '{' or payload[payload.len - 1] != '}') return error.InvalidWorkspaceCapture;
    if (std.mem.findAny(u8, payload, "\r\n") != null) return error.InvalidWorkspaceCapture;
    if (!try std.json.validate(alloc, payload)) return error.InvalidWorkspaceCapture;
}

/// A call a command made through `fx mcp call`, saved in the open turn as it
/// ends, while the shell call that follows its command still runs. Its data is a
/// `types.BridgeCallRecord`: the shell call's id, the request id, the tool's
/// name, and how the call ended, never its arguments or its result. Replay
/// gives it to the turn, and a resume shows its row in its shell call's
/// group (D99). Older fx drops it as an unknown item.
const bridge_call_type = "mcp_bridge_call";

/// The `mcp_bridge_call` item data for `record`, owned by `a`.
fn encodeBridgeCall(a: Allocator, record: types.BridgeCallRecord) ![]u8 {
    if (!types.validBridgeCallRecord(record)) return error.InvalidBridgeCall;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try text_utils.writeJsonCompact(record, &out.writer);
    return try out.toOwnedSlice();
}

/// A bridge call's record from the log, or null when it can't be parsed or
/// fails its checks, as a newer fx's outcome would. A newer fx's extra
/// fields are ignored. Strings are in `arena`.
fn decodeBridgeCall(arena: Allocator, data: []const u8) Allocator.Error!?types.BridgeCallRecord {
    const record = json_decode.text_only.parseFromSliceLeaky(types.BridgeCallRecord, arena, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return if (types.validBridgeCallRecord(record)) record else null;
}

/// Gives the turn the record an `mcp_bridge_call` item holds. One that can't
/// be read is logged and left out: it only draws a row, so it never fails
/// the session.
fn attachBridgeCall(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_bridge_call_unreadable session={s} err={s} dropped=bridge_call_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const record = (try decodeBridgeCall(a, data)) orelse {
        debug_trace.logf("session", "event=sessions_v2_bridge_call_invalid session={s} dropped=bridge_call_row", .{src.id});
        return;
    };
    try builder.appendBridgeCall(record);
}

/// The item right before an `interruption` piece when the turn cancelled a
/// command that saved no output, `{"call_id":…}`: the piece names neither a
/// command replay nor an artifact, so only this says the command ran, and a
/// resume shows its row (D100). Older fx versions reject an unknown field in
/// the piece but skip an unknown item, so they read the turn as before.
const cancelled_command_type = "cancelled_command";

const CancelledCommandData = struct { call_id: []const u8 };

/// The `cancelled_command` item data for `event`, or null when it needs
/// none. The data is owned by `a`.
fn encodeCancelledCommand(a: Allocator, event: Event) !?[]u8 {
    const interruption = switch (event) {
        .interrupted => |value| value,
        else => return null,
    };
    const call_id = interruption.cancelled_command_call_id orelse return null;
    if (call_id.len == 0 or call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(CancelledCommandData{ .call_id = call_id }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Gives the turn the cancelled command a `cancelled_command` item names.
/// One that can't be read is logged and left out, and the turn reads as it
/// did before the item existed.
fn noteCancelledCommand(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_cancelled_command_unreadable session={s} err={s} dropped=cancelled_command_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const call_id = (try decodeCancelledCommand(a, data)) orelse {
        debug_trace.logf("session", "event=sessions_v2_cancelled_command_invalid session={s} dropped=cancelled_command_row", .{src.id});
        return;
    };
    try builder.noteCancelledCommand(call_id);
}

/// The call id a `cancelled_command` item's data names, or null when the
/// data isn't one. Fields a newer fx adds are ignored.
fn decodeCancelledCommand(a: Allocator, data: []const u8) Allocator.Error!?[]const u8 {
    const value = json_decode.text_only.parseFromSliceLeaky(CancelledCommandData, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    return value.call_id;
}

/// The item right before an `interruption` piece when the turn cancelled a
/// `subagent` wait while it waited, `{"call_id":…,"subagents":"lander"}`:
/// the wait has no result, so only this keeps its row on resume and names
/// the subagents its row named (D102). `subagents` is absent when the host
/// named none. Older fx versions skip the unknown item and read the turn as
/// before.
const cancelled_wait_type = "cancelled_wait";

const CancelledWaitData = struct { call_id: []const u8, subagents: ?[]const u8 = null };

/// The most bytes of names a `cancelled_wait` item keeps.
const max_cancelled_wait_names_bytes = 1024;

/// Whether `names` may be saved and shown on a wait's row: short, valid
/// UTF-8, and free of control characters.
fn validCancelledWaitNames(names: []const u8) bool {
    if (names.len == 0 or names.len > max_cancelled_wait_names_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(names)) return false;
    for (names) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    return true;
}

/// The `cancelled_wait` item data for `event`, or null when it needs none.
/// Names that can't be shown are left out, and the row names no one. The
/// data is owned by `a`.
fn encodeCancelledWait(a: Allocator, event: Event) !?[]u8 {
    const interruption = switch (event) {
        .interrupted => |value| value,
        else => return null,
    };
    const call_id = interruption.cancelled_wait_call_id orelse return null;
    if (call_id.len == 0 or call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var names = interruption.cancelled_wait_subagents;
    if (names) |text| if (!validCancelledWaitNames(text)) {
        debug_trace.logf("session", "event=sessions_v2_cancelled_wait_names_invalid bytes={d} dropped=cancelled_wait_names", .{text.len});
        names = null;
    };
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(CancelledWaitData{ .call_id = call_id, .subagents = names }, .{ .emit_null_optional_fields = false }, &out.writer);
    return try out.toOwnedSlice();
}

/// Gives the turn the cancelled wait a `cancelled_wait` item names. One that
/// can't be read is logged and left out, and the turn reads as it did before
/// the item existed.
fn noteCancelledWait(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_cancelled_wait_unreadable session={s} err={s} dropped=cancelled_wait_row", .{ src.id, @errorName(err) });
            return;
        },
    };
    const wait = try decodeCancelledWait(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_cancelled_wait_invalid session={s} dropped=cancelled_wait_row", .{src.id});
        return;
    };
    try builder.noteCancelledWait(wait.call_id, wait.subagents);
}

/// What a `cancelled_wait` item's data names, or null when the data isn't
/// one. Fields a newer fx adds are ignored. The strings are in `a`.
fn decodeCancelledWait(a: Allocator, data: []const u8) error{OutOfMemory}!?CancelledWaitData {
    const value = json_decode.text_only.parseFromSliceLeaky(CancelledWaitData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    if (value.subagents) |names| if (!validCancelledWaitNames(names)) return null;
    return value;
}

/// The item right after the `tool_result` of a `subagent` message that made a
/// new subagent, `{"call_id":…}`, so a resume reads its row as "Started" and
/// not "Messaged" (D101). The result piece keeps its bytes: older fx versions
/// reject an unknown field in a piece but skip an unknown item.
const subagent_started_type = "subagent_started";

const SubagentStartedData = struct { call_id: []const u8 };

/// The `subagent_started` item data for `event`, or null when it needs none.
/// The data is owned by `a`.
fn encodeSubagentStarted(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    if (!result.subagent_started) return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(SubagentStartedData{ .call_id = result.call_id }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Marks the turn's result a `subagent_started` item names. One that can't be
/// read, or names no subagent result of the turn, is logged and left out, and
/// the row reads "Messaged" as before the item existed.
fn noteSubagentStarted(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_subagent_started_unreadable session={s} err={s} dropped=subagent_started", .{ src.id, @errorName(err) });
            return;
        },
    };
    const call_id = try decodeSubagentStarted(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_subagent_started_invalid session={s} dropped=subagent_started", .{src.id});
        return;
    };
    if (!builder.markSubagentStarted(call_id)) {
        debug_trace.logf("session", "event=sessions_v2_subagent_started_unmatched session={s} dropped=subagent_started", .{src.id});
    }
}

/// The call id a `subagent_started` item's data names, or null when the data
/// isn't one. Fields a newer fx adds are ignored. The id is in `a`.
fn decodeSubagentStarted(a: Allocator, data: []const u8) error{OutOfMemory}!?[]const u8 {
    const value = json_decode.text_only.parseFromSliceLeaky(SubagentStartedData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    return value.call_id;
}

/// The item right after the `tool_result` of a `read_tool_result` call that
/// reopened a saved tool call, `{"call_id":…,"kind":"read","target":…}`, so a
/// resume names the saved call as the live row did (D105). The result piece
/// keeps its bytes: older fx versions reject an unknown field in a piece but
/// skip an unknown item.
const opened_record_type = "opened_record";

const OpenedRecordData = struct { call_id: []const u8, kind: []const u8, target: []const u8 };

/// The `opened_record` item data for `event`, or null when it needs none.
/// The data is owned by `a`.
fn encodeOpenedRecord(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const record = result.opened_record orelse return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(OpenedRecordData{ .call_id = result.call_id, .kind = @tagName(record.kind), .target = record.target }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// Gives the turn's result an `opened_record` item names what its saved call
/// did. One that can't be read, or names no `read_tool_result` result of the
/// turn, is logged and left out, and the row names no saved call.
fn noteOpenedRecord(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_opened_record_unreadable session={s} err={s} dropped=opened_record", .{ src.id, @errorName(err) });
            return;
        },
    };
    const value = try decodeOpenedRecord(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_opened_record_invalid session={s} dropped=opened_record", .{src.id});
        return;
    };
    if (!try builder.attachOpenedRecord(value.call_id, value.record)) {
        debug_trace.logf("session", "event=sessions_v2_opened_record_unmatched session={s} dropped=opened_record", .{src.id});
    }
}

/// The call and saved call an `opened_record` item's data names, or null
/// when the data isn't one, such as a kind a newer fx added. Fields a newer
/// fx adds are ignored. The strings are in `a`.
fn decodeOpenedRecord(a: Allocator, data: []const u8) error{OutOfMemory}!?struct { call_id: []const u8, record: types.OpenedRecord } {
    const value = json_decode.text_only.parseFromSliceLeaky(OpenedRecordData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    const kind = std.meta.stringToEnum(types.OpenedRecord.Kind, value.kind) orelse return null;
    if (!types.OpenedRecord.validTarget(value.target)) return null;
    return .{ .call_id = value.call_id, .record = .{ .kind = kind, .target = value.target } };
}

/// The plain human-facing output of a failed tool call when it differs from
/// the scalar-encoded model `output`, saved right after its `tool_result` item
/// rather than inside it. Older fx versions reject unknown fields in a piece
/// but skip unknown item types.
const tool_display_output_type = "tool_display_output";

const ToolDisplayOutputData = struct { call_id: []const u8, display_output: []const u8 };

fn encodeToolDisplayOutput(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const display = result.display_output orelse return null;
    if (result.status != .failure or display.len == 0) return null;
    if (display.len > session_event.max_conversation_text_bytes or !std.unicode.utf8ValidateSlice(display)) return null;
    if (result.preview) |preview| if (std.mem.eql(u8, display, preview)) return null;
    if (result.call_id.len == 0 or result.call_id.len > session_event.max_conversation_identity_bytes) return error.InvalidConversationFrame;
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(ToolDisplayOutputData{ .call_id = result.call_id, .display_output = display }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

fn noteToolDisplayOutput(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_tool_display_output_unreadable session={s} err={s} dropped=tool_display_output", .{ src.id, @errorName(err) });
            return;
        },
    };
    const value = try decodeToolDisplayOutput(a, data) orelse {
        debug_trace.logf("session", "event=sessions_v2_tool_display_output_invalid session={s} dropped=tool_display_output", .{src.id});
        return;
    };
    if (!try builder.attachDisplayOutput(value.call_id, value.display_output)) {
        debug_trace.logf("session", "event=sessions_v2_tool_display_output_unmatched session={s} dropped=tool_display_output", .{src.id});
    }
}

fn decodeToolDisplayOutput(a: Allocator, data: []const u8) error{OutOfMemory}!?ToolDisplayOutputData {
    const value = json_decode.text_only.parseFromSliceLeaky(ToolDisplayOutputData, a, data, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value.call_id.len == 0 or value.call_id.len > session_event.max_conversation_identity_bytes) return null;
    if (value.display_output.len == 0 or value.display_output.len > session_event.max_conversation_text_bytes) return null;
    if (!std.unicode.utf8ValidateSlice(value.display_output)) return null;
    return value;
}

/// An edit's full-diff rows, saved right after its `tool_result` item rather
/// than inside it. Older fx versions reject unknown fields in a piece but
/// skip unknown item types, so they still read the result and show the
/// edit's preview; its data is a `FileReview`.
const file_review_type = "file_review";

const FileReview = struct {
    call_id: []const u8,
    lifecycle_id: types.ToolLifecycleId,
    rows: []const types.CommittedFilePresentationLine,
};

/// `result` without its edit's rows and their lifecycle id, which
/// `encodeFileReview` saves beside it, so the piece has the shape older fx
/// versions read. Checks the whole result first.
fn withoutReviewLines(result: session_event.ConversationToolResult) !session_event.ConversationToolResult {
    var presentation = result.committed_file_presentation orelse return result;
    if (presentation.review_lines == null) return result;
    try session_event.validateConversationEventShape(.{ .tool_result = result }, session_event.conversation_schema_version);
    presentation.review_lines = null;
    presentation.lifecycle_id = null;
    var stripped = result;
    stripped.committed_file_presentation = presentation;
    return stripped;
}

/// The `file_review` item data for `event`'s edit rows, or null when it has
/// none. The data is owned by `a`.
fn encodeFileReview(a: Allocator, event: Event) !?[]u8 {
    const result = switch (event) {
        .tool_result => |value| value,
        else => return null,
    };
    const presentation = result.committed_file_presentation orelse return null;
    const rows = presentation.review_lines orelse return null;
    const lifecycle_id = presentation.lifecycle_id orelse return error.InvalidConversationFrame;
    try session_event.validateCommittedFileReview(result.call_id, lifecycle_id, rows);
    var out: std.Io.Writer.Allocating = .init(a);
    errdefer out.deinit();
    try std.json.Stringify.value(FileReview{ .call_id = result.call_id, .lifecycle_id = lifecycle_id, .rows = rows }, .{}, &out.writer);
    return try out.toOwnedSlice();
}

/// What a `file_review` item's data holds: rows that pass the checks a
/// tool result's rows do, or why it holds none, as the name of the parse
/// error or the failed check.
const FileReviewData = union(enum) {
    review: FileReview,
    invalid: []const u8,
};

/// The rows a `file_review` item's data holds. A newer fx's extra fields
/// are ignored. Strings are in `a` or `data`.
fn decodeFileReview(a: Allocator, data: []const u8) Allocator.Error!FileReviewData {
    const review = json_decode.text_only.parseFromSliceLeaky(FileReview, a, data, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = @errorName(err) },
    };
    session_event.validateCommittedFileReview(review.call_id, review.lifecycle_id, review.rows) catch |err| {
        return .{ .invalid = @errorName(err) };
    };
    return .{ .review = review };
}

/// Gives a replayed edit the rows its `file_review` item holds. A review
/// that cannot be read, or matches no edit of the turn, is dropped and the
/// edit keeps its preview.
fn attachFileReview(src: Source, a: Allocator, builder: *session_log.ConversationTurnBuilder, piece: sm.Body.Piece) !void {
    const data = src.pieceData(a, piece) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("session", "event=sessions_v2_file_review_unreadable session={s} err={s} dropped=file_review", .{ src.id, @errorName(err) });
            return;
        },
    };
    const review = switch (try decodeFileReview(a, data)) {
        .review => |value| value,
        .invalid => |reason| {
            debug_trace.logf("session", "event=sessions_v2_file_review_invalid session={s} err={s} dropped=file_review", .{ src.id, reason });
            return;
        },
    };
    if (!try builder.attachReviewLines(review.call_id, review.lifecycle_id, review.rows)) {
        debug_trace.logf("session", "event=sessions_v2_file_review_unmatched session={s} call_id={s} dropped=file_review", .{ src.id, review.call_id });
    }
}
/// What the model reads for a call that was running when its turn ended.
pub const unfinished_tool_output = continuation_rule.unfinished_call_output;
const blob_ref_key = "$blob";
const blob_ref_prefix = "{\"" ++ blob_ref_key ++ "\":\"";

/// A large piece's data in the log: a reference to the blob that holds its
/// bytes, in the form `blobRefOf` reads. Owned by `a`.
fn blobRefData(a: Allocator, hash: []const u8) ![]u8 {
    return a.print("{{\"{s}\":\"{s}\"}}", .{ blob_ref_key, hash });
}

/// The blob a large piece's data refers to (`itemAs`), or null for a piece
/// held inline. Borrows from `data`.
fn blobRefOf(data: []const u8) ?[]const u8 {
    if (data.len != blob_ref_prefix.len + artifact_digest.blob_hex_bytes + 2) return null;
    if (!std.mem.startsWith(u8, data, blob_ref_prefix) or !std.mem.endsWith(u8, data, "\"}")) return null;
    return data[blob_ref_prefix.len..][0..artifact_digest.blob_hex_bytes];
}

/// A `compacted` line's data. A line it cannot read, such as one with a
/// field this fx doesn't know, as the replay has always refused, or with a
/// summary that is not a JSON string, damages the session. Strings are in
/// `a` or `data`.
fn decodeCompacted(a: Allocator, data: []const u8) error{ OutOfMemory, InvalidSessionFormat }!CompactedData {
    return json_decode.parseFromSliceLeaky(CompactedData, a, data, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSessionFormat,
    };
}

const CompactedData = struct {
    summary: json_decode.Text,
    removed_turn_count: usize,
    compaction_count: usize,
    /// The first turn the compaction kept, read back to on resume.
    keep_from_turn: ?u64 = null,
    /// The steps and steering messages of the first kept turn that the
    /// summary covers, which fx's history leaves out of that turn, as it
    /// does when it compacts inside a turn (D87). Older lines have neither,
    /// and keep the turn whole.
    keep_tool_steps: usize = 0,
    keep_steering: usize = 0,
};

/// Where fx's history starts after its summary once fx gave up a
/// continuation: the first kept turn and what the summary covers of it, in
/// a `compacted` line's terms (D87). The superseded item that closes the
/// given-up turn carries it, so a reload reads the start fx's history has
/// (`Session.givenUpStart`, `Source.givenUpStart`). An older fx wrote `{}`.
const HistoryStart = struct {
    keep_from_turn: ?u64 = null,
    keep_tool_steps: usize = 0,
    keep_steering: usize = 0,
};

/// What fx's history leaves out of its first kept turn (D87): none, or the
/// steps and steering messages of `turn` a compaction covers.
const Trim = struct {
    turn: ?u64 = null,
    tool_steps: usize = 0,
    steering: usize = 0,
};

/// The compaction line a page read at its cursor starts with, or null when
/// that line is damaged. Open reads only line 1, the newest snapshot and the
/// tail, and every compaction is followed by a snapshot, so damage to its
/// line shows only here.
fn compactedData(page: *const sm.Page) ?[]const u8 {
    if (page.entries.len == 0) return null;
    const body = page.entries[0].body orelse return null;
    return switch (body) {
        .compacted => |line| line.data,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Encodings (pure)

/// The item types that are messages: what the person sent, what fx answered,
/// and a steering note. A subagent's report reaches its parent as one of
/// them, a `user` or a `steering` item. A session's time in `fx -r`, `/resume`, `fx sessions` and ACP
/// `session/list` is its newest one, so tool calls, recovery notes and the
/// turn a resume sends again move nothing (D110).
pub const message_item_types = [_][]const u8{ "user", "assistant", "steering" };

/// The item `type` of each v1 piece kind.
fn itemType(kind: PieceKind) ?[]const u8 {
    return switch (kind) {
        .user => "user",
        .assistant => "assistant",
        .tool_call => "tool_call",
        .tool_result => "tool_result",
        .steering => "steering",
        .turn_completed => "turn_end",
        .interrupted => "interruption",
        .context_checkpoint => null,
        // An older fx leaves out an item type it does not know (D17, D93, D94,
        // D103, D106).
        .context_note => "context_note",
        .runtime_context => "runtime_context",
        .toolbox_menu => "toolbox_menu",
        .toolbox_noted => "toolbox_noted",
        .turn_effort => "turn_effort",
        .model_call => "model_call",
    };
}

fn pieceKind(item_type: []const u8) ?PieceKind {
    inline for (@typeInfo(PieceKind).@"enum".field_values) |field_value| {
        const kind: PieceKind = @fromBackingInt(@intCast(field_value));
        if (itemType(kind)) |name| {
            if (std.mem.eql(u8, name, item_type)) return kind;
        }
    }
    return null;
}

/// A piece's payload as v1 writes it inside its frame.
/// Whether committing `execution` stores a body: a result without its
/// output's handle, or with images but no image handle, as
/// `session_log.externalizeConversationTurnResults` decides.
fn storesBodies(execution: types.ExecutionMemory) bool {
    for (execution.tool_steps) |step| for (step.tool_results) |result| {
        if (result.output_handle == null) return true;
        if (result.tool_images.len > 0 and result.tool_image_handle == null) return true;
    };
    return false;
}

const ListedBatch = struct {
    events: []const sm.Event,
    /// The pending blobs are on the batch's first item.
    listed: bool,
};

/// `events` with every pending blob on its first item, in `a`; unchanged
/// when it has no item or nothing is pending. Only the move lists blobs on a
/// setting (D47).
fn listPending(a: Allocator, events: []const sm.Event, pending: []const BlobHost.Hash) !ListedBatch {
    if (pending.len == 0) return .{ .events = events, .listed = false };
    const at = for (events, 0..) |event, index| {
        if (event == .item) break index;
    } else return .{ .events = events, .listed = false };
    const copy = try a.dupe(sm.Event, events);
    var refs: std.ArrayList([]const u8) = .empty;
    try refs.appendSlice(a, copy[at].item.blobs);
    for (pending) |*hash| {
        const known = for (refs.items) |ref| {
            if (std.mem.eql(u8, ref, hash)) break true;
        } else false;
        if (!known) try refs.append(a, hash);
    }
    copy[at].item.blobs = refs.items;
    return .{ .events = copy, .listed = true };
}

fn encodePiece(alloc: Allocator, event: Event) ![]u8 {
    try session_event.validateConversationEventShape(event, session_event.conversation_schema_version);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    switch (event) {
        .user => |user| {
            var scratch = std.heap.ArenaAllocator.init(alloc);
            defer scratch.deinit();
            try std.json.Stringify.value(try WireUser.of(scratch.allocator(), user), .{}, &out.writer);
        },
        .steering => |steering| try std.json.Stringify.value(session_event.ConversationText{ .text = steering.text }, .{}, &out.writer),
        inline else => |payload| try std.json.Stringify.value(payload, .{}, &out.writer),
    }
    return out.toOwnedSlice();
}

/// A call record from the log, or null when it can't be parsed or fails its
/// checks. A newer fx's extra fields are ignored. Retry causes Ctrl+O may
/// not show, as a foreign or damaged file can hold, are left out first, so
/// the record and its tries still read (`types.withShowableRetryCauses`).
/// Strings are in `arena`.
fn decodeModelCall(arena: Allocator, data: []const u8) Allocator.Error!?types.ModelCallRecord {
    const parsed = json_decode.text_only.parseFromSliceLeaky(types.ModelCallRecord, arena, data, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const record = types.withShowableRetryCauses(parsed);
    session_event.validateConversationEventShape(.{ .model_call = record }, session_event.conversation_schema_version) catch return null;
    return record;
}

/// Payload slices point into `arena` or `data`.
/// With `.alloc_if_needed`, strings may point into `data`.
fn decodePiece(arena: Allocator, kind: PieceKind, data: []const u8, allocate: std.json.AllocWhen) !Event {
    const event: Event = switch (kind) {
        .user => .{ .user = try (try json_decode.text_only.parseFromSliceLeaky(WireUser, arena, data, .{ .allocate = allocate })).toUser(arena) },
        .steering => .{ .steering = .{ .text = (try json_decode.text_only.parseFromSliceLeaky(session_event.ConversationText, arena, data, .{ .allocate = allocate })).text } },
        inline else => |tag| @unionInit(Event, @tagName(tag), try json_decode.text_only.parseFromSliceLeaky(
            @FieldType(Event, @tagName(tag)),
            arena,
            data,
            .{ .allocate = allocate },
        )),
    };
    try session_event.validateConversationEventShape(event, session_event.conversation_schema_version);
    return event;
}

/// A user piece as v2 writes it: `session_event.ConversationUser` field for
/// field, so a prompt without inline images encodes as v1's does. An
/// image's inline bytes, which a v2 session keeps inside the turn (D44),
/// are base64 text, since a JSON string cannot hold raw bytes.
const WireUser = struct {
    text: []const u8,
    images: []const WireImage = &.{},
    work_id: ?[]const u8 = null,

    /// `types.ImageAttachment` field for field, with `inline_data` in base64,
    /// or the image's own blob (D89): `blob` names it by its digest, and the
    /// bytes, the digest, and the snapshot are not written again.
    const WireImage = struct {
        id: usize = 0,
        path: []const u8,
        media_type: []const u8,
        snapshot_path: ?[]const u8 = null,
        snapshot_sha256: ?[]const u8 = null,
        inline_data: ?[]const u8 = null,
        source_ref: ?[]const u8 = null,
        blob: ?[]const u8 = null,

        pub fn jsonStringify(self: WireImage, writer: *std.json.Stringify) !void {
            try writer.beginObject();
            inline for (@typeInfo(WireImage).@"struct".field_names) |field_name| {
                // Written only when set, so an image without them encodes
                // as it did before they existed.
                const optional = comptime std.mem.eql(u8, field_name, "source_ref") or std.mem.eql(u8, field_name, "blob");
                // An image in its blob has no bytes, digest or snapshot here.
                const in_blob = comptime std.mem.eql(u8, field_name, "snapshot_path") or
                    std.mem.eql(u8, field_name, "snapshot_sha256") or
                    std.mem.eql(u8, field_name, "inline_data");
                const write = if (optional) @field(self, field_name) != null else !(in_blob and self.blob != null);
                if (write) {
                    try writer.objectField(field_name);
                    try writer.write(@field(self, field_name));
                }
            }
            try writer.endObject();
        }
    };

    const codec = struct {
        const Encoder = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
        const Decoder = @import("../shared/base64_decode.zig").standard;
    };

    fn of(a: Allocator, user: session_event.ConversationUser) !WireUser {
        const images = try a.alloc(WireImage, user.images.len);
        for (user.images, images) |image, *wire| {
            if (image.source_ref) |value| {
                if (!image_data.validSourceRef(value)) return error.InvalidSessionFormat;
            }
            if (image.blob_path != null) {
                wire.* = .{
                    .id = image.id,
                    .path = image.path,
                    .media_type = image.media_type,
                    .source_ref = image.source_ref,
                    .blob = image.snapshot_sha256 orelse return error.InvalidSessionFormat,
                };
                continue;
            }
            wire.* = .{
                .id = image.id,
                .path = image.path,
                .media_type = image.media_type,
                .snapshot_path = image.snapshot_path,
                .snapshot_sha256 = image.snapshot_sha256,
                .inline_data = if (image.inline_data) |bytes| blk: {
                    const encoded = try a.alloc(u8, codec.Encoder.calcSize(bytes.len));
                    break :blk codec.Encoder.encode(encoded, bytes);
                } else null,
                .source_ref = image.source_ref,
            };
        }
        return .{ .text = user.text, .images = images, .work_id = user.work_id };
    }

    fn toUser(wire: WireUser, a: Allocator) !session_event.ConversationUser {
        return .{ .text = wire.text, .images = try wire.toImages(a), .work_id = wire.work_id };
    }

    /// The images, without the bytes of those in blobs: `Source.decodeUser`
    /// reads those.
    fn toImages(wire: WireUser, a: Allocator) ![]types.ImageAttachment {
        const images = try a.alloc(types.ImageAttachment, wire.images.len);
        for (wire.images, images) |image, *out| {
            if (image.source_ref) |value| {
                if (!image_data.validSourceRef(value)) return error.InvalidSessionFormat;
            }
            if (image.blob) |hash| {
                if (image.inline_data != null or image.snapshot_path != null or image.snapshot_sha256 != null) return error.InvalidSessionFormat;
                out.* = .{
                    .id = image.id,
                    .path = try a.dupe(u8, image.path),
                    .media_type = try a.dupe(u8, image.media_type),
                    .snapshot_sha256 = try a.dupe(u8, hash),
                    .source_ref = if (image.source_ref) |value| try a.dupe(u8, value) else null,
                };
                continue;
            }
            out.* = .{
                .id = image.id,
                .path = try a.dupe(u8, image.path),
                .media_type = try a.dupe(u8, image.media_type),
                .snapshot_path = if (image.snapshot_path) |value| try a.dupe(u8, value) else null,
                .snapshot_sha256 = if (image.snapshot_sha256) |value| try a.dupe(u8, value) else null,
                .inline_data = if (image.inline_data) |encoded| blk: {
                    const size = codec.Decoder.calcSizeForSlice(encoded) catch return error.InvalidSessionFormat;
                    const bytes = try a.alloc(u8, size);
                    codec.Decoder.decode(bytes, encoded) catch return error.InvalidSessionFormat;
                    break :blk bytes;
                } else null,
                .source_ref = if (image.source_ref) |value| try a.dupe(u8, value) else null,
            };
        }
        return images;
    }
};

fn jsonValue(alloc: Allocator, value: anytype) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try text_utils.writeJsonCompact(value, &out.writer);
    return out.toOwnedSlice();
}

fn jsonString(alloc: Allocator, value: []const u8) ![]u8 {
    return jsonValue(alloc, value);
}

/// v1's shape, which `session_codec.parse_preferences` reads back: effort
/// as its label, the provider in its saved form.
/// A child's `prefs` also hold its instructions under this key (D34).
const instructions_key = "instructions";

fn encodePreferences(alloc: Allocator, preferences: session_codec.DurableSessionPreferences, instructions: ?[]const u8) ![]u8 {
    const Saved = struct {
        provider: model_provider.ProviderId,
        model: []const u8,
        effort: []const u8,
        fast_mode: bool,
        ultrafast_mode: ?bool,
        instructions: ?[]const u8,
    };
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try std.json.Stringify.value(Saved{
        .provider = preferences.provider,
        .model = preferences.model,
        .effort = preferences.effort.label(),
        .fast_mode = preferences.fast_mode,
        .ultrafast_mode = if (preferences.ultrafast_mode) true else null,
        .instructions = instructions,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    return out.toOwnedSlice();
}

fn decodePreferences(alloc: Allocator, raw: []const u8) !session_codec.DurableSessionPreferences {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    // v1's codec knows every field but a child's instructions.
    if (parsed.value == .object) _ = parsed.value.object.swapRemove(instructions_key);
    return session_codec.parse_preferences(alloc, parsed.value);
}

/// A child's instructions from its `prefs`, or null. Caller owns.
fn decodeInstructions(alloc: Allocator, raw: []const u8) !?[]u8 {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSessionFormat;
    const value = parsed.value.object.get(instructions_key) orelse return null;
    if (value != .string) return error.InvalidSessionFormat;
    return try alloc.dupe(u8, value.string);
}

fn decodeLanguage(arena: Allocator, raw: []const u8) !types.ConversationLanguage {
    const tag = try decodeSavedText(arena, raw);
    return session_codec.parseConversationLanguage(tag);
}

/// A fork's title: the source's, marked once as a fork (D58).
fn forkTitle(arena: Allocator, title: []const u8) ![]const u8 {
    const mark = " (fork)";
    if (std.mem.endsWith(u8, title, mark)) return title;
    return arena.print("{s}" ++ mark, .{title});
}

/// The title v1 derives from the first prompt of `history`, if any.
fn deriveTitle(arena: Allocator, history: []const types.HistoryTurn) !?[]const u8 {
    const display = session_display_metadata.deriveFromHistory(arena, history) catch return null;
    if (!display.present or std.mem.eql(u8, display.title, session_display_metadata.fallback_title)) return null;
    return display.title;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// A HOME in a temp folder with an adapter store over it.
const TestHome = struct {
    tmp: testing.TmpDir,
    home: []u8,
    store: Store,

    fn init(t: *TestHome) !void {
        // Iterable, so Linux gives a real descriptor that `fsync` accepts
        // when a test makes `.fx` here (`io_mod.syncVerifiedDir`).
        t.tmp = testing.tmpDir(.{ .iterate = true });
        errdefer t.tmp.cleanup();
        t.home = try io_mod.dirRealpathAlloc(testing.allocator, t.tmp.dir, ".");
        errdefer testing.allocator.free(t.home);
        t.store = try Store.open(testing.allocator, t.home);
    }

    fn deinit(t: *TestHome) void {
        t.store.deinit(testing.allocator);
        testing.allocator.free(t.home);
        t.tmp.cleanup();
    }
};

/// Writes session `id` as one log turn of `events`, the way a crash or an import leaves it.
fn importTurn(t: *TestHome, id: []const u8, events: []const sm.Event) !void {
    const imported = try t.store.manager.openImport(.{ .id = id, .workspace = "/w", .host = .ask, .created_ms = 1000 });
    _ = try imported.appendAt(events, 2000);
    try imported.publishImport();
    imported.release();
}

/// What a restored history holds: how many turns, and the tool steps of its
/// last turn as JSON, in the caller's arena.
const Kept = struct { turns: usize, steps: []u8 };

/// A finished turn whose one tool result has no stored body yet, so
/// `prepareTurn` stores it and allocates for it.
const TurnWithResult = struct {
    calls: [1]types.ToolCall = .{.{ .id = "call-1", .name = "read_file", .arguments_json = "{}" }},
    results: [1]types.PersistedToolResult = .{.{
        .tool_call_id = @constCast("call-1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file body"),
        .output_bytes = "file body".len,
        .stored_output_bytes = "file body".len,
    }},
    steps: [1]types.ToolExecutionStep = undefined,

    fn turn(self: *TurnWithResult, user: types.UserTurn) types.HistoryTurn {
        self.steps = .{.{ .tool_calls = &self.calls, .tool_results = &self.results }};
        return .{ .assistant = .{ .user = user, .assistant = @constCast("read"), .execution = .{ .tool_steps = &self.steps } } };
    }
};

/// Two shell steps whose results name their stored bodies.
const NoteTestSteps = struct {
    calls: [3]types.ToolCall = .{
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-2", .name = "shell", .arguments_json = "{}" },
        .{ .id = "call-3", .name = "shell", .arguments_json = "{}" },
    },
    results: [3]types.PersistedToolResult = .{
        ok("call-1", "result-shell-1.txt"),
        ok("call-2", "result-shell-2.txt"),
        ok("call-3", "result-shell-3.txt"),
    },
    steps: [3]types.ToolExecutionStep = undefined,

    fn ok(id: []const u8, handle: []const u8) types.PersistedToolResult {
        return .{ .tool_call_id = @constCast(id), .tool_name = @constCast("shell"), .status = .success, .output = @constCast("ok"), .output_bytes = 2, .output_handle = @constCast(handle), .stored_output_bytes = 2 };
    }

    fn init(self: *NoteTestSteps) void {
        for (&self.steps, 0..) |*step, i| step.* = .{ .tool_calls = self.calls[i .. i + 1], .tool_results = self.results[i .. i + 1] };
    }
};

/// v1's own store over a test home, which writes the v1 sessions the
/// conversion tests convert.
/// A test home's v1 sessions: copies of what the real v0.0.14 release saved
/// (`tests/fixtures/v1-sessions/generate.ts`), and raw files a test writes
/// over them.
const V1Home = struct {
    t: *TestHome,
    arena: std.heap.ArenaAllocator,
    /// Where the fixtures were saved, which v1 recorded; set by `fixture`.
    workspace: []const u8 = "",

    fn init(t: *TestHome) !V1Home {
        return .{ .t = t, .arena = .init(testing.allocator) };
    }

    fn deinit(v1: *V1Home) void {
        v1.arena.deinit();
    }

    /// Writes `bytes` to `{folder}/{name}` in v1's folder of `id`, the
    /// folders and the file private as v1 makes them.
    fn put(v1: *V1Home, id: []const u8, folder: ?[]const u8, name: []const u8, bytes: []const u8) !void {
        var fx = try io_mod.openOrCreateVerifiedPrivateDirFromDir(v1.t.tmp.dir, profile_paths.root_dir_name);
        defer fx.close();
        var sessions = try io_mod.openOrCreateVerifiedPrivateDir(&fx, profile_paths.sessions_dir_name);
        defer sessions.close();
        var dir = try io_mod.openOrCreateVerifiedPrivateDir(&sessions, id);
        defer dir.close();
        var target = if (folder) |sub| try io_mod.openOrCreateVerifiedPrivateDir(&dir, sub) else null;
        defer if (target) |*value| value.close();
        try (if (target) |value| value.dir else dir.dir).writeFile(io_mod.getIo(), .{ .sub_path = name, .data = bytes, .flags = .{ .permissions = .fromMode(0o600) } });
    }

    /// The one file in `folder` of v1's `id`. The arena's.
    fn only(v1: *V1Home, id: []const u8, folder: []const u8) ![]const u8 {
        const a = v1.arena.allocator();
        var dir = try v1.t.tmp.dir.openDir(io_mod.getIo(), try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder }), .{ .iterate = true });
        defer dir.close(io_mod.getIo());
        var entries = dir.iterate();
        const first = (try entries.next(io_mod.getIo())) orelse return error.FileNotFound;
        if (try entries.next(io_mod.getIo())) |_| return error.TestUnexpectedResult;
        return a.dupe(u8, first.name);
    }

    /// The bytes of `{folder}/{name}` in v1's `id`. The arena's.
    fn file(v1: *V1Home, id: []const u8, folder: []const u8, name: []const u8) ![]const u8 {
        const a = v1.arena.allocator();
        return v1.t.tmp.dir.readFileAlloc(io_mod.getIo(), try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder, name }), a, .limited(1 << 24));
    }

    /// Every file under `folder` of v1's `id`, by its path there, with its
    /// bytes. The arena's.
    fn tree(v1: *V1Home, id: []const u8, folder: []const u8) !collections.StringArrayMap([]const u8) {
        const io = io_mod.getIo();
        const a = v1.arena.allocator();
        var dir = try v1.t.tmp.dir.openDir(io, try std.Io.Dir.path.join(a, &.{ ".fx", "sessions", id, folder }), .{ .iterate = true });
        defer dir.close(io);
        var files: collections.StringArrayMap([]const u8) = .empty;
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| if (entry.kind == .file) {
            try files.put(a, try a.dupe(u8, entry.path), try dir.readFileAlloc(io, entry.path, a, .limited(1 << 24)));
        };
        return files;
    }

    fn read(t: *TestHome, path: []const u8) ![]u8 {
        return t.tmp.dir.readFileAlloc(io_mod.getIo(), path, testing.allocator, .limited(1 << 20));
    }
};

/// A v1 session's top-level files, to put back after its conversion as a
/// leftover a refused delete leaves.
const V1Copy = struct {
    names: std.ArrayList([]u8) = .empty,
    bytes: std.ArrayList([]u8) = .empty,

    fn take(t: *TestHome, id: []const u8) !V1Copy {
        const io = io_mod.getIo();
        var copy: V1Copy = .{};
        errdefer copy.deinit();
        var buffer: [64]u8 = undefined;
        var dir = try t.tmp.dir.openDir(io, try std.mem.print(&buffer, ".fx/sessions/{s}", .{id}), .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or std.mem.eql(u8, entry.name, "session.lock")) continue;
            try copy.names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
            try copy.bytes.append(testing.allocator, try dir.readFileAlloc(io, entry.name, testing.allocator, .limited(1 << 20)));
        }
        return copy;
    }

    fn restore(copy: *const V1Copy, v1: *V1Home, id: []const u8) !void {
        for (copy.names.items, copy.bytes.items) |name, bytes| try v1.put(id, null, name, bytes);
    }

    fn deinit(copy: *V1Copy) void {
        for (copy.names.items, copy.bytes.items) |name, bytes| {
            testing.allocator.free(name);
            testing.allocator.free(bytes);
        }
        copy.names.deinit(testing.allocator);
        copy.bytes.deinit(testing.allocator);
    }
};

const RecordedWriteEntry = struct {
    kind: std.meta.Tag(sm.Event),
    item_type: ?[]u8 = null,
    input_id: ?u64 = null,
};

const RecordedWriteBatch = struct {
    entries: []RecordedWriteEntry,
};

const WriteBatchRecorder = struct {
    var active: ?*WriteBatchRecorder = null;
    alloc: Allocator,
    batches: std.ArrayList(RecordedWriteBatch) = .empty,
};

var test_read_to_count: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {};

/// Tests only: runs in `Session.close` and `dropImport` as the handle is about
/// to close, where the closer on another thread can run.
var test_handle_closing: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};
/// Runs in `Session.close` just before the session leaves the closer's list.
var test_registry_leave: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

/// Tests only: runs on the writing thread as a turn end is about to take the
/// session's lock, so a test can run the close right there.
var test_before_turn_end_lock: if (builtin.is_test) ?*const fn () void else void = if (builtin.is_test) null else {};

/// Tests only: a turn's end on a thread of its own, so a test can see it hold
/// once the close refused it (`holdIfRefused`), and then end the hold.
const EndOnThread = struct {
    session: *Session,
    end: End,
    result: anyerror!void = {},
    returned: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    const End = enum { cancel, failure, drop, failed_continuation };

    fn run(self: *EndOnThread) void {
        const user: types.UserTurn = .{ .text = @constCast("work") };
        const language = types.ConversationLanguage.default();
        self.result = switch (self.end) {
            .cancel => self.session.commitTurn(.{ .interrupted = .{ .user = user, .terminal_reason = .cancelled } }, language),
            .failure => self.session.commitTurn(.{ .interrupted = .{ .user = user, .terminal_reason = .failed } }, language),
            .drop => self.session.dropOpenTurn("dropped_failure"),
            .failed_continuation => continuation: {
                self.session.endFailedContinuation();
                break :continuation {};
            },
        };
        self.returned.store(true, .seq_cst);
    }

    /// Starts the end and waits until it holds or returns. True when it holds.
    fn start(self: *EndOnThread) !bool {
        const held_before = close_latch.heldForTest();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        while (close_latch.heldForTest() == held_before and !self.returned.load(.seq_cst)) {
            // A failed yield only makes this wait look again sooner.
            std.Thread.yield() catch {};
        }
        return !self.returned.load(.seq_cst);
    }
};
