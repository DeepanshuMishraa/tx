//! Recovery for one model request.
//!
//! fx reports what happened to a request through `step`, and `step` answers
//! with a `Plan`: save a record, send the request, replace the status line, or
//! finish. The module decides and fx acts. It performs no I/O, reads no clock,
//! starts no thread, keeps no global state, and never allocates, so the same
//! events at the same times always produce the same plans.
//!
//! Only `succeeded` finishes a request successfully. `user_cancel` ends it, an
//! `fx ask` retry budget (`retry_budget_ms`) ends it
//! (`tests/tla/recovery/Recovery.tla` BudgetEnds), and so does a start that
//! counts `crash_loop_after` crashes of its turn (CrashLoopStops). Otherwise
//! every failure waits: for time, or for the user when only they can fix it
//! (NeverGivesUp, Heals). A wait for a sign-in also resends now and then on its
//! own, since a login can work again without the user (SignInPoll). A reply the
//! content filter blocks is resent at once a few times before the request needs
//! the user (FilterBounded). A send whose effort update messages the provider
//! refuses goes again at once without them, once per request
//! (DropsUpdatesOnce). Comments below name the model property that pins each
//! rule.
//!
//! Outside code imports only this file, and this file imports only `std`.
//! `scripts/check-recovery-boundary.sh` enforces both in CI.

const std = @import("std");

/// The one entry point. `now_ms` is `std.Io.Clock.boot` in milliseconds,
/// which keeps counting while the machine sleeps. fx carries out the plan's
/// fields in declaration order and reports what happens as later events.
pub fn step(state: *State, event: Event, now_ms: u64) Plan {
    return switch (event) {
        .start => |start| onStart(state, start, now_ms),
        .responding => onResponding(state),
        .succeeded => onSucceeded(state),
        .failed => |failure| onFailed(state, failure, now_ms),
        .tick => onTick(state, now_ms),
        .user_continue => onUserContinue(state, now_ms),
        .sign_in_closed => onSignInClosed(state, now_ms),
        .user_cancel => onUserCancel(state),
        .closing => onClosing(state, now_ms),
    };
}

/// What fx reports.
pub const Event = union(enum) {
    /// A new request, or one a previous fx process was running.
    start: Start,
    /// The first byte of the current send's response arrived.
    responding,
    /// The response arrived complete.
    succeeded,
    failed: Failure,
    /// Once a second from `start` until `finish`.
    tick,
    /// Enter, a successful sign-in, or a picker choice that retries.
    user_continue,
    /// The sign-in fx opened for this request closed without a new login,
    /// for example because its code expired. The saved login may still
    /// work, so a request that waits for a sign-in tries it once now.
    sign_in_closed,
    /// Esc, or quitting fx.
    user_cancel,
    /// SIGHUP or SIGTERM: fx is exiting, and the request resumes next launch.
    closing,
};

pub const Start = struct {
    /// A record saved by a previous fx process; null starts a new request,
    /// or resumes one that had no request in flight.
    resume_from: ?Record = null,
    /// The request uses the Fast route, so dropping Fast is a real option.
    fast: bool = false,
    /// Abrupt deaths of the request's turn that the host counted, including
    /// the death this start resumes from. At `crash_loop_after` the request
    /// ends as a crash loop before anything is decoded, saved, or sent.
    crashes: u8 = 0,
    /// The request continues a turn that fx stopped between steps for its
    /// host's restart, at the save before this send, so nothing went out for
    /// it. The record's questions still apply; then the planned send goes out
    /// with no new attempt and nothing on the status line
    /// (`tests/tla/recovery/Recovery.tla` NoFalseAlarm).
    continues: bool = false,
    /// Optional retry budget in milliseconds from the request's first failure;
    /// null keeps retrying transient failures without a time cap. Only `fx ask`
    /// sets this (`tests/tla/recovery/Recovery.tla` BudgetEnds).
    retry_budget_ms: ?u64 = null,
};

pub const Failure = struct {
    kind: Kind,
    /// The server's Retry-After, for `rate_limited` and `server`. Zero counts
    /// as absent.
    retry_after_ms: ?u32 = null,
    /// With `rejected`: the server refused the effort update messages this
    /// send carried, as a provider the AI Gateway falls back to that takes
    /// none does. Sending again without them is then a real option.
    updates_refused: bool = false,
    /// fx's own words for what failed, such as a custom connection that sent
    /// no first response within its bound. The status line shows them in
    /// place of the kind's name until the next failure. Borrowed for the
    /// `step` call; text longer than `max_cause_text_bytes` is left out. The
    /// record never holds them, so a resumed request names its kind.
    cause_text: ?[]const u8 = null,

    pub const Kind = enum(u8) {
        /// No path to the gateway; nothing was sent.
        offline = 1,
        /// Connection lost, stream cut short or stalled, or garbled.
        dropped,
        /// 5xx, overloaded, or a provider error.
        server,
        rate_limited,
        /// The context window was exceeded.
        too_long,
        /// 400, 404, 422, or an unavailable model: resending unchanged can't help.
        rejected,
        /// Auth refresh failed, or there are no credentials.
        sign_in,
        quota,
        daily_limit,
        content_filter,
        /// The server answered with a stream fx could not read. Waits and
        /// resends as `dropped` does, under its own name.
        unreadable,
        /// The gateway refused a login that fx had just refreshed, so the
        /// login itself is good. Waits and resends as `server` does, under
        /// its own name, and never drops Fast: Fast is not the problem.
        refused,
    };
};

