//! fx's hooks runtime for one process: the loaded hook files, reloaded when
//! they change, and the one call every fx event makes.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const text_utils = @import("../shared/text_utils.zig");
const hooks = @import("../../hooks/hooks.zig");
const loader = @import("loader.zig");
const NativeHost = @import("native.zig").NativeHost;
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const close_latch = @import("../shared/close_latch.zig");
const trust = @import("trust.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const process = @import("process.zig");
const live_groups = @import("live_groups.zig");

pub const Options = struct {
    /// The `experimental.hooks` setting. When false, fx reads no hook file and only builtins run.
    enabled: bool,
    home: ?[]const u8,
    workspace_root: []const u8,
    /// fx's own in-process handlers. Borrowed; they must outlive the runtime.
    builtins: []const hooks.Builtin = &.{},
};

/// Counts for notices, `fx hook list`, and `fx status`.
pub const Summary = struct { hooks: usize = 0, pending: usize = 0, problems: usize = 0, disabled: usize = 0 };

/// What a surface knows about a session when it starts; copied by the runtime.
pub const SessionInfo = struct {
    session_id: []const u8,
    surface: hooks.Surface,
    cwd: []const u8,
    permission_mode: []const u8,
    /// Whether this surface's hooks must be trusted before they run.
    trust_required: bool,
};

/// A session that started in this process and has not ended. Its strings and context are owned.
const SessionEntry = struct {
    info: SessionInfo,
    /// The start context, already cut to the text limit.
    context: ?[]u8 = null,
    /// The key of the held-hooks notice the person was last told in this session, or 0. Changes only under `mutex`.
    held_notice_key: u64 = 0,
};

/// The hook files whose hooks do not run here, as the notices name them: repo files by their path in the workspace,
/// the person's own files as `~/.fx/...`. Strings are allocated with the caller's arena.
pub const Held = struct {
    /// How many enabled hooks wait for trust, and their files.
    waiting_hooks: usize = 0,
    waiting_files: []const []const u8 = &.{},
    /// The files whose hooks changed since the person approved them.
    changed_files: []const []const u8 = &.{},
};

/// A note for one session's next turn. Both strings are owned.
const PendingNote = struct {
    session_id: []u8,
    text: []u8,
};

/// One answer an InstructionsLoaded hook gave. The session id and the path are owned.
const InstructionDecision = struct {
    session_id: []u8,
    path: []u8,
    stamp: u64,
    allow: bool,
};

/// One loaded snapshot and how many threads hold it. `refs` changes only under the runtime's mutex.
const Shared = struct { snapshot: loader.Snapshot, refs: u32 = 0 };

/// Notes queued for sessions' next turns, across every session. Past the cap a new note is dropped and
/// traced. A note waits only for its session's next turn, and a turn takes them all, so a long-lived ACP
/// server must not grow the queue without bound when some sessions never take theirs.
const max_pending_notes: usize = 64;

/// Answers InstructionsLoaded hooks remember, across every session and path. Past the cap the oldest
/// answer is forgotten. A forgotten answer only makes its hook run again for that file.
const max_instruction_decisions: usize = 512;

/// Background runs from `dispatchDetached` that may run at once. Past the cap a new run is dropped and
/// traced, so a burst of observe-only events cannot start a thread for each one.
const max_detached_runs: usize = 8;

/// How long the SessionEnd hooks of one exit may run together, in milliseconds (R2.5). A SessionEnd hook
/// that needs longer is stopped at this budget. The sessions of one exit share it, so exit waits at most
/// this long for them.
const session_end_exit_budget_ms: i64 = 1500;

/// Do not copy a Runtime after `init`: the host it gives the engine points into it.
pub const Runtime = struct {
    alloc: std.mem.Allocator,
    enabled: bool,
    home: ?[]u8,
    workspace_root: []u8,
    builtins: []const hooks.Builtin,
    /// Tests set `native.base_env`.
    native: NativeHost = .{},
    mutex: std.Io.Mutex = .init,
    /// Serializes appends to the run log. Separate from `mutex`, so a slow disk never holds the registry. Changes only under `log_mutex`.
    log_mutex: std.Io.Mutex = .init,
    current: ?*Shared = null,
    /// The workspace changed; the next refresh reloads whatever the files say.
    dirty: bool = true,
    /// Sessions that started here and have not ended. Changes only under `mutex`.
    sessions: collections.List(SessionEntry) = .empty,
    /// The held-hooks notice key last told to a turn with no session (`--no-save`). Changes only under `mutex`.
    process_held_notice_key: u64 = 0,
    /// Notes queued for a session's next turn, in the order they were queued. Changes only under `mutex`.
    pending_notes: collections.List(PendingNote) = .empty,
    /// The answers InstructionsLoaded hooks gave, one per session and path. Changes only under `mutex`.
    instruction_decisions: collections.List(InstructionDecision) = .empty,
    /// Background runs from `dispatchDetached` that have not finished, for the cap. Changes only under `mutex`.
    detached_running: usize = 0,
    /// Every background run from `dispatchDetached`. `waitDetached` awaits it, so `deinit` waits for the last one.
    detached_group: std.Io.Group = .init,
    /// Set when `deinit` begins. A background run that sees it stops at once, so exit does not wait out its timeout.
    exiting: std.atomic.Value(bool) = .init(false),
    /// The awake-clock time this runtime's exit SessionEnd hooks must finish by. Zero until the first exit sets it.
    exit_deadline_ms: std.atomic.Value(i64) = .init(0),

    /// Copies the paths. Reads no file; the first `refresh` does.
    pub fn init(alloc: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Runtime {
        const workspace_root = try alloc.dupe(u8, options.workspace_root);
        errdefer alloc.free(workspace_root);
        const home = if (options.home) |path| try alloc.dupe(u8, path) else null;
        return .{
            .alloc = alloc,
            .enabled = options.enabled,
            .home = home,
            .workspace_root = workspace_root,
            .builtins = options.builtins,
            .native = .{ .owner = live_groups.newOwner() },
        };
    }

    /// The awake-clock time an exit's SessionEnd hooks must finish by, or null for a session that does not end
    /// at exit. The first exit sets the deadline, and every later exit of this runtime uses it, so the runtime
    /// shares one budget (R2.5). TUI and ACP reach it through `endSession`, and `deinit` through `endOpenSessions`.
    fn exitDeadline(self: *Runtime, reason: []const u8) ?i64 {
        if (!std.mem.eql(u8, reason, "exit")) return null;
        const proposed = awakeMs() + session_end_exit_budget_ms;
        // Zero means not set yet. A failed swap means another exit set it first, so its deadline is the one to use.
        if (self.exit_deadline_ms.cmpxchgStrong(0, proposed, .acq_rel, .acquire)) |set| return set;
        return proposed;
    }

    pub fn deinit(self: *Runtime) void {
        // Exit stays fast (R2.5): background runs stop at once, and the SessionEnd hooks run under a budget.
        // `exiting` is set under `mutex`, the lock `dispatchDetached` holds while it starts a run, so no run starts after this.
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.exiting.store(true, .release);
        self.mutex.unlock(io);
        // A background run still reads this runtime, so wait for it before anything is freed.
        self.waitDetached();
        self.endOpenSessions();
        // Stops the hook groups this runtime started and still has live (R3.9). Each runtime stops only its own
        // groups, so a temporary runtime, such as the one `/hook test` makes, leaves the app's hooks running.
        live_groups.killOwned(self.native.owner);
        self.freePendingNotes();
        self.freeInstructionDecisions();
        if (self.current) |shared| {
            std.debug.assert(shared.refs == 0);
            shared.snapshot.deinit(self.alloc);
            self.alloc.destroy(shared);
        }
        if (self.home) |path| self.alloc.free(path);
        self.alloc.free(self.workspace_root);
        self.* = undefined;
    }

    /// Reads the hook files on the first call, after `setWorkspace`, and whenever a
    /// watched file changed. Otherwise it only stats files. It never fails: an
    /// allocation failure keeps the old snapshot and writes a trace line.
    pub fn refresh(self: *Runtime) void {
        if (!self.enabled) return;
        const io = io_mod.getIo();

        var dirty = false;
        var current: ?*Shared = null;
        self.mutex.lockUncancelable(io);
        dirty = self.dirty;
        current = self.current;
        if (current) |shared| shared.refs += 1;
        self.mutex.unlock(io);

        var need = false;
        if (current) |shared| {
            need = dirty or loader.changed(&shared.snapshot);
            self.release(shared);
        } else {
            need = true;
        }
        if (!need) return;

        // Copy the paths under the lock so a concurrent setWorkspace cannot free
        // them while the files are read.
        var home_copy: ?[]u8 = null;
        var root_copy: ?[]u8 = null;
        self.mutex.lockUncancelable(io);
        copyPaths(self.alloc, self.home, self.workspace_root, &home_copy, &root_copy) catch {
            self.mutex.unlock(io);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };
        self.mutex.unlock(io);
        defer if (home_copy) |text| self.alloc.free(text);
        defer if (root_copy) |text| self.alloc.free(text);

        var snapshot = loader.load(self.alloc, .{
            .home = home_copy,
            .workspace_root = root_copy.?,
        }) catch {
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        };

        var dropped = false;
        var out_of_memory = false;
        var old: ?*Shared = null;
        var free_old = false;
        self.mutex.lockUncancelable(io);
        if (!std.mem.eql(u8, self.workspace_root, root_copy.?)) {
            dropped = true;
        } else if (self.alloc.create(Shared)) |shared| {
            shared.* = .{ .snapshot = snapshot };
            old = self.current;
            self.current = shared;
            self.dirty = false;
            // Decided under the lock: at zero references no thread can take a new
            // one, since the snapshot is no longer current. Above zero, the last
            // release frees it.
            free_old = if (old) |value| value.refs == 0 else false;
        } else |_| {
            out_of_memory = true;
        }
        self.mutex.unlock(io);

        if (dropped) {
            snapshot.deinit(self.alloc);
            return;
        }
        if (out_of_memory) {
            snapshot.deinit(self.alloc);
            debug_trace.logf("hooks", "could not reload hook files: out of memory; keeping the last ones", .{});
            return;
        }
        if (free_old) {
            const finished = old.?;
            finished.snapshot.deinit(self.alloc);
            self.alloc.destroy(finished);
        }
    }

    /// Points the runtime at another workspace; the next refresh reloads.
    pub fn setWorkspace(self: *Runtime, workspace_root: []const u8) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, workspace_root);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const old = self.workspace_root;
        self.workspace_root = copy;
        self.dirty = true;
        self.mutex.unlock(io);
        self.alloc.free(old);
    }

    /// Whether any builtin or runnable hook listens for this event.
    pub fn wants(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8, trust_required: bool) bool {
        if (!self.enabled) return builtinWants(self.builtins, name);

        const shared = self.acquire() orelse return builtinWants(self.builtins, name);
        defer self.release(shared);

        const runnable = shared.snapshot.runnable(self.alloc, trust_required) catch {
            debug_trace.logf("hooks", "could not list runnable hooks: out of memory", .{});
            return true;
        };
        defer self.alloc.free(runnable);

        var engine = hooks.Engine{ .host = self.native.host(), .builtins = self.builtins };
        return engine.wants(runnable, name, match_value);
    }

    /// Whether an enabled hook the person trusted, or one that changed since, listens for this event, so a run would
    /// wait for its answer; a changed hook answers `changed`, which can deny. Builtins are left out,
    /// since they never wait. Reuses the matching in `Engine.countMatching`, as `countWaiting` does.
    pub fn hasTrustedMatch(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8) std.mem.Allocator.Error!bool {
        if (!self.enabled) return false;
        const shared = self.acquire() orelse return false;
        defer self.release(shared);
        const trusted = try shared.snapshot.runnable(self.alloc, true);
        defer self.alloc.free(trusted);
        return hooks.Engine.countMatching(trusted, name, match_value) > 0;
    }

    /// How many hooks that fit this event wait for trust: they match, and a run that needs trust skips
    /// them. Zero when hooks are off or nothing is loaded.
    pub fn countWaiting(self: *Runtime, name: hooks.EventName, match_value: ?[]const u8) std.mem.Allocator.Error!usize {
        const shared = if (self.enabled) self.acquire() else null;
        defer if (shared) |value| self.release(value);
        const value = shared orelse return 0;

        const all = try value.snapshot.runnable(self.alloc, false);
        defer self.alloc.free(all);
        const trusted = try value.snapshot.runnable(self.alloc, true);
        defer self.alloc.free(trusted);
        return hooks.Engine.countMatching(all, name, match_value) - hooks.Engine.countMatching(trusted, name, match_value);
    }

    /// Runs every builtin and runnable hook for `ev` and merges their answers.
    /// Null when nothing listens. The caller owns the outcome, allocated with `alloc`.
    pub fn dispatch(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!?hooks.Outcome {
        return self.dispatchOn(alloc, ev, trust_required, cancel, self.native.host());
    }

    /// `dispatch` through `host`, which starts the hook processes. The exit path passes an `ExitBudget` host.
    ///
    /// Every hook fx runs, a user's or a builtin, in the foreground or the background, runs here. So once a
    /// close saved the turns, no hook runs: each dispatch holds here, before it takes any lock, until the
    /// closer ends fx (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
    fn dispatchOn(
        self: *Runtime,
        alloc: std.mem.Allocator,
        ev: hooks.Event,
        trust_required: bool,
        cancel: ?*const std.atomic.Value(bool),
        host: hooks.Host,
    ) std.mem.Allocator.Error!?hooks.Outcome {
        close_latch.holdWhileClosing("hook");
        const shared = if (self.enabled) self.acquire() else null;
        defer if (shared) |value| self.release(value);

        var runnable: []*const hooks.config.Hook = &.{};
        var allocated = false;
        if (shared) |value| {
            runnable = try value.snapshot.runnable(alloc, trust_required);
            allocated = true;
        }
        defer if (allocated) alloc.free(runnable);

        var gate = TrustGate{
            .inner = host,
            .snapshot = if (shared) |value| &value.snapshot else null,
            .trust_required = trust_required,
        };
        var engine = hooks.Engine{ .host = gate.host(), .builtins = self.builtins };
        if (!engine.wants(runnable, ev.name, ev.match_value)) return null;
        const outcome = try engine.run(alloc, runnable, ev, cancel);
        // Background runs come through here too, so one call logs both.
        if (outcome.ran > 0 or outcome.changed > 0) self.logRun(ev, &outcome);
        return outcome;
    }

    /// Appends one line for a run where a user hook ran. It takes only `log_mutex`, never `mutex`,
    /// so a slow disk cannot hold up the registry. A failure drops the line and traces why.
    fn logRun(self: *Runtime, ev: hooks.Event, outcome: *const hooks.Outcome) void {
        const home = self.home orelse {
            debug_trace.logf("hooks", "dropped hook run log line: no home directory", .{});
            return;
        };
        const line = runLogLine(self.alloc, ev, outcome) catch |err| {
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(line);

        const io = io_mod.getIo();
        self.log_mutex.lockUncancelable(io);
        defer self.log_mutex.unlock(io);
        appendRunLog(self.alloc, home, line) catch |err| {
            if (err == error.TrustFileBusy) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=busy", .{line.len});
                return;
            }
            if (err == error.DurablePathUnsafe) {
                debug_trace.logf("hooks", "dropped kind=run log line bytes={d} reason=not a regular file", .{line.len});
                return;
            }
            debug_trace.logf("hooks", "dropped hook run log line: {s}", .{@errorName(err)});
        };
    }

    /// Runs the hooks for an observe-only event as a background `std.Io` task and returns at once. The
    /// outcome is not used; its notices are traced. `deinit` waits for every run started here.
    pub fn dispatchDetached(self: *Runtime, ev: hooks.Event, trust_required: bool) void {
        if (!self.wants(ev.name, ev.match_value, trust_required)) return;
        const label = ev.name.fileName();

        // The exit check, the cap, and the group call share one lock hold. `deinit` sets `exiting` under the same
        // lock before it awaits the group, so every run this call starts is one that `deinit` waits for.
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.exiting.load(.acquire)) {
            debug_trace.logf("hooks", "dropped background {s} hooks: the runtime is exiting", .{label});
            return;
        }
        if (self.detached_running >= max_detached_runs) {
            debug_trace.logf("hooks", "dropped kind=background hook run event={s} bytes={d} reason=too many running", .{ label, eventBytes(ev) });
            return;
        }

        // The job copies every string the event borrows, so the caller's buffers may go away.
        const job = self.alloc.create(DetachedJob) catch {
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.arena = std.heap.ArenaAllocator.init(self.alloc);
        job.event = copyEvent(job.arena.allocator(), ev) catch {
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: out of memory", .{label});
            return;
        };
        job.trust_required = trust_required;

        // The count is taken before the task starts, so the cap sees this run. A task that cannot start is
        // dropped the way a failed spawn was: its copies are freed, and the run is traced.
        self.detached_running += 1;
        self.detached_group.concurrent(io, detachedMain, .{ self, job }) catch |err| {
            self.detached_running -= 1;
            job.arena.deinit();
            self.alloc.destroy(job);
            debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
            return;
        };
    }

    /// Waits until every background run started by `dispatchDetached` has finished.
    pub fn waitDetached(self: *Runtime) void {
        // Only a task that is itself cancelled gets error.Canceled from `await`, and this caller is never one.
        self.detached_group.await(io_mod.getIo()) catch {};
    }

    /// Keeps `note` for the session's next turn only. It works whether or not the session has had a
    /// turn yet. The note is cut to the text limit, with a trace when it is cut.
    pub fn queueSessionNote(self: *Runtime, session_id: []const u8, note: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(note, hooks.limits.text_chars);
        if (cut.was_cut) debug_trace.logf("hooks", "note for {s} cut to {d} characters", .{ session_id, hooks.limits.text_chars });
        const owned_id = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_id);
        const owned_text = try self.alloc.dupe(u8, cut.text);
        errdefer self.alloc.free(owned_text);

        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.pending_notes.items.len >= max_pending_notes) {
            self.alloc.free(owned_id);
            self.alloc.free(owned_text);
            debug_trace.logf("hooks", "dropped kind=queued hook note bytes={d} reason=queue full", .{note.len});
            return;
        }
        try self.pending_notes.append(self.alloc, .{ .session_id = owned_id, .text = owned_text });
    }

    /// Takes every note queued for `session_id`, joined by a blank line in the order they were
    /// queued. Null when there are none. The taken notes leave the queue, so each reaches one turn.
    pub fn takeSessionNotes(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        // The text is built before any note leaves the queue, so an allocation failure keeps them all.
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(alloc);
        var found = false;
        for (self.pending_notes.items) |note| {
            if (!std.mem.eql(u8, note.session_id, session_id)) continue;
            if (found) try joined.appendSlice(alloc, "\n\n");
            try joined.appendSlice(alloc, note.text);
            found = true;
        }
        if (!found) {
            joined.deinit(alloc);
            return null;
        }
        const text = try joined.toOwnedSlice(alloc);
        _ = self.removeSessionNotesLocked(session_id);
        return text;
    }

    /// The answer the session's InstructionsLoaded hooks gave for `path` at `stamp`, or null when none
    /// was given at that stamp. A changed stamp is no answer, so the file is asked again.
    pub fn instructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64) ?bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            return if (decision.stamp == stamp) decision.allow else null;
        }
        return null;
    }

    /// Remembers the answer for `path` in `session_id` at `stamp`. A new stamp for the same path
    /// replaces the answer kept for it.
    pub fn rememberInstructionDecision(self: *Runtime, session_id: []const u8, path: []const u8, stamp: u64, allow: bool) std.mem.Allocator.Error!void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.instruction_decisions.items) |*decision| {
            if (!std.mem.eql(u8, decision.session_id, session_id)) continue;
            if (!std.mem.eql(u8, decision.path, path)) continue;
            decision.stamp = stamp;
            decision.allow = allow;
            return;
        }
        const owned_session = try self.alloc.dupe(u8, session_id);
        errdefer self.alloc.free(owned_session);
        const owned_path = try self.alloc.dupe(u8, path);
        errdefer self.alloc.free(owned_path);
        try self.instruction_decisions.append(self.alloc, .{
            .session_id = owned_session,
            .path = owned_path,
            .stamp = stamp,
            .allow = allow,
        });
        if (self.instruction_decisions.items.len > max_instruction_decisions) {
            const oldest = self.instruction_decisions.orderedRemove(0);
            debug_trace.logf("hooks", "dropped kind=instruction answer bytes={d} reason=cache full", .{oldest.path.len});
            freeInstructionDecision(self.alloc, oldest);
        }
    }

    /// Removes and frees the queued notes for `session_id`. Returns how many. Caller holds `mutex`.
    fn removeSessionNotesLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.pending_notes.items.len) {
            if (std.mem.eql(u8, self.pending_notes.items[index].session_id, session_id)) {
                freePendingNote(self.alloc, self.pending_notes.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    /// Removes and frees the instruction answers for `session_id`. Returns how many. Caller holds `mutex`.
    fn removeInstructionDecisionsLocked(self: *Runtime, session_id: []const u8) usize {
        var removed: usize = 0;
        var index: usize = 0;
        while (index < self.instruction_decisions.items.len) {
            if (std.mem.eql(u8, self.instruction_decisions.items[index].session_id, session_id)) {
                freeInstructionDecision(self.alloc, self.instruction_decisions.orderedRemove(index));
                removed += 1;
            } else {
                index += 1;
            }
        }
        return removed;
    }

    /// Drops what an ended session left here: its queued notes and its instruction answers.
    /// Caller holds `mutex`. Traces the counts when anything was dropped.
    fn dropSessionStateLocked(self: *Runtime, session_id: []const u8) void {
        const notes = self.removeSessionNotesLocked(session_id);
        const decisions = self.removeInstructionDecisionsLocked(session_id);
        if (notes + decisions > 0) {
            debug_trace.logf("hooks", "ended session dropped {d} queued notes and {d} instruction answers", .{ notes, decisions });
        }
    }

    /// Frees the answers InstructionsLoaded hooks gave. Only `deinit` calls it, after the background runs finish.
    fn freeInstructionDecisions(self: *Runtime) void {
        for (self.instruction_decisions.items) |decision| freeInstructionDecision(self.alloc, decision);
        self.instruction_decisions.deinit(self.alloc);
    }

    /// Frees the notes that nothing took. Only `deinit` calls it, after the background runs finish.
    fn freePendingNotes(self: *Runtime) void {
        for (self.pending_notes.items) |note| freePendingNote(self.alloc, note);
        self.pending_notes.deinit(self.alloc);
    }

    /// The hook files whose hooks wait for trust or changed since the person approved them, for the notices. Empty when
    /// hooks are off, nothing is loaded, or the trust file was refused (a problem says so). Runs no hook.
    pub fn heldHooks(self: *Runtime, arena: std.mem.Allocator) std.mem.Allocator.Error!Held {
        if (!self.enabled) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        const snapshot = &shared.snapshot;
        if (snapshot.trust_refused) return .{};
        var held: Held = .{ .waiting_hooks = snapshot.countInState(.waits_for_trust) };
        var waiting: collections.List([]const u8) = .empty;
        var changed_files: collections.List([]const u8) = .empty;
        for (snapshot.hooks, 0..) |_, index| {
            if (snapshot.disabled[index]) continue;
            const list = switch (snapshot.stateOf(index)) {
                .runs => continue,
                .waits_for_trust => &waiting,
                .changed => &changed_files,
            };
            const shown = try loader.shownName(arena, snapshot.sources[index], snapshot.workspace_root);
            if (!containsText(list.items, shown)) try list.append(arena, shown);
        }
        held.waiting_files = waiting.items;
        held.changed_files = changed_files.items;
        return held;
    }

    /// Records `key`, the held-hooks notice built for this turn, as the one the person was last told, and returns
    /// whether it is new: not 0 and not the one told before. A key of 0 (nothing held) clears the record, so hooks
    /// held again later are told again. The empty id is the key of a turn with no session (`--no-save`): no session
    /// has it, since `session_layout.validateSessionId` refuses an empty id. A session that did not start here is
    /// never told. Changes only under `mutex`, and runs no hook.
    pub fn heldNoticeDue(self: *Runtime, session_id: []const u8, key: u64) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const told: *u64 = if (session_id.len == 0) &self.process_held_notice_key else blk: {
            const index = self.sessionIndexLocked(session_id) orelse return false;
            break :blk &self.sessions.items[index].held_notice_key;
        };
        const was = told.*;
        told.* = key;
        return key != 0 and key != was;
    }

    pub fn summary(self: *Runtime) Summary {
        if (!self.enabled) return .{};
        const shared = self.acquire() orelse return .{};
        defer self.release(shared);
        return .{
            .hooks = shared.snapshot.hooks.len,
            .pending = shared.snapshot.countInState(.waits_for_trust),
            .problems = shared.snapshot.problems.len,
            .disabled = shared.snapshot.disabledCount(),
        };
    }

    /// Records that `info.session_id` started in this process. True only the first time for an id.
    pub fn beginSession(self: *Runtime, info: SessionInfo) std.mem.Allocator.Error!bool {
        const entry = try copySession(self.alloc, info);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        if (self.sessionIndexLocked(info.session_id) != null) {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return false;
        }
        self.sessions.append(self.alloc, entry) catch |err| {
            self.mutex.unlock(io);
            freeSession(self.alloc, entry);
            return err;
        };
        self.mutex.unlock(io);
        return true;
    }

    /// Keeps `context` as the session's start context, cut to the text limit. A session that did not
    /// start here gets no context, and the drop is traced.
    pub fn setSessionContext(self: *Runtime, session_id: []const u8, context: []const u8) std.mem.Allocator.Error!void {
        const cut = hooks.limits.cutChars(context, hooks.limits.text_chars);
        if (cut.was_cut) debug_trace.logf("hooks", "session context for {s} cut to {d} characters", .{ session_id, hooks.limits.text_chars });
        const copy = try self.alloc.dupe(u8, cut.text);
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            self.alloc.free(copy);
            debug_trace.logf("hooks", "dropped session context: {s} did not start in this process", .{session_id});
            return;
        };
        const old = self.sessions.items[index].context;
        self.sessions.items[index].context = copy;
        self.mutex.unlock(io);
        if (old) |text| self.alloc.free(text);
    }

    /// A copy, in `alloc`, of the session's start context; null when it has none.
    pub fn sessionContext(self: *Runtime, alloc: std.mem.Allocator, session_id: []const u8) std.mem.Allocator.Error!?[]u8 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const index = self.sessionIndexLocked(session_id) orelse return null;
        const text = self.sessions.items[index].context orelse return null;
        return try alloc.dupe(u8, text);
    }

    /// Ends a session that started here: removes it and what it left in the queued notes and the
    /// instruction answers, runs its SessionEnd hooks with `reason`, and frees it. An exit runs them under
    /// the exit budget and waits for them; any other reason (a switch) runs them in the background and returns
    /// at once. An unknown session does nothing.
    pub fn endSession(self: *Runtime, session_id: []const u8, reason: []const u8) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        const index = self.sessionIndexLocked(session_id) orelse {
            self.mutex.unlock(io);
            return;
        };
        const entry = self.sessions.swapRemove(index);
        self.dropSessionStateLocked(session_id);
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        self.finishSession(entry, project_dir, reason, self.exitDeadline(reason));
    }

    /// Ends every session still open, with reason "exit". The list and the workspace copy are taken
    /// under the lock; the hooks run after it is released.
    fn endOpenSessions(self: *Runtime) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        var open = self.sessions;
        self.sessions = .empty;
        const project_dir = self.alloc.dupe(u8, self.workspace_root);
        self.mutex.unlock(io);
        defer if (project_dir) |text| self.alloc.free(text) else |_| {};
        defer open.deinit(self.alloc);
        // One deadline for all of them, so exit with many open sessions still waits at most one budget.
        const deadline = self.exitDeadline("exit");
        for (open.items) |entry| self.finishSession(entry, project_dir, "exit", deadline);
    }

    /// Runs SessionEnd for an ended session, then frees it. `project_dir` is the workspace copy the caller
    /// made under the lock; it is borrowed here.
    /// `deadline` is the exit budget's end on the awake clock, or null when the session does not end at exit, in
    /// which case the hooks run in the background.
    fn finishSession(self: *Runtime, entry: SessionEntry, project_dir: std.mem.Allocator.Error![]u8, reason: []const u8, deadline: ?i64) void {
        defer freeSession(self.alloc, entry);
        // Subagent sessions end with SubagentStop, not SessionEnd.
        if (entry.info.surface == .subagent) return;
        if (!self.enabled) return;
        const project = project_dir catch |err| {
            debug_trace.logf("hooks", "dropped SessionEnd hooks for {s}: {s}", .{ entry.info.session_id, @errorName(err) });
            return;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const fields = [_]hooks.Field{.{ .key = "reason", .value = .{ .string = reason } }};
        const event = hooks.Event{
            .name = .session_end,
            .scope = .{
                .surface = entry.info.surface,
                .session_id = entry.info.session_id,
                .cwd = entry.info.cwd,
                .project_dir = project,
                .permission_mode = entry.info.permission_mode,
            },
            .match_value = reason,
            .fields = &fields,
        };
        // A switch is not an exit, so its hooks run on a background thread and the caller returns at once (R2.1).
        // `dispatchDetached` copies the event before it returns, so `project` and the arena may go away after it.
        if (deadline == null) {
            self.dispatchDetached(event, entry.info.trust_required);
            return;
        }
        // Only an exit reaches here: the early return above took every other end, so the deadline is set.
        var budget = ExitBudget{ .inner = self.native.host(), .deadline_ms = deadline.? };
        const outcome = self.dispatchOn(arena.allocator(), event, entry.info.trust_required, null, budget.host()) catch |err| {
            debug_trace.logf("hooks", "dropped SessionEnd hooks for {s}: {s}", .{ entry.info.session_id, @errorName(err) });
            return;
        };
        // No surface can show a notice once its session has ended, so each notice is traced instead.
        if (outcome) |value| {
            for (value.notices) |notice| debug_trace.logf("hooks", "SessionEnd notice for {s}: kind={s} bytes={d}", .{ entry.info.session_id, @tagName(notice.kind), notice.text.len });
        }
    }

    /// The index of the session with this id. The caller holds `mutex`.
    fn sessionIndexLocked(self: *const Runtime, session_id: []const u8) ?usize {
        for (self.sessions.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.info.session_id, session_id)) return index;
        }
        return null;
    }

    fn acquire(self: *Runtime) ?*Shared {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const shared = self.current orelse return null;
        shared.refs += 1;
        return shared;
    }

    fn release(self: *Runtime, shared: *Shared) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        shared.refs -= 1;
        const free_now = shared.refs == 0 and shared != self.current;
        self.mutex.unlock(io);
        if (free_now) {
            shared.snapshot.deinit(self.alloc);
            self.alloc.destroy(shared);
        }
    }
};

