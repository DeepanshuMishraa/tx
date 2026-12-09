const std = @import("std");
const compaction_progress = @import("compaction_progress.zig");

/// Process-local identity, distinct from a turn: one turn can compact repeatedly.
pub const OperationId = enum(u64) { _ };
pub const Origin = enum { manual, automatic, provider_overflow };
pub const Stage = enum { preparation, summary, publication };
pub const Publication = enum { not_published, committed, uncertain };
pub const Outcome = enum { succeeded, no_op, busy, cancelled, failed };

pub const Feedback = struct {
    outcome: Outcome,
    stage: Stage = .preparation,
    publication: Publication = .not_published,
    /// Deliberately retains the original erased host/provider error, not text.
    err: ?anyerror = null,
    /// `/compact` on a model whose provider writes the compaction block: the
    /// compaction runs right before the next message is sent, the one request
    /// tx can send to the provider exactly as before.
    scheduled: bool = false,
    /// A PreCompact hook stopped the compaction, and its own notice already says why,
    /// so the activity shows no text of its own and no row.
    stopped_by_hook: bool = false,
};

pub fn failure(err: anyerror, stage: Stage, cancelled: bool) Feedback {
    return .{
        .outcome = if (err == error.NothingToCompact)
            .no_op
        else if (err == error.Cancelled or (cancelled and err == error.Aborted))
            .cancelled
        else
            .failed,
        .stage = stage,
        .publication = if (err == error.SessionPersistenceUncertain) .uncertain else .not_published,
        .err = err,
    };
}

/// Carried only along the error return that actually escaped compaction.
/// It is not inferred from a previous failed operation or from error text.
pub const ErrorProvenance = struct {
    operation_id: OperationId,
    turn_id: ?u64,
    err: anyerror,
};

pub const Phase = union(enum) {
    preparing,
    running: Stage,
    stopping: Stage,
    terminal: Feedback,
};

pub const Operation = struct {
    id: OperationId,
    turn_id: ?u64,
    origin: Origin,
    phase: Phase = .preparing,
    /// The start of the activity row's own clock, whatever the origin.
    /// Manual admission resets it when queued.
    started_at_ms: i64,
    expires_at_ms: ?i64 = null,
    /// When the operation settled; 0 while it runs.
    settled_at_ms: i64 = 0,
    /// How far the summary has come: its requests' waits and its notes' count.
    progress: compaction_progress.Progress = .{},
    dismissed: bool = false,

    pub fn visible(self: Operation, now_ms: i64) bool {
        if (self.dismissed) return false;
        if (self.expires_at_ms) |expiry| if (now_ms >= expiry) return false;
        return switch (self.phase) {
            .terminal => |feedback| feedback.outcome != .succeeded and !feedback.stopped_by_hook,
            .preparing, .running, .stopping => true,
        };
    }

    pub fn active(self: Operation) bool {
        return self.phase != .terminal;
    }

    pub fn stage(self: Operation) Stage {
        return switch (self.phase) {
            .preparing => .preparation,
            .running, .stopping => |value| value,
            .terminal => |feedback| feedback.stage,
        };
    }

    /// The number on the row: 0 while it prepares, the estimate of how far
    /// the summary has come while the model works on it, and 100 while tx
    /// saves it (`tests/tla/compaction_progress/CompactionProgress.tla`
    /// FullOnlyWhenSaving). Null when the row shows no number.
    pub fn percent(self: Operation) ?u8 {
        return switch (self.phase) {
            .preparing => 0,
            .running => |step| switch (step) {
                .preparation => 0,
                .summary => self.progress.shown(),
                .publication => 100,
            },
            .stopping, .terminal => null,
        };
    }
};

/// Fixed-size, allocation-free copy. No borrowed mutable storage or permission snapshot.
pub const Snapshot = struct {
    revision: u64 = 0,
    operation: ?Operation = null,
};

/// Owned exclusively by WorkerRuntime under worker_mutex. Clock inputs are explicit.
pub const State = struct {
    snapshot: Snapshot = .{},
    next_id: u64 = 1,

    pub fn begin(self: *State, origin: Origin, turn_id: ?u64, now_ms: i64) OperationId {
        const id: OperationId = @fromBackingInt(@intCast(self.next_id));
        // Neither counter is reused within a worker lifetime.
        self.next_id += 1;
        self.snapshot.operation = .{ .id = id, .turn_id = turn_id, .origin = origin, .started_at_ms = now_ms };
        self.snapshot.revision += 1;
        return id;
    }

    pub fn queued(self: *State, id: OperationId, turn_id: u64, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.turn_id = turn_id;
        op.started_at_ms = now_ms;
        self.snapshot.revision += 1;
    }

    pub fn running(self: *State, id: OperationId, stage: Stage) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        const next: Phase = if (op.phase == .stopping) .{ .stopping = stage } else .{ .running = stage };
        if (std.meta.eql(op.phase, next)) return;
        op.phase = next;
        self.snapshot.revision += 1;
    }

    /// A summary request is about to be sent; the row counts its wait from
    /// `now_ms`. Only for the operation still running.
    pub fn asked(self: *State, id: OperationId, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.progress.asked(now_ms);
        self.snapshot.revision += 1;
    }

    /// The UI's tick hands in the time, which moves the number while a
    /// summary request waits. It raises no revision, since the row's clock
    /// redraws it.
    pub fn observed(self: *State, now_ms: i64) void {
        const op = if (self.snapshot.operation) |*value| value else return;
        if (!op.active()) return;
        op.progress.observed(now_ms);
    }

    /// The notes' count rose. Only a higher count replaces a lower one, and
    /// only for the operation still running
    /// (`tests/tla/turn_clock/TurnClock.tla` CountNeverFalls,
    /// CountIsThisCompactions).
    pub fn written(self: *State, id: OperationId, percent: u8, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        if (!op.progress.written(percent, now_ms)) return;
        self.snapshot.revision += 1;
    }

    pub fn stopping(self: *State, id: OperationId) void {
        const op = self.match(id) orelse return;
        if (!op.active() or op.phase == .stopping) return;
        op.phase = .{ .stopping = op.stage() };
        self.snapshot.revision += 1;
    }

    pub fn settle(self: *State, id: OperationId, feedback: Feedback, now_ms: i64) void {
        const op = self.match(id) orelse return;
        if (!op.active()) return;
        op.phase = .{ .terminal = feedback };
        op.settled_at_ms = now_ms;
        op.expires_at_ms = switch (feedback.outcome) {
            .no_op, .busy => now_ms +| 1500,
            .succeeded, .cancelled, .failed => null,
        };
        self.snapshot.revision += 1;
    }

    /// Dismisses only the terminal feedback observed by the caller, never newer work.
    pub fn dismiss(self: *State, id: OperationId, revision: u64) bool {
        if (revision != self.snapshot.revision) return false;
        const op = self.match(id) orelse return false;
        if (op.active() or op.dismissed) return false;
        op.dismissed = true;
        self.snapshot.revision += 1;
        return true;
    }

    pub fn expire(self: *State, id: OperationId, revision: u64, now_ms: i64) bool {
        const op = self.match(id) orelse return false;
        const expiry = op.expires_at_ms orelse return false;
        if (now_ms < expiry) return false;
        return self.dismiss(id, revision);
    }

    fn match(self: *State, id: OperationId) ?*Operation {
        const op = if (self.snapshot.operation) |*value| value else return null;
        return if (op.id == id) op else null;
    }
};