/// What the module asks fx to do, in field order.
pub const Plan = struct {
    /// Persist, replacing any saved record.
    save: ?Record = null,
    /// Start the request.
    send: ?Send = null,
    /// Replace the status line.
    status: ?Status = null,
    /// Delete the saved record; no more events until the next `start`.
    finish: ?Finish = null,
};

/// How to send. `.{}` is a normal request.
pub const Send = packed struct {
    compact_first: bool = false,
    no_fast: bool = false,
    /// Leave out the request's effort update messages and name the turn's
    /// own effort instead.
    no_effort_updates: bool = false,
};

/// `crash_loop`: a start found the turn at the guard. Nothing was sent or
/// saved, and the request ends as `cancelled` does.
pub const Finish = enum { succeeded, cancelled, failed, crash_loop };

/// Opaque saved state. fx stores the bytes and hands them back unchanged.
pub const Record = [32]u8;

/// What the status line shows.
pub const Status = struct {
    kind: Kind,
    /// Set when `kind` is `need_user`; tells fx which prompt to show.
    need: ?Need = null,
    /// Canonical wording, shared by every host.
    text: Text = .{},
    /// A form that fits 46 columns; empty when `text` already does.
    short: Text = .{},

    pub const Kind = enum { clear, waiting, retrying, need_user };

    pub const Need = enum(u8) {
        sign_in = 1,
        quota,
        content_filter,
        rejected,
        too_long,
        /// Bytes 6 and 7 were `crash_loop` and `stale`, the questions a
        /// resume no longer asks (`retired_need_bytes`).
        daily_limit = 8,
    };
};

pub const Text = struct {
    len: u8 = 0,
    bytes: [capacity]u8 = @splat(0),

    /// The most `len` counts. A status that starts with a cause text of
    /// `max_cause_text_bytes` still fits with any countdown and attempt.
    pub const capacity = std.math.maxInt(u8);

    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

/// One request's recovery state. fx holds it and passes it to `step`, but
/// never reads or writes its fields. `State{}` comes before the first `start`.
pub const State = struct {
    phase: Phase = .idle,
    flags: Flags = .{},
    need: ?Status.Need = null,
    /// Sends for this request, including the first.
    attempt: u16 = 0,
    /// The most recent failure, which the status line names.
    cause: ?Failure.Kind = null,
    /// Its `Failure.cause_text`, empty when it had none. Never saved.
    cause_text: Text = .{},
    /// Consecutive failures of `streak_kind`; offline never counts. A
    /// content filter's blocks count here too.
    streak: u8 = 0,
    streak_kind: ?Failure.Kind = null,
    backoff_step: u8 = 0,
    offline_step: u8 = 0,
    /// Jitter state, seeded from `now_ms` at `start` so replays stay exact.
    seed: u32 = 1,
    /// Request time carried over from earlier fx processes.
    carried_ms: u32 = 0,
    /// When this process started or resumed the request.
    started_ms: u64 = 0,
    wait_until_ms: u64 = 0,
    // The rest is never saved.
    fast: bool = false,
    /// The rest of this request goes without its effort update messages. A
    /// new process builds the request again, with them.
    no_effort_updates: bool = false,
    flowing: bool = false,
    retry_label: RetryLabel = .after_failure,
    /// Key of the status line fx is showing; 0 means clear.
    shown: u32 = 0,
    /// When the current wait for a sign-in began. A resend that fails the
    /// same way keeps it, so the status counts the whole wait.
    asked_ms: u64 = 0,
    /// The send on the wire is a resend while waiting for a sign-in.
    polling: bool = false,
    /// The user continued while that resend was on the wire.
    continue_pending: bool = false,
    /// Optional budget in milliseconds from `first_failure_ms` (`fx ask`).
    retry_budget_ms: ?u64 = null,
    /// When the first failure of this request happened, for `retry_budget_ms`.
    first_failure_ms: ?u64 = null,
};

const Phase = enum(u8) { idle = 0, sending = 1, waiting = 2, need_user = 3 };

/// Saved in the record, so every bit is part of the format.
const Flags = packed struct(u8) {
    clean_exit: bool = false,
    no_fast: bool = false,
    compacted: bool = false,
    unused: u5 = 0,
};

const RetryLabel = enum { after_failure, compacting, resuming, after_sign_in, after_user, after_content_filter, without_effort_updates };

// Policy.

/// Waits after dropped, server, and rate-limit failures without a
/// Retry-After hint. The last value repeats for every later wait.
const backoff_ms = [_]u32{ 1_000, 2_000, 4_000, 8_000, 16_000, 30_000 };
/// Waits while offline. Retrying costs nothing then: a failed connect sends
/// nothing billable.
const offline_ms = [_]u32{ 1_000, 2_000, 5_000 };
/// Waits keep 80 to 100 percent of their table value, so retries from many
/// processes spread out without ever passing the 30-second cap.
const jitter_floor_percent: u32 = 80;
/// Consecutive same-kind failures before trying another way. Public so a
/// host that asks a copy of `State` how it would send next can look this far
/// ahead.
pub const escalate_after: u8 = 3;
/// Abrupt deaths of one turn, at any point in it, after which fx stops the
/// turn. A close or a yield is not one (`tests/tla/recovery/Recovery.tla`
/// CrashLoopStops).
pub const crash_loop_after: u8 = 3;
/// The notice at the guard. Its "three" must stay true for `crash_loop_after`.
pub const crash_loop_notice = "This turn crashed fx three times, so fx stopped it. Send a message to go on.";
comptime {
    if (crash_loop_after != 3) @compileError("crash_loop_notice says three crashes");
}

pub fn stopsTurn(crashes: u8) bool {
    return crashes >= crash_loop_after;
}

/// How a turn's last run ended, as its host read it back.
pub const Stop = enum {
    /// fx died with the turn running: a crash or a kill.
    crash,
    /// fx closed the turn: SIGHUP, SIGTERM, a terminal hang-up, or a host
    /// that cut the turn off at its own deadline.
    close,
    /// fx stopped the turn between steps for its host's restart.
    yield,
};

/// The turn's abrupt deaths after `stop`, from the `before` it counted until
/// then: a crash is one more, and a close or a yield is none. Every host
/// counts with this, so the guard reads one count (`stopsTurn`,
/// `tests/tla/recovery/Resume.tla` CrashLoopStops). Saturates at the byte.
pub fn crashesAfter(before: u8, stop: Stop) u8 {
    return switch (stop) {
        .crash => before +| 1,
        .close, .yield => before,
    };
}

/// Resends of a blocked reply in a row before the request needs the user
/// (`tests/tla/recovery/Recovery.tla` FilterBounded).
const content_filter_resends: u8 = 3;
/// How long a wait for a sign-in lasts before the module resends by itself.
/// Long, so a login that stays bad costs one refused request every few
/// minutes (`tests/tla/recovery/RecoveryTimed.tla` PollBounded, PollWaits).
const sign_in_poll_ms: u64 = 180_000;
/// The longest wait the sign-in status counts, so its short form always
/// fits: 999 hours and 59 minutes.
const max_sign_in_wait_seconds: u64 = 999 * 3600 + 59 * 60;
const record_version: u8 = 1;
/// The longest `Failure.cause_text` the status line shows. A custom
/// connection's longest one is 147 bytes: a 64-byte name, a bound such as
/// `86399999 ms`, and its setting.
pub const max_cause_text_bytes = 160;
/// Default retry budget for `fx ask`: 5 minutes from the request's first
/// failure (`tests/tla/recovery/Recovery.tla` BudgetEnds).
pub const default_retry_budget_ms: u64 = 5 * 60 * 1_000;
/// Shortest budget `FX_TEST_RECOVERY_RETRY_BUDGET_MS` may set.
pub const min_test_retry_budget_ms: u64 = 100;

/// Returns `default_retry_budget_ms`, or `value` when it is a whole number of
/// milliseconds from `min_test_retry_budget_ms` to the default.
pub fn retryBudgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_retry_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_retry_budget_ms;
    if (parsed < min_test_retry_budget_ms or parsed > default_retry_budget_ms) return default_retry_budget_ms;
    return parsed;
}