/// One background run: its event, with every string the event borrows copied into `arena`.
const DetachedJob = struct {
    arena: std.heap.ArenaAllocator,
    event: hooks.Event,
    trust_required: bool,
};

/// The background thread's body. Runs one job's hooks, traces their notices, and releases the job.
/// The run log is kept at most about this size. Past it, the log moves to `hooks.jsonl.1` before the next line.
const run_log_max_bytes: u64 = 1024 * 1024;
const run_log_name = "hooks.jsonl";
/// How long a run log line waits for the log lock. Zero means one try, and a busy log drops the
/// line with a trace. A hook run can happen on the UI loop, which never waits on another process.
const run_log_lock_wait_ms: u32 = 0;
const run_log_old_name = "hooks.jsonl.1";
/// How many characters of a decision's reason one log line keeps.
const run_log_reason_chars: usize = 200;

/// `<profile>/logs/hooks.jsonl`: one JSON line for each event where at least one user hook ran.
pub fn logPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_name });
}

/// `<profile>/logs/hooks.jsonl.1`: the older run log, moved aside when the current one reached the cap.
pub fn oldLogPath(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    return std.Io.Dir.path.join(alloc, &.{ dir, run_log_old_name });
}

/// One JSON line for a run: when it happened, the event and match, what decided it, the hooks that changed since they
/// were trusted and did not start, and how many notices.
fn runLogLine(alloc: std.mem.Allocator, ev: hooks.Event, outcome: *const hooks.Outcome) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const w = &out.writer;
    try fmt_rt.print(w, "{{\"time_ms\":{d},\"event\":", .{io_mod.milliTimestamp()});
    try text_utils.writeJsonCompact(ev.name.fileName(), w);
    try w.writeAll(",\"match\":");
    try writeOptionalJsonText(w, ev.match_value);
    try fmt_rt.print(w, ",\"surface\":\"{s}\",\"session_id\":", .{@tagName(ev.scope.surface)});
    try writeOptionalJsonText(w, ev.scope.session_id);
    // A cancelled run has no decision of its own: fx stopped its hooks, and a block on failure is not a deny.
    const decided = !outcome.cancelled;
    const decision: []const u8 = if (decided) outcome.decisionName() else "cancelled";
    const decider: ?[]const u8 = if (decided) outcome.decided_by else null;
    const reason: ?[]const u8 = if (decided) outcome.reason else null;
    try fmt_rt.print(w, ",\"ran\":{d},\"decision\":\"{s}\",\"decided_by\":", .{ outcome.ran, decision });
    try writeOptionalJsonText(w, decider);
    try w.writeAll(",\"reason\":");
    if (reason) |text| {
        try text_utils.writeJsonCompact(hooks.limits.cutChars(text, run_log_reason_chars).text, w);
    } else {
        try w.writeAll("null");
    }
    try w.writeAll(",\"changed\":[");
    var first_changed = true;
    for (outcome.notices) |notice| {
        if (notice.kind != .changed) continue;
        if (!first_changed) try w.writeAll(",");
        first_changed = false;
        try text_utils.writeJsonCompact(notice.hook_id, w);
    }
    try fmt_rt.print(w, "],\"notices\":{d}}}\n", .{outcome.notices.len});
    return try out.toOwnedSlice();
}

