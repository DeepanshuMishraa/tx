//! Carries out `src/core/recovery/` plans for one model request.
//!
//! The recovery module decides and this file acts. The turn loop reports what
//! happened to the request (`start`, `failed`, `responding`, `succeeded`,
//! `cancel`), and each report becomes one `recovery.step` call on the boot
//! clock. Its plan's status goes to the host, and its send tells the loop to
//! resend. Between sends `waitForSend` delivers `tick` every 100 ms, so a
//! jittered wait ends within a tick of its time, and polls the cancel flag
//! every 25 ms; in single-threaded builds each poll also gives the host its
//! cooperative pulse, which is where the host's Esc arrives. While a send is
//! on the wire, a ticker keeps a sign-in wait's status counting: a thread in
//! threaded builds, or the transport's cooperative pulse in single-threaded
//! ones. A resend's retry status stays until its first byte.
//!
//! The module's state is not thread-safe, so every `step` call holds `mutex`.
//! Statuses are pushed under the same lock, so the host sees them in the order
//! the module produced them.
//!
//! On hosts that keep the module's record (`save_recovery_record`), every
//! `Plan.save` reaches the turn. A save that goes with a send travels in the
//! write before that send (`sendRecord`), so a turn's first write carries it;
//! a completed response clears it in the write that saves the response
//! (`responseRecord`); any other save is written at once. A launch reads the
//! newest one to resume the request (`tests/tla/recovery/Resume.tla`). Every
//! request that keeps a record registers for `closeActive`, which SIGHUP and
//! SIGTERM call from the closer thread, and a terminal that hangs up calls
//! from the main thread. One fx process runs main, its subagents and other
//! instances, and each can have a request in flight.
//!
//! Without a retry budget (`retry_budget_ms == null`), the module retries every
//! transient failure for as long as it lasts, except for unreadable replies and
//! OS errors that Zig has no name for: only Esc ends a request whose other
//! failures keep coming. `fx ask` sets `retry_budget_ms` (5 minutes from the
//! request's first failure), after which transient failures end the request on
//! its error.