// Events.

/// A new request shows nothing until something goes wrong
/// (`tests/tla/recovery/Recovery.tla` NoFalseAlarm). A turn at the guard ends
/// before anything is decoded, saved, or sent (`tests/tla/recovery/Resume.tla`
/// CrashLoopStops).
fn onStart(state: *State, start: Start, now_ms: u64) Plan {
    if (stopsTurn(start.crashes)) {
        state.* = .{};
        return .{ .finish = .crash_loop };
    }
    if (start.resume_from) |bytes| {
        if (decode(bytes)) |saved| return resumeFrom(state, saved, start, now_ms);
    }
    state.* = .{
        .phase = .sending,
        .attempt = 1,
        .seed = seedFrom(now_ms),
        .started_ms = now_ms,
        .fast = start.fast,
        .retry_budget_ms = start.retry_budget_ms,
    };
    return .{ .save = encode(state, now_ms), .send = .{} };
}

/// A record left by SIGHUP or SIGTERM resumes without a question, and so does
/// one left while waiting, since the downtime already served as the wait
/// (`tests/tla/recovery/Recovery.tla` ResumesAfterClose). A question the record
/// was waiting on, such as a sign-in, is asked again. Any other record resends
/// at once (`tests/tla/recovery/Resume.tla` ResumeNeverAsks).
fn resumeFrom(state: *State, saved: State, start: Start, now_ms: u64) Plan {
    state.* = saved;
    state.fast = start.fast;
    state.started_ms = now_ms;
    state.retry_budget_ms = start.retry_budget_ms;
    state.first_failure_ms = null;
    state.flags.clean_exit = false;
    if (saved.phase == .need_user) {
        // decode guarantees a need for need_user; resending is the safe fallback.
        if (saved.need) |need| return askUser(state, need, now_ms);
    }
    if (start.continues) return sendPlanned(state, now_ms);
    state.retry_label = .resuming;
    return sendNow(state, now_ms, .{});
}

/// The first byte clears any recovery status, so a retry warning never sits
/// over a streaming answer (`tests/tla/recovery/Recovery.tla` StatusHonest).
/// A sign-in resend that gets an answer no longer waits for a sign-in.
fn onResponding(state: *State) Plan {
    if (state.phase != .sending or state.flowing) return .{};
    state.flowing = true;
    state.polling = false;
    state.continue_pending = false;
    if (state.shown == 0) return .{};
    return .{ .status = show(state, .{ .kind = .clear }) };
}

fn onSucceeded(state: *State) Plan {
    if (state.phase != .sending) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .succeeded,
    };
    state.* = .{};
    return plan;
}