/// Writes a string as JSON, or `null` when it is absent.
fn writeOptionalJsonText(writer: *std.Io.Writer, text: ?[]const u8) !void {
    if (text) |value| {
        try text_utils.writeJsonCompact(value, writer);
    } else {
        try writer.writeAll("null");
    }
}

/// Appends `line` to the run log in the profile. When the log is past the cap, it moves to `hooks.jsonl.1`
/// first, replacing the older file. A failed move skips the line, so the cap always holds.
fn appendRunLog(alloc: std.mem.Allocator, home: []const u8, line: []const u8) !void {
    const io = io_mod.getIo();
    const dir = try profile_paths.logsDir(alloc, home);
    defer alloc.free(dir);
    try io_mod.makeDirRecursive(dir);
    const log_path = try std.Io.Dir.path.join(alloc, &.{ dir, run_log_name });
    defer alloc.free(log_path);

    // One lock covers the size check, the move to the old file, and the append, so
    // two fx processes never rotate or write the log at the same time. `log_mutex`
    // already keeps the threads of this process apart.
    const lock = try trust.lockWriters(alloc, log_path, run_log_lock_wait_ms);
    defer lock.release();

    if (runLogTooLarge(io, log_path)) {
        const old_path = try std.Io.Dir.path.join(alloc, &.{ dir, run_log_old_name });
        defer alloc.free(old_path);
        try std.Io.Dir.renameAbsolute(log_path, old_path, io);
    }
    // The append open never waits on a FIFO. A log that is not a regular file fails with DurablePathUnsafe.
    var file = try io_mod.openRegularFileForAppendAbsolute(log_path, .follow);
    defer file.close(io);
    _ = std.c.lseek(file.handle, 0, std.posix.SEEK.END);
    try file.writeStreamingAll(io, line);
}

