//! When a failed safety review send goes again, and after how long.
//!
//! A review that cannot reach its reviewer tries again for a while before tx
//! holds the action or asks the person. The waits are the main chat's:
//! `src/core/recovery/` decides them, with a budget of two minutes from the
//! review's first failure (`tests/tla/recovery/Recovery.tla` BudgetEnds,
//! `tests/tla/auto_classifier/ReviewWait.tla` RetriesBounded). Only a
//! temporary failure goes again: no path to the server, a lost or cut
//! connection, a send past its deadline, a 5xx, or a 429. A sign-in failure,
//! a refused request, and a content filter end the review at once, since the
//! same send cannot pass (NoRetryAfterPermanent).
//!
//! Like the recovery module, this file performs no I/O, reads no clock, and
//! never allocates. `Reviewer.decide` in `auto_classifier.zig` waits and
//! sends.

const std = @import("std");
const recovery = @import("../recovery/recovery.zig");
const stream_provider = @import("../agent/stream_provider.zig");
const types = @import("../shared/types.zig");

/// How long one review tries again after its first failure.
pub const default_budget_ms: u64 = 2 * 60 * 1_000;
/// The shortest budget `TX_TEST_REVIEW_RETRY_BUDGET_MS` may set.
pub const min_test_budget_ms: u64 = 100;

/// Returns `default_budget_ms`, or `value` when it is a whole number of
/// milliseconds from `min_test_budget_ms` to the default.
pub fn budgetFromValue(value: ?[]const u8) u64 {
    const text = value orelse return default_budget_ms;
    const parsed = std.fmt.parseInt(u64, text, 10) catch return default_budget_ms;
    if (parsed < min_test_budget_ms or parsed > default_budget_ms) return default_budget_ms;
    return parsed;
}

/// Why one review send failed. `kind` decides whether the review tries
/// again; the names tell `/trace` and the person what failed.
pub const Failure = struct {
    kind: Kind,
    /// The error or condition, such as `ConnectionRefused` or
    /// `content_filter`. Static text, so a record can keep it. Empty when
    /// the server answered with `http_status`.
    error_name: []const u8 = "",
    /// The server's HTTP status, or 0 when no status came.
    http_status: u16 = 0,
    /// The server's Retry-After, for `rate_limited` and `server`.
    retry_after_ms: ?u32 = null,

    pub const Kind = enum {
        /// No path to the server; nothing was sent.
        offline,
        /// The connection was lost, or the answer was cut short or garbled.
        dropped,
        /// The send passed its deadline.
        timed_out,
        /// A 5xx, or a provider error the server reported.
        server,
        rate_limited,
        /// 401 or 403, or no credentials to send.
        sign_in,
        /// The server refused the request, as with 400 or 404, or tx could
        /// not send it. The same send cannot pass.
        rejected,
        content_filter,
    };

    /// Whether the review sends again after this failure.
    pub fn temporary(self: Failure) bool {
        return recoveryKind(self.kind) != null;
    }

    /// The failure for an answer with HTTP status `code`.
    pub fn ofHttpStatus(code: u16, retry_after_seconds: ?u64) Failure {
        const kind: Kind = if (code == 401 or code == 403)
            .sign_in
        else if (code == 408 or code == 425)
            .dropped
        else if (code == 429)
            .rate_limited
        else if (types.isRetryableServerStatus(code))
            .server
        else
            .rejected;
        return .{ .kind = kind, .http_status = code, .retry_after_ms = retryAfterMs(kind, retry_after_seconds) };
    }

    /// The failure for a provider's failed answer. Its HTTP status decides
    /// when it has one, and a used-up quota or a needed account change
    /// cannot pass by waiting.
    pub fn ofProvider(failed: stream_provider.Failure) Failure {
        var failure: Failure = if (failed.http_status) |status|
            .ofHttpStatus(@backingInt(status), failed.retry_after_seconds)
        else switch (failed.kind) {
            .rate_limited => .{ .kind = .rate_limited, .retry_after_ms = retryAfterMs(.rate_limited, failed.retry_after_seconds) },
            .server_error, .bad_gateway, .unavailable, .gateway_timeout => .{ .kind = .server, .retry_after_ms = retryAfterMs(.server, failed.retry_after_seconds) },
            .unauthorized, .forbidden => .{ .kind = .sign_in },
            .invalid_request, .request_too_large, .quota_exhausted, .provider_error => .{ .kind = .rejected },
        };
        if (failed.kind == .quota_exhausted or failed.daily_limit or failed.needs_account_change) {
            failure.kind = .rejected;
            failure.retry_after_ms = null;
        }
        failure.error_name = @tagName(failed.kind);
        return failure;
    }

    /// The failure for a completion that finished with `reason`, or null
    /// when its tool calls decide. A content filter refuses the same review
    /// again; a provider error is the server's own failure.
    pub fn ofFinishReason(reason: ?types.ProviderFinishReason) ?Failure {
        return switch (reason orelse return null) {
            .content_filter => .{ .kind = .content_filter, .error_name = "content_filter" },
            .provider_error => .{ .kind = .server, .error_name = "provider_error" },
            .stop, .length, .tool_calls, .other => null,
        };
    }

    /// The failure for a send that ended on `err`. `network` is how tx's
    /// network code classes it (`gateway_client.networkFailureCause`), or
    /// null when it is no network failure, such as a refused certificate.
    pub fn ofError(err: anyerror, network: ?stream_provider.NetworkFailureCause) Failure {
        const kind: Kind = if (err == error.Timeout)
            .timed_out
        else if (network) |cause| switch (cause) {
            .connectivity_lost => .offline,
            .transport_interrupted, .stream_stalled, .unreadable_reply, .unnamed_os_error => .dropped,
        } else .rejected;
        return .{ .kind = kind, .error_name = @errorName(err) };
    }
};