fn onFailed(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.phase != .sending) return .{};
    state.flowing = false;
    const polled = state.polling;
    const signed_in = state.continue_pending;
    state.polling = false;
    state.continue_pending = false;
    return switch (failure.kind) {
        // A sign-in wait's own resend that fails on the way says nothing
        // about the login, so the request waits for the sign-in again and fx
        // opens no second one (`tests/tla/recovery/Recovery.tla`
        // PollKeepsSignIn). After a sign-in that finished while it was on
        // the wire, it is an ordinary failure: a short wait, then a resend
        // that loads the new login. The turn loop takes a transient
        // failure's send from that wait, so none goes out at once here.
        .offline, .dropped, .unreadable, .server, .rate_limited, .refused => if (polled and !signed_in)
            waitForSignInAgain(state, now_ms)
        else
            waitAfter(state, failure, now_ms),
        .too_long => if (state.flags.compacted) askUser(state, .too_long, now_ms) else compactAndSend(state, now_ms),
        .rejected => if (failure.updates_refused and !state.no_effort_updates)
            resendWithoutEffortUpdates(state, now_ms)
        else
            askUser(state, .rejected, now_ms),
        // The user signed in while a resend with the old login was on the
        // wire: resend at once with theirs.
        .sign_in => if (signed_in)
            resendAfterSignIn(state, now_ms)
        else if (polled)
            waitForSignInAgain(state, now_ms)
        else
            askSignIn(state, now_ms),
        .quota => askUser(state, .quota, now_ms),
        .daily_limit => askDailyLimit(state, failure.retry_after_ms, now_ms),
        .content_filter => resendAfterContentFilter(state, now_ms),
    };
}

/// While waiting, the countdown changes every second. A resend keeps its
/// retry status until its first byte, however long the model is silent, so
/// a retry on a slow link never reads as plain thinking. A wait for a
/// sign-in counts its time and resends at its end; that resend keeps the
/// sign-in status (`tests/tla/recovery/RecoveryTimed.tla` StatusFresh,
/// PollBounded; `tests/tla/recovery/Recovery.tla` RetryStaysUntilAnswer).
fn onTick(state: *State, now_ms: u64) Plan {
    return switch (state.phase) {
        .waiting => if (now_ms >= state.wait_until_ms)
            sendNow(state, now_ms, .{})
        else
            refresh(state, waitingStatus(state, now_ms)),
        .sending => if (state.polling)
            refresh(state, signInStatus(state, now_ms))
        else
            .{},
        .need_user => if (state.need != .sign_in)
            .{}
        else if (now_ms >= state.wait_until_ms)
            poll(state, now_ms)
        else
            refresh(state, signInStatus(state, now_ms)),
        .idle => .{},
    };
}

/// Whether a user's answer would change anything now: `user_continue`
/// answers a wait for the user, or waits for the answer of a sign-in resend
/// on the wire, and `sign_in_closed` resends a wait for a sign-in. fx traces
/// an answer that would not, since that drops what the user did.
pub fn usesAnswer(state: *const State, event: Event) bool {
    return switch (event) {
        .user_continue => (state.phase == .need_user and state.need != .daily_limit) or (state.phase == .sending and state.polling),
        .sign_in_closed => state.phase == .need_user and state.need == .sign_in,
        else => true,
    };
}

/// The try number of the send the module makes on its own after a failure:
/// the resend on the wire, or the one at the end of the wait. Null for the
/// first send, a send the user's answer or sign-in made, a compacted request,
/// which is a new request rather than a resend, a wait for the user, and an
/// idle request. fx names it on a failed call's line in Ctrl+O.
pub fn nextAutomaticTry(state: *const State) ?u16 {
    return switch (state.phase) {
        .sending => if (state.attempt > 1 and !state.polling and resendsOnItsOwn(state.retry_label)) state.attempt else null,
        .waiting => state.attempt +| 1,
        .idle, .need_user => null,
    };
}

/// Whether a send with this label is one the module made on its own after a
/// failure, with nothing from the user.
fn resendsOnItsOwn(label: RetryLabel) bool {
    return switch (label) {
        .after_failure, .after_content_filter, .without_effort_updates => true,
        .compacting, .resuming, .after_sign_in, .after_user => false,
    };
}

/// The try number of the request's latest send, counted across the fx
/// processes it ran in, as the status line names it: a resumed request
/// goes on from the try that was cut off.
pub fn currentTry(state: *const State) u16 {
    return state.attempt;
}

fn onSignInClosed(state: *State, now_ms: u64) Plan {
    if (state.phase != .need_user or state.need != .sign_in) return .{};
    return poll(state, now_ms);
}

fn onUserContinue(state: *State, now_ms: u64) Plan {
    // A sign-in that finishes while a resend is on the wire waits for that
    // resend's answer, which may already be the good one.
    if (state.phase == .sending and state.polling) {
        state.continue_pending = true;
        return .{};
    }
    if (state.phase != .need_user or state.need == .daily_limit) return .{};
    // The user's answer starts the content filter's count over, so the
    // blocks after it get `content_filter_resends` resends again
    // (`tests/tla/recovery/Recovery.tla` AnswerGivesResends).
    if (state.streak_kind == .content_filter) state.streak = 0;
    const label: RetryLabel = if (state.need) |need| switch (need) {
        .sign_in => .after_sign_in,
        .quota, .content_filter, .rejected, .too_long => .after_user,
        .daily_limit => unreachable,
    } else .after_user;
    state.need = null;
    state.retry_label = label;
    return sendNow(state, now_ms, .{});
}