/// Whether the run log is past the cap. A log that cannot be read is treated as small, and the append decides.
fn runLogTooLarge(io: std.Io, path: []const u8) bool {
    // A stat never opens the file, so a FIFO here cannot block fx.
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.size > run_log_max_bytes;
}

/// The bytes of text an event carries: its match value, and each field's key and text. A trace reports
/// this size for a dropped event, never the text.
fn eventBytes(ev: hooks.Event) usize {
    var total: usize = if (ev.match_value) |value| value.len else 0;
    for (ev.fields) |field| {
        total += field.key.len;
        total += switch (field.value) {
            .string, .json => |text| text.len,
            else => 0,
        };
    }
    return total;
}

/// Caps the hook processes of one exit's SessionEnd runs at a shared deadline (R2.5). A process that would
/// start after the deadline does not start, and one that runs past it is stopped there. The engine reaches
/// processes only through `Host.run_process`, so this host wraps the native one and changes no engine code.
const ExitBudget = struct {
    inner: hooks.Host,
    /// The awake-clock time, in milliseconds, when the budget ends.
    deadline_ms: i64,

    fn host(self: *ExitBudget) hooks.Host {
        return .{ .ctx = self, .run_process = runProcess, .now_ms = nowMs, .trace = trace };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        const left_ms = self.deadline_ms - awakeMs();
        if (left_ms <= 0) {
            debug_trace.logf("hooks", "dropped kind=session end hook bytes={d} reason=exit budget spent", .{process.argvBytes(request.argv)});
            return .timed_out;
        }
        var capped = request;
        capped.timeout_ms = @intCast(@min(left_ms, request.timeout_ms));
        return self.inner.run_process(self.inner.ctx, alloc, capped);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        return self.inner.now_ms(self.inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *ExitBudget = @ptrCast(@alignCast(ctx));
        self.inner.trace(self.inner.ctx, line);
    }
};

/// Checks each hook right before the engine starts its process (`loader.stateNow`): a hook whose folder lost its trust
/// waits and does not start, and a hook whose approved file changed does not start either, and denies on an event that
/// can deny. The engine asks through `Host`, so this host wraps the one it was given and changes no engine code, as
/// `ExitBudget` does. A run that does not need trust, such as a person's `fx hook test`, is not gated: the person asked
/// for that hook, so it runs. (`tests/tla/hooks/FolderTrust.tla` CheckBeforeRun.)
const TrustGate = struct {
    inner: hooks.Host,
    /// The snapshot this run uses, which says which source each hook came from. Null when there is none.
    snapshot: ?*const loader.Snapshot,
    /// Whether this run needs trust, so a hook that does not run now must not start. False for a person's
    /// `fx hook test`.
    trust_required: bool,

    fn host(self: *TrustGate) hooks.Host {
        return .{
            .ctx = self,
            .run_process = runProcess,
            .now_ms = nowMs,
            .trace = trace,
            .hook_gate = if (self.snapshot != null and self.trust_required) &hookGate else null,
        };
    }

    fn runProcess(
        ctx: *anyopaque,
        alloc: std.mem.Allocator,
        request: hooks.host.ProcessRequest,
    ) std.mem.Allocator.Error!hooks.host.ProcessResult {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return self.inner.run_process(self.inner.ctx, alloc, request);
    }

    fn nowMs(ctx: *anyopaque) u64 {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return self.inner.now_ms(self.inner.ctx);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        self.inner.trace(self.inner.ctx, line);
    }

    fn hookGate(ctx: *anyopaque, alloc: std.mem.Allocator, hook: *const hooks.config.Hook) std.mem.Allocator.Error!hooks.host.Gate {
        const self: *TrustGate = @ptrCast(@alignCast(ctx));
        return gateNow(alloc, self.snapshot.?, hook);
    }
};

/// What `hook` may do now, from its source as the files are on disk now. A hook that is not in the snapshot waits.
fn gateNow(alloc: std.mem.Allocator, snapshot: *const loader.Snapshot, hook: *const hooks.config.Hook) std.mem.Allocator.Error!hooks.host.Gate {
    const index = for (snapshot.hooks, 0..) |candidate, position| {
        if (candidate == hook) break position;
    } else return .waits;
    return switch (try loader.stateNow(alloc, snapshot, snapshot.hook_file_of[index])) {
        .runs => .run,
        .waits_for_trust => .waits,
        .changed => .changed,
    };
}

fn containsText(items: []const []const u8, wanted: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, wanted)) return true;
    }
    return false;
}