const std = @import("std");
const builtin = @import("builtin");
const recovery = @import("../../recovery/recovery.zig");
const types = @import("../../shared/types.zig");
const io_mod = @import("../../shared/io.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const close_latch = @import("../../shared/close_latch.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const runtime_deps = @import("deps.zig");

pub const Failure = recovery.Failure;
pub const Send = recovery.Send;
/// The longest `Failure.cause_text` the status line shows.
pub const max_cause_text_bytes = recovery.max_cause_text_bytes;

/// The module expects `tick` at least once a second from `start` until
/// `finish`; a send on the wire ticks this often.
const tick_ms: u64 = 1_000;
/// How often a wait ticks. The module ends a wait at the first tick past its
/// jittered time, so a whole-second tick would round every wait up to a
/// whole second and every client would resend together.
const wait_tick_ms: u64 = 100;
/// How often a wait checks for Esc.
const cancel_poll_ms: u64 = 25;
/// How often a wait for a sign-in asks whether the store holds a new login.
const sign_in_check_ms: u64 = 1_000;
/// Tests run the ticker thread fast; the module still sees the virtual clock.
const ticker_interval_ns: i96 = if (builtin.is_test) 5 * std.time.ns_per_ms else tick_ms * std.time.ns_per_ms;
/// The virtual boot clock tests start at.
const test_epoch_ms: u64 = 1_000_000;

/// The module's failure kind for each of fx's transient causes, and null for
/// a cause that never reaches it. Every failure site in the turn loop reports
/// through this.
pub fn failureKind(cause: types.ModelRecoveryCause) ?Failure.Kind {
    return switch (cause) {
        // A path that is down sent nothing.
        .connectivity_lost => .offline,
        // A connection that broke after connecting may have sent the request.
        .network_interrupted, .response_interrupted, .provider_stream_timeout => .dropped,
        .provider_unavailable => .server,
        .rate_limited => .rate_limited,
        .authentication, .request_limit_reached, .compaction_prepared => null,
    };
}

/// The unreadable replies one request takes before its turn ends: a server
/// that sends one every time is broken, not having a bad moment.
const max_unreadable_replies = 3;

/// The OS errors that Zig has no name for one request takes before its turn
/// ends. Their cause is not known, so one that comes back every time is taken
/// as a defect, not a bad moment on the network. Other network failures in
/// between do not count.
const max_unnamed_os_errors = 3;

/// Whether the store now holds a login the waiting request can send, other
/// than the one the provider refused, as another fx process that signs in
/// saves.
const SignInRenewed = struct {
    ctx: *anyopaque,
    check: *const fn (ctx: *anyopaque) bool,
};

/// Told after each failure whether fx sends the request again on its own:
/// when it does not, the turn loop shows the failed call's Ctrl+O line as a
/// final error at once.
pub const FailureNoted = struct {
    ctx: *anyopaque,
    noted: *const fn (ctx: *anyopaque, retries_on_its_own: bool) void,
};

pub const RequestRecovery = struct {
    deps: *const runtime_deps.AgentRuntimeDeps,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    /// Set by the host when the user answers a request that waits for them,
    /// for example with Enter. Null on hosts that cannot ask the user, which
    /// end the turn instead (`canAskUser`).
    continue_flag: ?*std.atomic.Value(bool) = null,
    /// Optional retry budget in milliseconds from a request's first failure.
    /// Only `fx ask` sets this; null keeps retrying without a time cap.
    retry_budget_ms: ?u64 = null,
    /// Set by the same host when the sign-in it opened for this request
    /// closes without a new login (`recovery.Event.sign_in_closed`).
    sign_in_closed_flag: ?*std.atomic.Value(bool) = null,
    /// Set by fx while the request waits for a sign-in. Asked about once a
    /// second; a new login answers the wait as the user's continue does.
    sign_in_renewed: ?SignInRenewed = null,
    failure_noted: ?FailureNoted = null,
    /// Off in tests unless a test exercises the thread itself.
    ticker_enabled: bool = !builtin.is_test,
    /// Replies this request could not read. Touched only by the request's
    /// own thread.
    unreadable_replies: u8 = 0,
    /// Sends that failed with an OS error Zig has no name for. Touched only
    /// by the request's own thread.
    unnamed_os_errors: u8 = 0,
    /// Links the request into `registry` while it is registered. Guarded by
    /// `registry_mutex`, not `mutex`.
    registry_node: std.DoublyLinkedList.Node = .{},
    registered: bool = false,
    /// Set by `start` when the request ends at the crash-loop guard.
    stopped_by_crash_loop: bool = false,

    mutex: std.Io.Mutex = .init,
    // Everything below is guarded by `mutex`.
    state: recovery.State = .{},
    /// Sends the module asked for in this process, including the first.
    attempts: u16 = 0,
    /// The try number of the request's latest send, counted across the fx
    /// processes it ran in (`recovery.currentTry`), or of the try a resume
    /// cut off while it asks the user first. Kept after the module ends the
    /// request, so `recovered` and `failed` name the try the status line
    /// last named.
    latest_try: u16 = 0,
    /// How the latest send goes out.
    send: Send = .{},
    /// The host showed a status for this request, so a success reports
    /// `recovered`.
    recovery_shown: bool = false,
    /// `responding` was delivered for the current send.
    responded: bool = false,
    /// The host's status line holds a module status right now.
    host_showing: bool = false,
    /// The try number and cause of the module's latest send when it made
    /// that send on its own after a failure: at the end of a wait, or at
    /// once for a blocked or refused reply (`types.OwnResend.of`). The cause
    /// is a copy, since the state names the next failure later. Null for any
    /// other send, including a sign-in wait's own resend, since the request
    /// still waits for the user, and the resend after the user signs in. The
    /// turn loop's next send takes it (`takeOwnResend`), so a resend of
    /// fx's own inside it, such as after a compaction, is none, and the
    /// send's failure, answer or cancel drops one no send took.
    own_resend: ?types.OwnResend = null,
    /// The kind of this request's last failed send (`failed`), reported with every status after it.
    last_failure: ?Failure.Kind = null,
    /// The kind and attempt of the last status saved in the session log.
    saved: ?struct { kind: types.RouteRecoveryStatus.Kind, attempt: usize } = null,
    ticker: ?std.Thread = null,
    ticker_stop: bool = false,
    ticker_wake: std.Io.Condition = .init,
    /// Single-threaded builds tick from the transport's cooperative pulse.
    inner_pulse: ?agent_stream_provider.CooperativePulse = null,
    /// The module's newest save, and whether it reached the turn.
    record: ?recovery.Record = null,
    /// The try and cause of the send `record` goes with when the module made
    /// that send on its own after a failure (`own_resend` then); null for
    /// any other save.
    record_own_resend: ?types.OwnResend = null,
    record_written: bool = false,
    /// A record on disk says a send is or was in flight; a completed
    /// response or the request's end clears it.
    record_live: bool = false,
    /// `closeActive` saved the record marked clean: fx is exiting, and
    /// nothing after that may replace it.
    closed: bool = false,
    /// What `closeForYield` replaced, so a cancelled restart can put the
    /// request back (`reopenAfterYield`).
    before_yield: ?BeforeYield = null,
    /// The module ended this request because its `retry_budget_ms` passed.
    budget_exhausted: bool = false,
    next_beat_ms: u64 = 0,
    /// Tests run on this virtual boot clock, so a 30-second wait takes no
    /// real time.
    virtual_now_ms: std.atomic.Value(u64) = .init(test_epoch_ms),

    pub fn init(
        deps: *const runtime_deps.AgentRuntimeDeps,
        cancel_flag: *std.atomic.Value(bool),
        trace_ctx: debug_trace.TraceContext,
    ) RequestRecovery {
        return .{ .deps = deps, .cancel_flag = cancel_flag, .trace_ctx = trace_ctx };
    }

    /// Every exit of the request ends here, so a module status the host still
    /// shows is cleared and a retry warning never outlives its request
    /// (`tests/tla/recovery/Recovery.tla` StatusHonest).
    pub fn deinit(self: *RequestRecovery) void {
        unregister(self);
        self.endSend();
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.clearShownLocked();
    }

    pub const Resume = types.RecoveryResume;

    const BeforeYield = struct { state: recovery.State, record: ?recovery.Record, record_own_resend: ?types.OwnResend };

    /// A new request, or one resumed. `fast` is the request's Fast
    /// selection, which makes "retrying without Fast" a real option.
    /// Returns the first send, or null when the module asks the user first;
    /// the caller then writes the turn and calls `waitForSend`.
    pub fn start(self: *RequestRecovery, fast: bool, resumed: ?Resume) !?Send {
        if (self.deps.begin_route_recovery_request) |begin| begin(self.deps.ctx);
        if (self.deps.save_recovery_record != null) register(self);
        // A continue or a closed sign-in from before this request answers none
        // of its questions. Both are cleared before the step, which may ask,
        // to keep a quick answer.
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=user_continue origin=start reason=nothing_waits_for_it", .{});
        };
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=start reason=nothing_waits_for_it", .{});
        };
        const from = resumed orelse Resume{};
        return self.event(.{ .start = .{
            .fast = fast,
            .resume_from = from.record,
            .crashes = from.crashes,
            .continues = from.continues,
            .retry_budget_ms = self.retry_budget_ms,
        } });
    }

    /// The record for the write just before a send: the module's save for
    /// that send, until it is written. `.keep` on hosts that keep no record.
    pub fn sendRecord(self: *RequestRecovery) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.closed or self.deps.save_recovery_record == null or self.record_written) return .keep;
        const record = self.record orelse return .keep;
        self.record_written = true;
        self.record_live = true;
        return .{ .save = .{ .record = record, .own_resend = self.record_own_resend } };
    }

    /// The record for the write that saves a response: a complete response
    /// clears it there, before its pieces reach the turn, so a death after
    /// that is not a death with a send in flight
    /// (`tests/tla/recovery/Resume.tla` NoFalseCrash).
    pub fn responseRecord(self: *RequestRecovery, complete: bool) types.RecoveryRecordWrite {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!complete or self.closed or !self.record_live) return .keep;
        self.record_live = false;
        return .clear;
    }

    /// Writes a save the module made with a send now, for providers whose
    /// sends have no write before them.
    pub fn flushRecord(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.writeRecordLocked();
    }

    /// SIGHUP, SIGTERM, or a terminal that hangs up: delivers `closing` to
    /// every registered request and writes the clean record each returns, so
    /// the next launch resumes them without counting a death
    /// (`tests/tla/recovery/Resume.tla` NoFalseCrash). Main, its
    /// subagents and other instances can each have a request in flight.
    /// Waits at most `io_mod.close_wait_ms` for each lock. Returns how many records
    /// were written. It sets the close latch first: from then on every
    /// agent's turn holds at its next request, hook, record, or tool start
    /// (`close_latch`).
    pub fn closeActive() usize {
        const io = io_mod.getIo();
        close_latch.close();
        if (!io_mod.lockWithin(&registry_mutex, io_mod.close_wait_ms)) {
            debug_trace.logf("recovery", "closing skipped every request reason=registry_busy", .{});
            return 0;
        }
        defer registry_mutex.unlock(io);
        var written: usize = 0;
        var node = registry.first;
        while (node) |current| : (node = current.next) {
            const request: *RequestRecovery = @fieldParentPtr("registry_node", current);
            if (request.close()) written += 1;
        }
        return written;
    }

    /// Takes this request's lock for a reopen once fx is not closing, and
    /// returns with the lock held. The close is checked with the lock held:
    /// `closeActive` sets the latch before it takes this lock, so a close
    /// that starts after the check finds the request open and closes it, and
    /// one that started before is seen here. A check before the lock would
    /// let a close skip the yield's closed request in between, and the
    /// reopen would then open it over the clean record
    /// (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
    fn lockForReopen(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        while (true) {
            if (builtin.is_test) _ = reopen_locks_for_test.fetchAdd(1, .seq_cst);
            self.mutex.lockUncancelable(io);
            if (!close_latch.isClosing()) return;
            self.mutex.unlock(io);
            close_latch.holdWhileClosing("request_reopen");
        }
    }

    /// Closes this request for `closeActive`. Returns whether its clean
    /// record was written.
    fn close(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            // Its record stays as it was, so the next launch counts a death.
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        // The person cancelled this turn: its cancel mark, which the close
        // writes next, decides the next launch, and a clean record would say
        // fx closed it instead (D108).
        if (self.deps.cancel_intent) |flag| if (flag.load(.seq_cst)) {
            self.closed = true;
            debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=false reason=cancelled", .{});
            return false;
        };
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={s}", .{@errorName(err)});
        };
        const written = self.record_written;
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written={}", .{written});
        return written;
    }

    /// The turn stops before this request's send, between steps, for an
    /// upgrade's restart: saves the clean record `closing` returns, as
    /// SIGTERM does, so the next launch continues the request without
    /// counting a death (`tests/tla/recovery/Resume.tla` Hold,
    /// NoFalseCrash). Only a cancelled restart replaces that record
    /// afterwards (`reopenAfterYield`).
    /// When the clean record does not land, the request stays as it was,
    /// open and with its send's record, so the turn goes on and its next
    /// boundary asks again (`Resume.tla` YieldSaveFails). Returns whether
    /// this call saved the clean record: a request that SIGTERM already
    /// closed returns false and keeps the record that close wrote, and its
    /// turn ends with the process. Called on the request's own thread.
    pub fn closeForYield(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        if (!io_mod.lockWithin(&self.mutex, io_mod.close_wait_ms)) {
            debug_trace.eventf("recovery", "closing_skipped", self.trace_ctx, "reason=request_busy", .{});
            return false;
        }
        defer self.mutex.unlock(io);
        if (self.closed) return false;
        const state_before = self.state;
        const record_before = self.record;
        const own_resend_before = self.record_own_resend;
        const written_before = self.record_written;
        _ = self.stepLocked(.closing) catch |err| {
            debug_trace.logf("recovery", "closing status publication failed err={s}", .{@errorName(err)});
        };
        if (!self.record_written) {
            self.state = state_before;
            self.record = record_before;
            self.record_own_resend = own_resend_before;
            self.record_written = written_before;
            debug_trace.eventf("recovery", "yield_close_failed", self.trace_ctx, "reason=clean_record_not_saved", .{});
            return false;
        }
        self.before_yield = .{ .state = state_before, .record = record_before, .record_own_resend = own_resend_before };
        self.closed = true;
        debug_trace.eventf("recovery", "closed", self.trace_ctx, "record_written=true", .{});
        return true;
    }

    pub const ReopenError = error{ NotYielded, RecordNotSaved };

    /// The restart this request's turn stopped for was cancelled: the request
    /// goes back to how it was before `closeForYield`, and its send's record
    /// is saved again before the send, so a death during that send counts
    /// (`tests/tla/recovery/Resume.tla` CancelRestart, CrashLoopStops). When
    /// the record does not land, the request stays closed with its clean
    /// record and this fails, so no send goes out without its record.
    /// Called on the request's own thread.
    pub fn reopenAfterYield(self: *RequestRecovery) ReopenError!void {
        // A restart cancelled while fx closes reopens nothing: its send's
        // record would replace the clean one the close saved.
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_own_resend = before.record_own_resend;
        self.record_written = false;
        self.closed = false;
        self.writeRecordLocked();
        if (!self.record_written) {
            self.closed = true;
            debug_trace.eventf("recovery", "yield_reopen_failed", self.trace_ctx, "reason=send_record_not_saved", .{});
            return error.RecordNotSaved;
        }
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled", .{});
    }

    /// A steer joined the cancelled restart's held request, so the step
    /// rebuilds the request instead of sending it as it was. The request goes
    /// back to how it was before `closeForYield`, with its send's record not
    /// yet written: the rebuilt request's checkpoint saves that record with
    /// the checkpoint (`sendRecord`), so no send's record lands before the
    /// request it belongs to (`tests/tla/recovery/Resume.tla` CancelRestart).
    /// Writes nothing. Called on the request's own thread.
    pub fn reopenForRebuild(self: *RequestRecovery) ReopenError!void {
        // As in `reopenAfterYield`: a restart cancelled while fx closes reopens
        // nothing, or the rebuilt request's send record would replace the clean
        // one the close kept (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return error.NotYielded;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.record_written = false;
        self.closed = false;
        debug_trace.eventf("recovery", "reopened", self.trace_ctx, "reason=restart_cancelled_rebuild", .{});
    }

    /// The restart this request's turn stopped for was cancelled, and the
    /// turn ends with it: the request opens again as it was before
    /// `closeForYield`, without saving its send's record again, so `cancel`
    /// then ends it as any other request and clears what it shows. Called on
    /// the request's own thread.
    pub fn reopenToCancel(self: *RequestRecovery) void {
        // As in `reopenAfterYield`: while fx closes, the cancel must not end the
        // request over the clean record the close kept, which resumes the turn.
        self.lockForReopen();
        defer self.mutex.unlock(io_mod.getIo());
        const before = self.before_yield orelse return;
        self.before_yield = null;
        self.state = before.state;
        self.record = before.record;
        self.closed = false;
    }

    /// Whether this request's record is in the session log, so a turn
    /// stopped before its send can be resumed from it after a restart.
    /// False on hosts that keep no record. Called on the request's own
    /// thread.
    pub fn recordSaved(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return !self.closed and self.record_live;
    }

    /// Whether fx closed this request for a closed window, leaving its turn
    /// open with a clean record for the next launch to resume
    /// (`tests/tla/recovery/Resume.tla` Close).
    pub fn isClosed(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.closed;
    }

    /// Reports a failed send. Returns the send the module asks for at once,
    /// which only compaction, a sign-in failure the user already answered, a
    /// blocked reply, and a refusal of the send's effort updates do. Any other kind makes the module wait or ask the user; the caller
    /// then calls `waitForSend`.
    pub fn failed(self: *RequestRecovery, failure: Failure) !?Send {
        // An answer given before this failure answers nothing, except a
        // sign-in that finished while a resend for one was on the wire: the
        // module keeps that one and resends at once with the new login. It
        // ignores the continue in every other phase.
        if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
            _ = try self.deliverAnswer(.user_continue, "failed_send");
        };
        // The send that failed was the saved login's try, so a sign-in that
        // closed while it was on the wire leaves nothing more to try.
        if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event=sign_in_closed origin=failed_send reason=the_failed_send_tried_the_saved_login", .{});
        };
        const send = try self.event(.{ .failed = failure });
        // fx compacts a request before it reports it too long, so the turn
        // loop reports a compacted send's failure again at once
        // (`orchestrator.zig` waitForUser), and the hook hears that answer.
        if (send) |planned| if (planned.compact_first) return send;
        if (self.failure_noted) |hook| hook.noted(hook.ctx, self.nextAutomaticTry() != null);
        return send;
    }

    /// The try the module makes on its own after the latest failure, or null
    /// when it makes none, including when the retry budget ended the request.
    fn nextAutomaticTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.budget_exhausted) return null;
        return recovery.nextAutomaticTry(&self.state);
    }

    /// Whether the host can answer a request that needs the user. Hosts that
    /// cannot keep fx's own handling and end the turn.
    pub fn canAskUser(self: *const RequestRecovery) bool {
        return self.continue_flag != null;
    }

    /// The user answered a request that waits for them, other than through
    /// the continue flag, for example with a picker choice. Returns the
    /// module's send.
    pub fn userContinue(self: *RequestRecovery) !?Send {
        return self.deliverAnswer(.user_continue, "host");
    }

    /// Whether the request ended because its `retry_budget_ms` passed.
    pub fn budgetExhausted(self: *RequestRecovery) bool {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.budget_exhausted;
    }

    /// Waits for the module's next send, delivering `tick` every
    /// `wait_tick_ms`, `user_continue` when the continue flag is set or
    /// `sign_in_renewed` finds a new login, and `sign_in_closed` when the
    /// sign-in closed flag is set. Returns null when the cancel flag is set
    /// or the retry budget already ended the request; the caller checks
    /// `budgetExhausted` before running its cancel path.
    pub fn waitForSend(self: *RequestRecovery) !?Send {
        var next_tick_ms = self.nowMs() +| wait_tick_ms;
        var next_sign_in_check_ms = self.nowMs() +| sign_in_check_ms;
        while (true) {
            if (self.cancel_flag.load(.seq_cst)) return null;
            if (self.budgetExhausted()) return null;
            if (self.continue_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.user_continue, "wait")) |send| return send;
            };
            if (self.sign_in_closed_flag) |flag| if (flag.swap(false, .seq_cst)) {
                if (try self.deliverAnswer(.sign_in_closed, "wait")) |send| return send;
            };
            const now_ms = self.nowMs();
            if (self.sign_in_renewed) |renewed| if (now_ms >= next_sign_in_check_ms) {
                next_sign_in_check_ms = now_ms +| sign_in_check_ms;
                if (renewed.check(renewed.ctx)) {
                    if (try self.deliverAnswer(.user_continue, "stored_sign_in")) |send| {
                        if (self.deps.stored_sign_in_resumed) |resumed| resumed(self.deps.ctx);
                        return send;
                    }
                }
            };
            if (now_ms < next_tick_ms) {
                self.sleepMs(@min(cancel_poll_ms, next_tick_ms - now_ms));
                continue;
            }
            next_tick_ms = now_ms +| wait_tick_ms;
            if (try self.event(.tick)) |send| return send;
        }
    }

    /// The first output of the current send arrived. Called from the
    /// transport's event callback, which cannot fail, so publication errors
    /// are traced. The check and the step share one hold of `mutex`, because
    /// `stepLocked` resets `responded` for each new send.
    pub fn responding(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.responded) return;
        self.responded = true;
        _ = self.stepLocked(.responding) catch |err| {
            debug_trace.logf("recovery", "responding status publication failed err={s}", .{@errorName(err)});
        };
    }

    /// The response arrived complete. After a request that showed a status,
    /// hosts that report a result get a `recovered` status, which carries
    /// the attempt that succeeded and the last failure.
    pub fn succeeded(self: *RequestRecovery) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = try self.stepLocked(.succeeded);
        if (!self.recovery_shown) return;
        self.recovery_shown = false;
        self.host_showing = false;
        const recovered: types.RouteRecoveryStatus = .{
            .kind = .recovered,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        defer self.saveStatusLocked(recovered);
        try self.deps.push_route_recovery_status(self.deps.ctx, recovered);
    }

    /// Esc or quitting: ends the request and clears its status.
    pub fn cancel(self: *RequestRecovery) !void {
        _ = try self.event(.user_cancel);
    }

    /// fx's own terminal status replaces the module's on the host. Terminal
    /// failures keep fx's handling and wording in this change. The terminal
    /// status is the request's result, so nothing reports over it.
    pub fn replaceStatus(self: *RequestRecovery, status: types.RouteRecoveryStatus) !void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.host_showing = false;
        self.recovery_shown = false;
        var shown = status;
        if (shown.failure == null) shown.failure = self.last_failure;
        defer self.saveStatusLocked(shown);
        try self.deps.push_route_recovery_status(self.deps.ctx, shown);
    }

    /// The request ended on an error with no success, cancel, or terminal
    /// status of fx's own, for example an HTTP error after a retry or a
    /// resend that never reached the transport. After the host showed a
    /// status, hosts that report a result get `failed`, which also clears the
    /// TUI's status line; otherwise a module status still shown is cleared.
    pub fn endWithError(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.recovery_shown) return self.clearShownLocked();
        self.recovery_shown = false;
        self.host_showing = false;
        const failed_status: types.RouteRecoveryStatus = .{
            .kind = .failed,
            .attempt = self.latest_try,
            .failure = self.last_failure,
        };
        self.deps.push_route_recovery_status(self.deps.ctx, failed_status) catch |err| {
            debug_trace.logf("recovery", "failed status publication failed err={s}", .{@errorName(err)});
        };
        self.saveStatusLocked(failed_status);
    }

    /// Saves `status` in the session log when its kind or attempt differs
    /// from the last one saved, so a countdown's updates add nothing. A
    /// failed save is traced and never fails the request.
    fn saveStatusLocked(self: *RequestRecovery, status: types.RouteRecoveryStatus) void {
        const save = self.deps.save_route_recovery_status orelse return;
        if (self.saved) |last| if (last.kind == status.kind and last.attempt == status.attempt) return;
        self.saved = .{ .kind = status.kind, .attempt = status.attempt };
        save(self.deps.ctx, status) catch |err| {
            debug_trace.logf("recovery", "status save failed err={s} kind={s}", .{ @errorName(err), @tagName(status.kind) });
        };
    }

    fn clearShownLocked(self: *RequestRecovery) void {
        if (!self.host_showing) return;
        self.host_showing = false;
        self.deps.push_event(self.deps.ctx, .clear_route_recovery_status) catch |err| {
            debug_trace.logf("recovery", "stale status clear failed err={s}", .{@errorName(err)});
        };
    }

    /// Sends so far, including the first.
    /// Counts a reply this request could not read, and says whether it is
    /// the last one: past `max_unreadable_replies` the turn ends with the
    /// error instead of another resend.
    pub fn unreadableReplyEndsRequest(self: *RequestRecovery) bool {
        self.unreadable_replies +|= 1;
        return self.unreadable_replies >= max_unreadable_replies;
    }

    /// Counts a send that failed with an OS error Zig has no name for, and
    /// says whether it is the last one: at `max_unnamed_os_errors` the turn
    /// ends with the error instead of another resend.
    pub fn unnamedOsErrorEndsRequest(self: *RequestRecovery) bool {
        self.unnamed_os_errors +|= 1;
        return self.unnamed_os_errors >= max_unnamed_os_errors;
    }

    /// The try number of the module's latest send while no send of the
    /// turn loop has taken it (`own_resend`).
    pub fn ownResendTry(self: *RequestRecovery) ?u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const resend = self.own_resend orelse return null;
        return resend.try_number;
    }

    /// For a send the turn loop makes now: its try number and cause when it
    /// is the module's own resend after a failure, and null when it is the
    /// first send, the user's answer, a resume, or a resend of fx's own
    /// inside the module's send. A call's record keeps them, so a replay can
    /// tell a failure fx retried from one it did not, and name it as the
    /// status line did.
    pub fn takeOwnResend(self: *RequestRecovery) ?types.OwnResend {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const taken = self.own_resend;
        self.own_resend = null;
        return taken;
    }

    /// The try number of the request's latest send, counted across the fx
    /// processes it ran in, as the status line names it
    /// (`recovery.currentTry`). `attempt` counts this process's sends only.
    pub fn tryNumber(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return recovery.currentTry(&self.state);
    }

    pub fn attempt(self: *RequestRecovery) u16 {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.attempts;
    }

    /// Starts the ticker that keeps a sign-in wait's status counting while
    /// its resend is on the wire.
    ///
    /// Why calling the host from this second thread is safe. The ticker only
    /// steps `tick` under `mutex`, and while a send is out `tick` can only
    /// refresh the sign-in status the turn loop already published for it
    /// (`recovery.zig` `onTick`, phase `sending`): no clear, no send. Until
    /// `endSend`, every other route status for the request also comes from
    /// this file under `mutex` (`responding`'s clear), and fx's terminal
    /// statuses go through `replaceStatus` only after the stream returns.
    /// The turn loop keeps calling the host's other callbacks meanwhile, and
    /// each host takes a status from another thread safely:
    ///
    /// - TUI (`app_callbacks.agentPushRouteRecoveryStatus`): copies the event
    ///   with `std.heap.c_allocator` and queues it under `worker_mutex`.
    /// - ACP (`AcpContext.sendModelRecoveryStatus`): formats into a local
    ///   writer and writes one frame under `jsonrpc.Writer.mutex`; libfx's
    ///   writer callback queues under its own mutex. The allocator is the
    ///   server loop's (`processAllocator()` for `fx acp`, `c_allocator` for
    ///   libfx, and `state.alloc` for subagent children), never an arena, and
    ///   the loop thread already shares it with the prompt thread.
    /// - `fx ask` (`pushRouteRecoveryStatus`): writes only its three recovery
    ///   fields. During a send their only other writer is the clear from
    ///   `responding`, under `mutex`, and the result reads them after the
    ///   ticker is joined. It prints only when the kind or the attempt
    ///   changes, which a `retrying` refresh never does.
    /// - Subagent children and the default deps drop the status.
    ///
    /// Single-threaded builds, such as wasm, tick from the transport's
    /// cooperative pulse on the turn loop's own thread instead.
    pub fn beginSend(self: *RequestRecovery) void {
        if (comptime builtin.single_threaded) {
            self.next_beat_ms = self.nowMs() +| tick_ms;
            return;
        }
        if (!self.ticker_enabled or self.ticker != null) return;
        self.ticker_stop = false;
        self.ticker = std.Thread.spawn(.{}, tickerMain, .{self}) catch |err| {
            // The status then refreshes at the next event instead.
            debug_trace.logf("recovery", "status ticker unavailable err={s}", .{@errorName(err)});
            return;
        };
    }

    pub fn endSend(self: *RequestRecovery) void {
        const thread = self.ticker orelse return;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.ticker_stop = true;
        self.ticker_wake.signal(io);
        self.mutex.unlock(io);
        thread.join();
        self.ticker = null;
    }

    /// Single-threaded builds have no ticker thread, so the transport's
    /// cooperative pulse delivers the in-flight `tick` instead. Threaded
    /// builds get `inner` back unchanged.
    pub fn cooperativePulse(
        self: *RequestRecovery,
        inner: ?agent_stream_provider.CooperativePulse,
    ) ?agent_stream_provider.CooperativePulse {
        if (comptime !builtin.single_threaded) return inner;
        self.inner_pulse = inner;
        return .{ .ctx = self, .run = pulseBeat };
    }

    fn pulseBeat(raw: *anyopaque) anyerror!void {
        const self: *RequestRecovery = @ptrCast(@alignCast(raw));
        const now_ms = self.nowMs();
        if (now_ms >= self.next_beat_ms) {
            self.next_beat_ms = now_ms +| tick_ms;
            _ = self.event(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={s}", .{@errorName(err)});
            };
        }
        if (self.inner_pulse) |inner| try inner.pulse();
    }

    fn tickerMain(self: *RequestRecovery) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (!self.ticker_stop) {
            self.ticker_wake.waitTimeout(io, &self.mutex, .{ .duration = .{
                .raw = .fromNanoseconds(ticker_interval_ns),
                .clock = .awake,
            } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return,
            };
            if (self.ticker_stop) return;
            _ = self.stepLocked(.tick) catch |err| {
                debug_trace.logf("recovery", "status tick publication failed err={s}", .{@errorName(err)});
            };
        }
    }

    fn event(self: *RequestRecovery, value: recovery.Event) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.stepLocked(value);
    }

    /// Steps the module with a user's answer, and traces the answer when
    /// the module has no use for it, since that drops what the user did: an
    /// Enter while nothing waits for them, or a closed sign-in while no wait
    /// is for one. `origin` names where the answer was read.
    fn deliverAnswer(self: *RequestRecovery, value: recovery.Event, origin: []const u8) !?Send {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!recovery.usesAnswer(&self.state, value)) {
            debug_trace.eventf("recovery", "answer_dropped", self.trace_ctx, "event={s} origin={s} reason=nothing_waits_for_it", .{ @tagName(value), origin });
        }
        return self.stepLocked(value);
    }

    /// Steps the module and carries out its plan in field order. Returns
    /// the plan's send, which the caller carries out.
    fn stepLocked(self: *RequestRecovery, value: recovery.Event) !?Send {
        switch (value) {
            .start => self.budget_exhausted = false,
            .failed => |failure| self.last_failure = failure.kind,
            else => {},
        }
        // fx is exiting with the clean record saved; nothing replaces it.
        if (self.closed) return null;
        const now_ms = self.nowMs();
        const plan = recovery.step(&self.state, value, now_ms);
        // A failure, an answer or a cancel ends the latest send, and with it
        // a resend of fx's own that no send of the turn loop took.
        switch (value) {
            .failed, .succeeded, .user_cancel => self.own_resend = null,
            else => {},
        }
        if (plan.send != null or value == .start) self.latest_try = recovery.currentTry(&self.state);
        if (plan.send) |send| {
            self.attempts +|= 1;
            self.send = send;
            self.responded = false;
            self.own_resend = switch (value) {
                .tick, .failed => types.OwnResend.of(&self.state),
                else => null,
            };
        }
        if (plan.send != null or plan.status != null or plan.finish != null) {
            // `attempt` counts this process's sends; `try` is the try of the
            // request's latest send across processes, the one its reports
            // name, kept after a step that ends the request.
            debug_trace.eventf("recovery", "step", self.trace_ctx, "event={s} now_ms={d} attempt={d} try={d} send={s} no_fast={} no_effort_updates={} status={s} finish={s}", .{
                @tagName(value),
                now_ms,
                self.attempts,
                self.latest_try,
                if (plan.send != null) "true" else "false",
                self.send.no_fast,
                self.send.no_effort_updates,
                if (plan.status) |status| @tagName(status.kind) else "none",
                if (plan.finish) |finish| @tagName(finish) else "none",
            });
        }
        if (plan.save) |record| {
            self.record = record;
            self.record_own_resend = if (plan.send != null) self.own_resend else null;
            self.record_written = false;
            // A save with a send travels in the write before that send.
            if (plan.send == null) self.writeRecordLocked();
        }
        if (plan.status) |status| try self.showLocked(status);
        if (plan.finish) |finish| switch (finish) {
            // A response that never reached `responseRecord` clears here.
            .succeeded => if (self.record_live) {
                _ = self.saveLocked(.clear);
            },
            // The turn ends cancelled, which ends its record too.
            .cancelled => self.recovery_shown = false,
            .crash_loop => {
                self.recovery_shown = false;
                self.stopped_by_crash_loop = true;
            },
            // The retry budget passed (`fx ask`): drop any saved record and
            // keep `recovery_shown` set so `endWithError` emits `failed` even
            // when the first failure exceeded the budget.
            .failed => {
                if (self.record_live) {
                    debug_trace.eventf("recovery", "record_dropped", self.trace_ctx, "reason=retry_budget_exhausted cause={s} attempt={d} try={d}", .{
                        if (self.last_failure) |cause| @tagName(cause) else "none",
                        self.attempts,
                        self.latest_try,
                    });
                    _ = self.saveLocked(.clear);
                }
                self.recovery_shown = true;
                self.budget_exhausted = true;
                debug_trace.eventf("recovery", "retry_budget_exhausted", self.trace_ctx, "cause={s} attempt={d} try={d} budget_ms={d}", .{
                    if (self.last_failure) |cause| @tagName(cause) else "none",
                    self.attempts,
                    self.latest_try,
                    self.retry_budget_ms orelse 0,
                });
            },
        };
        return plan.send;
    }

    /// Writes the newest save if the turn is on disk; otherwise it waits for
    /// the turn's first write.
    fn writeRecordLocked(self: *RequestRecovery) void {
        if (self.record_written) return;
        const record = self.record orelse return;
        if (self.saveLocked(.{ .save = .{ .record = record, .own_resend = self.record_own_resend } })) {
            self.record_written = true;
            self.record_live = true;
        }
    }

    fn saveLocked(self: *RequestRecovery, write: types.RecoveryRecordWrite) bool {
        const save = self.deps.save_recovery_record orelse return false;
        const written = save(self.deps.ctx, write) catch |err| {
            debug_trace.logf("recovery", "record {s} failed err={s}", .{ @tagName(write), @errorName(err) });
            return false;
        };
        if (written and write == .clear) self.record_live = false;
        return written;
    }

    fn showLocked(self: *RequestRecovery, status: recovery.Status) !void {
        // After a content filter's last resend, a host that cannot ask has
        // nobody to answer the question, and the turn loop ends the request
        // on fx's own content-filter status next, so the question never
        // reaches it.
        if (status.need == .content_filter and !self.canAskUser()) {
            debug_trace.eventf("recovery", "status_not_shown", self.trace_ctx, "need=content_filter reason=host_cannot_ask", .{});
            return;
        }
        // A wait for try N reports N - 1, the sends so far, and try N on the
        // wire reports N, counted across processes as the text counts them.
        if (types.RouteRecoveryStatus.fromRecovery(status, recovery.currentTry(&self.state))) |converted| {
            var shown = converted;
            shown.failure = self.last_failure;
            self.recovery_shown = true;
            self.host_showing = true;
            defer self.saveStatusLocked(shown);
            try self.deps.push_route_recovery_status(self.deps.ctx, shown);
        } else {
            self.host_showing = false;
            try self.deps.push_event(self.deps.ctx, .clear_route_recovery_status);
        }
    }

    fn nowMs(self: *RequestRecovery) u64 {
        if (comptime builtin.is_test) return self.virtual_now_ms.load(.seq_cst);
        const ns = std.Io.Clock.Timestamp.now(io_mod.getIo(), .boot).raw.toNanoseconds();
        return if (ns <= 0) 0 else @intCast(@divTrunc(ns, std.time.ns_per_ms));
    }

    fn sleepMs(self: *RequestRecovery, ms: u64) void {
        if (comptime builtin.is_test) {
            _ = self.virtual_now_ms.fetchAdd(ms, .seq_cst);
            return;
        }
        // A single-threaded host, such as the browser SDK, delivers Esc only
        // through the cooperative pulse, so a wait that never pulsed ended
        // before the cancel could arrive.
        if (comptime builtin.single_threaded) {
            if (self.inner_pulse) |inner| inner.pulse() catch |err| {
                debug_trace.logf("recovery", "wait pulse failed err={s}", .{@errorName(err)});
            };
        }
        io_mod.getIo().sleep(.fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .awake) catch {};
    }
};