fn onUserCancel(state: *State) Plan {
    if (state.phase == .idle) return .{};
    const plan: Plan = .{
        .status = if (state.shown != 0) Status{ .kind = .clear } else null,
        .finish = .cancelled,
    };
    state.* = .{};
    return plan;
}

fn onClosing(state: *State, now_ms: u64) Plan {
    if (state.phase == .idle) return .{};
    state.flags.clean_exit = true;
    return .{ .save = encode(state, now_ms) };
}

// Transitions.

/// Every send goes out with a save, so the record always knows whether a
/// send is in flight. The crash-loop guard depends on that
/// (`tests/tla/recovery/Recovery.tla` SaveBeforeSend).
fn sendNow(state: *State, now_ms: u64, extra: Send) Plan {
    state.phase = .sending;
    state.flowing = false;
    state.attempt +|= 1;
    const send: Send = .{
        .compact_first = extra.compact_first,
        .no_fast = state.flags.no_fast,
        .no_effort_updates = state.no_effort_updates,
    };
    return .{
        .save = encode(state, now_ms),
        .send = send,
        .status = show(state, retryingStatus(state)),
    };
}

/// Sends the request a host's restart stopped before it went out: its
/// attempt stays, and the status line shows nothing, as for a new
/// request (`tests/tla/recovery/Recovery.tla` NoFalseAlarm).
fn sendPlanned(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.flowing = false;
    return .{ .save = encode(state, now_ms), .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates } };
}

/// A transient failure waits before the next send, unless a budgeted host
/// (`fx ask`) would pass its budget (`tests/tla/recovery/Recovery.tla`
/// NoHotRetry, BudgetEnds).
fn waitAfter(state: *State, failure: Failure, now_ms: u64) Plan {
    if (state.first_failure_ms == null) state.first_failure_ms = now_ms;
    state.phase = .waiting;
    noteCause(state, failure.kind, failure.cause_text);
    state.retry_label = .after_failure;
    const delay_ms = switch (failure.kind) {
        .offline => offlineDelay(state),
        .dropped, .unreadable, .server, .rate_limited, .refused => transientDelay(state, failure),
        .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter => unreachable, // routed by onFailed
    };
    const requested_delay_ms: u64 = if (failure.kind != .offline) blk: {
        if (failure.retry_after_ms) |hint| if (hint > 0) break :blk hint;
        break :blk delay_ms;
    } else delay_ms;
    if (state.retry_budget_ms) |budget_ms| {
        const elapsed_ms = now_ms -| state.first_failure_ms.?;
        if (elapsed_ms +| requested_delay_ms > budget_ms) {
            const plan: Plan = .{
                .status = if (state.shown != 0) Status{ .kind = .clear } else null,
                .finish = .failed,
            };
            state.* = .{};
            return plan;
        }
    }
    state.wait_until_ms = now_ms +| delay_ms;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, waitingStatus(state, now_ms)),
    };
}

fn offlineDelay(state: *State) u32 {
    const delay = offline_ms[@min(state.offline_step, offline_ms.len - 1)];
    state.offline_step +|= 1;
    return delay;
}

fn transientDelay(state: *State, failure: Failure) u32 {
    state.offline_step = 0;
    noteStreak(state, failure.kind);
    escalate(state, failure.kind);
    // The server's hint replaces this wait's backoff step without advancing
    // it, and no hint waits past the ceiling, a rate limit's included.
    if (failure.retry_after_ms) |hint| {
        if (hint > 0) return @min(hint, backoff_ms[backoff_ms.len - 1]);
    }
    const base = backoff_ms[@min(state.backoff_step, backoff_ms.len - 1)];
    state.backoff_step +|= 1;
    return jittered(state, base);
}

/// Compacting changes the request, so it goes out at once: it is a new
/// request, not a resend of the one that failed.
fn compactAndSend(state: *State, now_ms: u64) Plan {
    state.flags.compacted = true;
    noteCause(state, .too_long, null);
    state.retry_label = .compacting;
    return sendNow(state, now_ms, .{ .compact_first = true });
}

fn askDailyLimit(state: *State, reset_after_ms: ?u32, now_ms: u64) Plan {
    state.phase = .need_user;
    state.need = .daily_limit;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, dailyLimitStatus(reset_after_ms)),
    };
}

fn askUser(state: *State, need: Status.Need, now_ms: u64) Plan {
    if (need == .sign_in) return askSignIn(state, now_ms);
    state.phase = .need_user;
    state.need = need;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, needStatus(need)),
    };
}

/// Starts a wait for a sign-in: the status counts from now, and `poll`
/// resends once `sign_in_poll_ms` passes.
fn askSignIn(state: *State, now_ms: u64) Plan {
    state.asked_ms = now_ms;
    return waitForSignInAgain(state, now_ms);
}

/// Waits for the sign-in again after one of the wait's own resends failed.
/// It keeps the wait's start, so the status counts the whole wait.
fn waitForSignInAgain(state: *State, now_ms: u64) Plan {
    state.wait_until_ms = now_ms +| sign_in_poll_ms;
    state.phase = .need_user;
    state.need = .sign_in;
    state.flowing = false;
    return .{
        .save = encode(state, now_ms),
        .status = show(state, signInStatus(state, now_ms)),
    };
}