/// The awake clock in milliseconds: the clock process.zig waits on, so a budget and a timeout agree.
fn awakeMs() i64 {
    return std.Io.Clock.awake.now(io_mod.getIo()).toMilliseconds();
}

fn detachedMain(self: *Runtime, job: *DetachedJob) void {
    const io = io_mod.getIo();
    const label = job.event.name.fileName();
    defer {
        job.arena.deinit();
        self.alloc.destroy(job);
        self.mutex.lockUncancelable(io);
        self.detached_running -= 1;
        self.mutex.unlock(io);
    }

    var run_arena = std.heap.ArenaAllocator.init(self.alloc);
    defer run_arena.deinit();
    // The exit cancels a background run (see `deinit`), so exit does not wait out the hook's timeout.
    const maybe_outcome = self.dispatch(run_arena.allocator(), job.event, job.trust_required, &self.exiting) catch |err| {
        debug_trace.logf("hooks", "dropped background {s} hooks: {s}", .{ label, @errorName(err) });
        return;
    };
    const outcome = maybe_outcome orelse return;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
}

/// Copies every string an event borrows, so the copy does not depend on the caller's memory.
fn copyEvent(alloc: std.mem.Allocator, ev: hooks.Event) std.mem.Allocator.Error!hooks.Event {
    const fields = try alloc.alloc(hooks.Field, ev.fields.len);
    for (ev.fields, fields) |source, *target| {
        target.* = .{ .key = try alloc.dupe(u8, source.key), .value = try copyValue(alloc, source.value) };
    }
    return .{
        .name = ev.name,
        .scope = .{
            .surface = ev.scope.surface,
            .session_id = try dupeOptional(alloc, ev.scope.session_id),
            .chat_session_id = try dupeOptional(alloc, ev.scope.chat_session_id),
            .agent = try dupeOptional(alloc, ev.scope.agent),
            .turn_id = ev.scope.turn_id,
            .subagent_id = ev.scope.subagent_id,
            .cwd = try alloc.dupe(u8, ev.scope.cwd),
            .project_dir = try alloc.dupe(u8, ev.scope.project_dir),
            .permission_mode = try alloc.dupe(u8, ev.scope.permission_mode),
            .transcript_path = try dupeOptional(alloc, ev.scope.transcript_path),
        },
        .match_value = try dupeOptional(alloc, ev.match_value),
        .fields = fields,
    };
}