var reopen_locks_for_test = std.atomic.Value(u32).init(0);

/// The requests `closeActive` closes: every running request that keeps a
/// record, in every agent of the process. Each links itself through its own
/// `registry_node`, so registering never allocates.
var registry_mutex: std.Io.Mutex = .init;
var registry: std.DoublyLinkedList = .{};

fn register(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    {
        registry_mutex.lockUncancelable(io);
        defer registry_mutex.unlock(io);
        // `closeActive` sets the latch before it takes this lock, so a
        // request either registers in time to be closed or sees the latch
        // and holds before it writes a record over the close's clean one.
        if (!close_latch.isClosing()) {
            if (request.registered) return;
            registry.append(&request.registry_node);
            request.registered = true;
            return;
        }
    }
    close_latch.holdWhileClosing("request_record");
}

/// Removes only `request`, so a request that ends never takes another
/// agent's out of `closeActive`'s reach.
fn unregister(request: *RequestRecovery) void {
    const io = io_mod.getIo();
    registry_mutex.lockUncancelable(io);
    defer registry_mutex.unlock(io);
    if (!request.registered) return;
    registry.remove(&request.registry_node);
    request.registry_node = .{};
    request.registered = false;
}

// Tests.

const StoredSignInProbe = struct {
    found_after: usize,
    checks: usize = 0,

    fn check(raw: *anyopaque) bool {
        const self: *StoredSignInProbe = @ptrCast(@alignCast(raw));
        self.checks += 1;
        return self.checks > self.found_after;
    }
};

/// Reopens `request` on its own thread, as the turn's thread does when a cancelled restart sends again
/// (`after_yield`), a steer (`rebuild`) or a cancel (`cancel`) ends a held restart.
const HeldReopen = struct {
    request: *RequestRecovery,
    kind: enum { after_yield, rebuild, cancel },
    done: std.atomic.Value(bool) = .init(false),
    result: RequestRecovery.ReopenError!void = {},

    fn run(self: *HeldReopen) void {
        switch (self.kind) {
            .after_yield => self.result = self.request.reopenAfterYield(),
            .rebuild => self.result = self.request.reopenForRebuild(),
            .cancel => self.request.reopenToCancel(),
        }
        self.done.store(true, .seq_cst);
    }
};