/// Resends while waiting for a sign-in, in case the saved login works again:
/// the gateway stopped refusing it, or another fx process signed in. The
/// send keeps the sign-in status, so fx opens no second sign-in for it
/// (`tests/tla/recovery/Recovery.tla` SignInPoll, StatusHonest). A failure
/// the same way waits again.
fn poll(state: *State, now_ms: u64) Plan {
    state.phase = .sending;
    state.need = null;
    state.polling = true;
    state.continue_pending = false;
    state.flowing = false;
    state.attempt +|= 1;
    return .{
        .save = encode(state, now_ms),
        .send = .{ .no_fast = state.flags.no_fast, .no_effort_updates = state.no_effort_updates },
        .status = show(state, signInStatus(state, now_ms)),
    };
}

/// The filter does not block every try, so the module resends a blocked
/// request unchanged at once, as a user's Enter would, up to
/// `content_filter_resends` times in a row. The block after those needs the
/// user: a host that can ask lets them rephrase, and one that cannot ends
/// the turn. The streak counts the blocks: any other failure that counts
/// toward a streak starts it over, offline leaves it as it was, and the
/// user's answer starts it over too, so the blocks after it get the resends
/// again (`tests/tla/recovery/Recovery.tla` FilterBounded).
fn resendAfterContentFilter(state: *State, now_ms: u64) Plan {
    noteStreak(state, .content_filter);
    if (state.streak > content_filter_resends) return askUser(state, .content_filter, now_ms);
    noteCause(state, .content_filter, null);
    state.retry_label = .after_content_filter;
    return sendNow(state, now_ms, .{});
}

/// A provider the AI Gateway falls back to, when the model's own provider
/// fails, can refuse a request's effort update messages, while the request
/// without them is one it answers. So the module sends it again at once
/// without them, and every later send of this request goes without them too.
/// A second refusal needs the user, as any rejected request does
/// (`tests/tla/recovery/Recovery.tla` DropsUpdatesOnce).
fn resendWithoutEffortUpdates(state: *State, now_ms: u64) Plan {
    state.no_effort_updates = true;
    noteCause(state, .rejected, null);
    state.retry_label = .without_effort_updates;
    return sendNow(state, now_ms, .{});
}

fn resendAfterSignIn(state: *State, now_ms: u64) Plan {
    state.need = null;
    state.retry_label = .after_sign_in;
    return sendNow(state, now_ms, .{});
}

/// Records the failure the status line names, with fx's own words for it
/// when they fit.
fn noteCause(state: *State, kind: Failure.Kind, cause_text: ?[]const u8) void {
    state.cause = kind;
    state.cause_text = .{};
    const text = cause_text orelse return;
    if (text.len > max_cause_text_bytes) return;
    @memcpy(state.cause_text.bytes[0..text.len], text);
    state.cause_text.len = @intCast(text.len);
}

fn noteStreak(state: *State, kind: Failure.Kind) void {
    if (state.streak_kind) |previous| {
        if (previous == kind) {
            state.streak +|= 1;
            return;
        }
    }
    state.streak_kind = kind;
    state.streak = 1;
}

fn escalate(state: *State, kind: Failure.Kind) void {
    if (state.streak < escalate_after) return;
    switch (kind) {
        .server => if (state.fast) {
            state.flags.no_fast = true;
        },
        .offline, .dropped, .unreadable, .rate_limited, .too_long, .rejected, .sign_in, .quota, .daily_limit, .content_filter, .refused => {},
    }
}

fn seedFrom(now_ms: u64) u32 {
    const mixed: u32 = @truncate(now_ms ^ (now_ms >> 32));
    return (mixed *% 0x9e3779b9) | 1;
}

fn jittered(state: *State, base_ms: u32) u32 {
    var x = state.seed;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.seed = x;
    const percent = jitter_floor_percent + x % (101 - jitter_floor_percent);
    // percent <= 100, so the result never exceeds base_ms.
    return @intCast(@as(u64, base_ms) * percent / 100);
}

/// Time since the request's first send, across relaunches. Time while no fx
/// process was running is not counted, since the record holds no clock values.
fn elapsedMs(state: *const State, now_ms: u64) u64 {
    return @as(u64, state.carried_ms) +| (now_ms -| state.started_ms);
}

// Wording.

/// The status line's name for a reply the content filter blocked.
const content_filter_name = "Blocked by the content filter";

/// The status line's name for what failed: fx's own words for it, else its
/// kind's. Null for a kind the status line names in its question instead,
/// and when nothing failed. Borrows `state`.
fn causeName(state: *const State) ?[]const u8 {
    if (state.cause_text.len > 0) return state.cause_text.slice();
    const cause = state.cause orelse return null;
    return switch (cause) {
        .offline => "Offline",
        .dropped => "Connection lost",
        .unreadable => "Unreadable reply",
        .server => "Gateway error",
        .refused => "Gateway refused the login",
        .rate_limited => "Rate limited",
        .too_long => "Conversation too long",
        .content_filter => content_filter_name,
        .rejected, .sign_in, .quota, .daily_limit => null,
    };
}

/// The status line's name for the failure the module resends after on its
/// own (`nextAutomaticTry`), so Ctrl+O names that failed call as the status
/// row did. Null when the module makes no such send, or the status line
/// names no failure for it. Borrows `state`.
pub fn automaticRetryCause(state: *const State) ?[]const u8 {
    _ = nextAutomaticTry(state) orelse return null;
    return causeName(state);
}