fn retryAfterMs(kind: Failure.Kind, seconds: ?u64) ?u32 {
    if (kind != .rate_limited and kind != .server) return null;
    const value = seconds orelse return null;
    if (value == 0) return null;
    return @intCast(@min(value *| 1_000, std.math.maxInt(u32)));
}

/// The recovery module's kind for a temporary failure, and null for one the
/// review never sends again.
fn recoveryKind(kind: Failure.Kind) ?recovery.Failure.Kind {
    return switch (kind) {
        .offline => .offline,
        .dropped, .timed_out => .dropped,
        .server => .server,
        .rate_limited => .rate_limited,
        .sign_in, .rejected, .content_filter => null,
    };
}

/// What the status line names in place of the failure, so a review's wait
/// reads as the main chat's does, with the review in its place:
/// `Waiting for safety review · retrying in 3s (try 2)`, then
/// `Waiting for safety review · retrying (try 2)` while it sends again.
const review_cause = "Waiting for safety review";

/// The status line the recovery module plans for a review.
pub const Status = recovery.Status;

/// One review's retries, shared by its first and confirming sends, so the
/// budget covers the whole review. `Reviewer.decide` reports each failed
/// send to `failed`, and while it waits asks `due` whether to send again.
/// After each, `takeStatus` gives the status line the module planned, in
/// its own wording and with its own try count, so the review needs no words
/// or numbers of its own.
pub const Retry = struct {
    budget_ms: u64 = default_budget_ms,
    state: recovery.State = .{},
    started: bool = false,
    /// The module's newest status that no one has taken yet.
    pending: ?Planned = null,

    /// A status line the module planned, and the try count a host reports
    /// beside it.
    pub const Planned = struct {
        status: Status,
        /// Sends of the review so far, as the module counts the tries its
        /// text names (`recovery.currentTry`): during the wait for try N,
        /// N - 1; while try N is on the wire, N. This is what a model
        /// request reports for the same text (`types.RouteRecoveryStatus`
        /// `attempt`). A send the module did not make, such as a confirming
        /// review's first or a read round, is not one of them.
        attempt: u16,
    };

    pub const Next = enum {
        /// Wait, asking `due`, then send again.
        wait,
        /// The review ends without a decision.
        stop,
    };

    /// Reports a send that failed at `now_ms`.
    pub fn failed(self: *Retry, failure: Failure, now_ms: u64) Next {
        const kind = recoveryKind(failure.kind) orelse return .stop;
        if (!self.started) {
            _ = recovery.step(&self.state, .{ .start = .{ .retry_budget_ms = self.budget_ms } }, now_ms);
            self.started = true;
        }
        const plan = recovery.step(&self.state, .{ .failed = .{
            .kind = kind,
            .retry_after_ms = failure.retry_after_ms,
            .cause_text = review_cause,
        } }, now_ms);
        // A temporary failure either waits or, past the budget, finishes.
        if (plan.finish != null or plan.send != null) return .stop;
        self.note(plan);
        return .wait;
    }

    /// Whether the wait after the last failure is over at `now_ms`, so the
    /// next send goes now. Call it at least once a second while waiting,
    /// so the countdown the module plans each second reaches the screen.
    pub fn due(self: *Retry, now_ms: u64) bool {
        const plan = recovery.step(&self.state, .tick, now_ms);
        self.note(plan);
        return plan.send != null;
    }

    /// The status line the module planned since the last call, or null when
    /// it is unchanged: a wait with its countdown after `failed` and each
    /// second of the wait, and the resend's own line once `due` is true.
    pub fn takeStatus(self: *Retry) ?Planned {
        const planned = self.pending;
        self.pending = null;
        return planned;
    }

    /// The try the module sends on its own after the wait, as its text names
    /// it, or null when it sends none.
    pub fn nextTry(self: *const Retry) ?u16 {
        return recovery.nextAutomaticTry(&self.state);
    }

    fn note(self: *Retry, plan: recovery.Plan) void {
        const status = plan.status orelse return;
        self.pending = .{ .status = status, .attempt = recovery.currentTry(&self.state) };
    }
};