fn copyValue(alloc: std.mem.Allocator, value: hooks.Value) std.mem.Allocator.Error!hooks.Value {
    return switch (value) {
        .string => |text| .{ .string = try alloc.dupe(u8, text) },
        .json => |text| .{ .json = try alloc.dupe(u8, text) },
        .boolean, .integer, .null_value => value,
    };
}

fn dupeOptional(alloc: std.mem.Allocator, text: ?[]const u8) std.mem.Allocator.Error!?[]u8 {
    const value = text orelse return null;
    return try alloc.dupe(u8, value);
}

/// Copies a session's strings, so the registry owns them.
fn copySession(alloc: std.mem.Allocator, info: SessionInfo) std.mem.Allocator.Error!SessionEntry {
    const session_id = try alloc.dupe(u8, info.session_id);
    errdefer alloc.free(session_id);
    const cwd = try alloc.dupe(u8, info.cwd);
    errdefer alloc.free(cwd);
    const permission_mode = try alloc.dupe(u8, info.permission_mode);
    errdefer alloc.free(permission_mode);
    return .{ .info = .{
        .session_id = session_id,
        .surface = info.surface,
        .cwd = cwd,
        .permission_mode = permission_mode,
        .trust_required = info.trust_required,
    } };
}

fn freeInstructionDecision(alloc: std.mem.Allocator, decision: InstructionDecision) void {
    alloc.free(decision.session_id);
    alloc.free(decision.path);
}