fn reasonText(state: *const State) []const u8 {
    return causeName(state) orelse "Retrying";
}

/// A wait names the try at its end, as the resend's own line and the failed
/// call's Ctrl+O line do (`nextAutomaticTry`), so one retry reads one way.
fn waitingStatus(state: *const State, now_ms: u64) Status {
    const remaining_ms = state.wait_until_ms -| now_ms;
    const next = Clock.of(@max(1, (remaining_ms +| 999) / 1000));
    return .{
        .kind = .waiting,
        .text = textOf("{s} · retrying in {s} (try {d})", .{ reasonText(state), next.slice(), state.attempt +| 1 }),
    };
}

fn retryingStatus(state: *const State) Status {
    const text = switch (state.retry_label) {
        .compacting => constText("Conversation too long · compacting, then retrying"),
        .resuming => textOf("Resuming the interrupted request (try {d})", .{state.attempt}),
        .after_sign_in => textOf("Signed in · retrying (try {d})", .{state.attempt}),
        .after_user => textOf("Retrying (try {d})", .{state.attempt}),
        // 34 columns, so it needs no short form.
        .without_effort_updates => constText("Retrying without the effort change"),
        // 46 columns, so it needs no short form.
        .after_content_filter => textOf(content_filter_name ++ " · retrying ({d}/{d})", .{
            state.streak,
            content_filter_resends,
        }),
        .after_failure => if (state.cause == .server and state.flags.no_fast)
            textOf("Gateway error · retrying without Fast (try {d})", .{state.attempt})
        else
            textOf("{s} · retrying (try {d})", .{ reasonText(state), state.attempt }),
    };
    return .{ .kind = .retrying, .text = text };
}

/// The wait for a sign-in, with how long it has lasted and when it resends.
fn signInStatus(state: *const State, now_ms: u64) Status {
    const waited = Clock.of(@min((now_ms -| state.asked_ms) / 1000, max_sign_in_wait_seconds));
    const text = if (state.polling)
        textOf("Sign-in expired · waiting {s} · trying again", .{waited.slice()})
    else
        textOf("Sign-in expired · waiting {s} · next try in {s}", .{
            waited.slice(),
            Clock.of(@max(1, (state.wait_until_ms -| now_ms +| 999) / 1000)).slice(),
        });
    return .{
        .kind = .need_user,
        .need = .sign_in,
        .text = text,
        .short = textOf("Sign-in expired · waiting {s}", .{waited.slice()}),
    };
}

fn dailyLimitStatus(reset_after_ms: ?u32) Status {
    const ms = reset_after_ms orelse return needStatus(.daily_limit);
    if (ms == 0) return needStatus(.daily_limit);
    const secs: u64 = @max(1, (@as(u64, ms) +| 999) / 1000);
    const text = if (secs < 60)
        constText("Daily limit reached · resets in under a minute")
    else blk: {
        const hours = secs / 3_600;
        const minutes = (secs % 3_600) / 60;
        break :blk if (hours > 0 and minutes > 0)
            textOf("Daily limit reached · resets in {d} h {d} min", .{ hours, minutes })
        else if (hours > 0)
            textOf("Daily limit reached · resets in {d} h", .{hours})
        else
            textOf("Daily limit reached · resets in {d} min", .{minutes});
    };
    const short: Text = if (text.len > 46) constText("Daily limit reached") else .{};
    return .{ .kind = .need_user, .need = .daily_limit, .text = text, .short = short };
}

fn needStatus(need: Status.Need) Status {
    return switch (need) {
        // askUser routes a sign-in to signInStatus, which counts the wait.
        .sign_in => needOf(need, "Sign-in expired", ""),
        .quota => needOf(need, "Out of credits", ""),
        .daily_limit => needOf(need, "Daily limit reached", ""),
        .content_filter => needOf(
            need,
            content_filter_name ++ " · press Esc and rephrase",
            "Blocked by content filter · Esc, then rephrase",
        ),
        .rejected => needOf(need, "The provider rejected this request · press Esc", ""),
        .too_long => needOf(
            need,
            "Still too long after compacting · press Esc and shorten your message",
            "Still too long · Esc, then shorten it",
        ),
    };
}

fn needOf(need: Status.Need, comptime text: []const u8, comptime short: []const u8) Status {
    return .{ .kind = .need_user, .need = need, .text = constText(text), .short = constText(short) };
}

fn constText(comptime value: []const u8) Text {
    comptime std.debug.assert(value.len <= Text.capacity);
    var text: Text = .{};
    @memcpy(text.bytes[0..value.len], value);
    text.len = value.len;
    return text;
}

/// Formats into a `Text`. Every format here fits the capacity for any
/// attempt or duration, so the fallback exists only to keep `step` total.
fn textOf(comptime format: []const u8, args: anytype) Text {
    var text: Text = .{};
    const written = std.mem.print(&text.bytes, format, args) catch return constText("Recovering");
    text.len = @intCast(written.len);
    return text;
}