fn freePendingNote(alloc: std.mem.Allocator, note: PendingNote) void {
    alloc.free(note.session_id);
    alloc.free(note.text);
}

fn freeSession(alloc: std.mem.Allocator, entry: SessionEntry) void {
    alloc.free(entry.info.session_id);
    alloc.free(entry.info.cwd);
    alloc.free(entry.info.permission_mode);
    if (entry.context) |text| alloc.free(text);
}

fn builtinWants(builtins: []const hooks.Builtin, name: hooks.EventName) bool {
    for (builtins) |builtin| {
        if (builtin.events.contains(name)) return true;
    }
    return false;
}

/// Copies the two paths under the caller's lock. Sets both outputs only on success.
fn copyPaths(
    alloc: std.mem.Allocator,
    home: ?[]const u8,
    workspace_root: []const u8,
    home_out: *?[]u8,
    root_out: *?[]u8,
) std.mem.Allocator.Error!void {
    if (home) |path| {
        const copied_home = try alloc.dupe(u8, path);
        root_out.* = alloc.dupe(u8, workspace_root) catch |err| {
            alloc.free(copied_home);
            return err;
        };
        home_out.* = copied_home;
    } else {
        root_out.* = try alloc.dupe(u8, workspace_root);
    }
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
        self.* = undefined;
    }
};