/// `12s`, `1m 12s`, or `1h 02m`.
const Clock = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    fn of(seconds: u64) Clock {
        var clock: Clock = .{};
        // 24 bytes hold the longest form: 16 digits of hours plus "h 59m".
        const written = (if (seconds < 60)
            std.mem.print(&clock.bytes, "{d}s", .{seconds})
        else if (seconds < 3600)
            std.mem.print(&clock.bytes, "{d}m {d:0>2}s", .{ seconds / 60, seconds % 60 })
        else
            std.mem.print(&clock.bytes, "{d}h {d:0>2}m", .{ seconds / 3600, seconds % 3600 / 60 })) catch unreachable;
        clock.len = @intCast(written.len);
        return clock;
    }

    fn slice(clock: *const Clock) []const u8 {
        return clock.bytes[0..clock.len];
    }
};

fn statusKey(status: *const Status) u32 {
    if (status.kind == .clear) return 0;
    const key = std.hash.Crc32.hash(status.text.slice());
    return if (key == 0) 1 else key;
}

fn show(state: *State, status: Status) Status {
    state.shown = statusKey(&status);
    return status;
}

/// Emits the status only when its text changed since fx last showed one.
fn refresh(state: *State, status: Status) Plan {
    const key = statusKey(&status);
    if (key == state.shown) return .{};
    state.shown = key;
    return .{ .status = status };
}

// The record.
//
//  0      version
//  1      phase (1 sending, 2 waiting, 3 need_user)
//  2      flags: clean exit, Fast dropped, compacted
//  3      need (0 none)
//  4..5   attempt, little endian
//  6      streak
//  7      unused: written as 0, ignored on read
//  8      backoff step
//  9      cause (0 none)
//  10     streak kind (0 none)
//  11     offline step
//  12..15 request time so far, ms, little endian
//  16..19 reserved, zero: no wait is saved, because a relaunch resends at once
//  20..23 jitter seed, little endian
//  24..27 reserved, zero
//  28..31 CRC-32 of bytes 0 to 27, little endian

fn encode(state: *const State, now_ms: u64) Record {
    var record: Record = @splat(0);
    record[0] = record_version;
    record[1] = @backingInt(state.phase);
    record[2] = @bitCast(state.flags);
    record[3] = if (state.need) |need| @backingInt(need) else 0;
    std.mem.writeInt(u16, record[4..6], state.attempt, .little);
    record[6] = state.streak;
    record[7] = 0;
    record[8] = state.backoff_step;
    record[9] = if (state.cause) |cause| @backingInt(cause) else 0;
    record[10] = if (state.streak_kind) |kind| @backingInt(kind) else 0;
    record[11] = state.offline_step;
    const elapsed = std.math.cast(u32, elapsedMs(state, now_ms)) orelse std.math.maxInt(u32);
    std.mem.writeInt(u32, record[12..16], elapsed, .little);
    std.mem.writeInt(u32, record[20..24], state.seed, .little);
    std.mem.writeInt(u32, record[28..32], std.hash.Crc32.hash(record[0..28]), .little);
    return record;
}

/// Whether `record` was saved by a close that ended its request cleanly
/// (`RequestRecovery.closeActive`). A close is not a death, so a launch that
/// reads this record counts none for the turn (`tests/tla/recovery/Resume.tla`
/// NoFalseCrash). A record this version cannot trust is not clean.
pub fn closedCleanly(record: Record) bool {
    const state = decode(record) orelse return false;
    return state.flags.clean_exit;
}

/// Need bytes older fx wrote for questions this version no longer asks: 6 was
/// the crash-loop question, 7 the day-old one. A record waiting on one of them
/// resends at once.
const retired_need_bytes = [_]u8{ 6, 7 };

/// Returns null for a record this version can't trust: a bad checksum, an
/// unknown version, or a value outside the format.
fn decode(record: Record) ?State {
    if (std.mem.readInt(u32, record[28..32], .little) != std.hash.Crc32.hash(record[0..28])) return null;
    if (record[0] != record_version) return null;
    for (record[16..20]) |byte| {
        if (byte != 0) return null;
    }
    for (record[24..28]) |byte| {
        if (byte != 0) return null;
    }
    var phase = std.enums.fromInt(Phase, record[1]) orelse return null;
    if (phase == .idle) return null;
    const flags: Flags = @bitCast(record[2]);
    if (flags.unused != 0) return null;
    const retired = std.mem.findScalar(u8, &retired_need_bytes, record[3]) != null;
    if (retired and phase != .need_user) return null;
    var need: ?Status.Need = null;
    if (retired) {
        phase = .waiting;
    } else {
        need = optionalFromByte(Status.Need, record[3]) catch return null;
    }
    if ((phase == .need_user) != (need != null)) return null;
    const cause = optionalFromByte(Failure.Kind, record[9]) catch return null;
    const streak_kind = optionalFromByte(Failure.Kind, record[10]) catch return null;
    const seed = std.mem.readInt(u32, record[20..24], .little);
    return .{
        .phase = phase,
        .flags = flags,
        .need = need,
        .attempt = std.mem.readInt(u16, record[4..6], .little),
        .cause = cause,
        .streak = record[6],
        .streak_kind = streak_kind,
        .backoff_step = record[8],
        .offline_step = record[11],
        .seed = if (seed == 0) 1 else seed,
        .carried_ms = std.mem.readInt(u32, record[12..16], .little),
    };
}

fn optionalFromByte(comptime E: type, byte: u8) error{Invalid}!?E {
    if (byte == 0) return null;
    return std.enums.fromInt(E, byte) orelse error.Invalid;
}

// Tests. Production code stays above the first test; the boundary script
// checks that it never acts.

// Simulation: random hosts that follow fx's side of the contract, with
// junk events mixed in, checked against the rules after every step.