fn writeFixture(alloc: std.mem.Allocator, file_path: []const u8, text: []const u8) !void {
    try io_mod.writeFileAtomic(alloc, file_path, text);
    try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
}

fn writeProject(alloc: std.mem.Allocator, fixture: *const Fixture, text: []const u8) !void {
    try fixture.tmp.dir.createDirPath(io_mod.getIo(), "workspace/.fx");
    const file_path = try std.Io.Dir.path.join(alloc, &.{ fixture.workspace, ".fx/hooks.json" });
    defer alloc.free(file_path);
    try writeFixture(alloc, file_path, text);
}

const DispatchJob = struct {
    runtime: *Runtime,
    event: hooks.Event,
    failures: usize = 0,

    fn run(self: *DispatchJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            var outcome = self.runtime.dispatch(std.testing.allocator, self.event, false, null) catch {
                self.failures += 1;
                continue;
            };
            if (outcome) |*value| value.deinit(std.testing.allocator);
        }
    }
};

const RefreshJob = struct {
    runtime: *Runtime,
    fixture: *const Fixture,

    fn run(self: *RefreshJob) void {
        var index: usize = 0;
        while (index < 10) : (index += 1) {
            // A round whose text or write fails is skipped: the other rounds still race the refresh.
            const text = std.testing.allocator.print(
                "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"exit 0 # {d}\"}}]}}]}}}}",
                .{index},
            ) catch continue;
            defer std.testing.allocator.free(text);
            writeProject(std.testing.allocator, self.fixture, text) catch continue;
            self.runtime.refresh();
        }
    }
};
