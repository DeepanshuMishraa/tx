//! When remote setup sends one of its requests again (R1.5, R3.3). Pure: no I/O, no clock, no
//! allocation. The caller sends, measures, waits, and counts; this file only decides.
//!
//! Only a safe method is sent again, and only after a failure that may pass: no answer (the
//! connection failed or broke, or the request ran past its deadline), a 408, a 429, or a 5xx.
//! A POST is never sent again, because the server may have acted on it. A 401 or 403 is a sign-in
//! failure and is never sent again. `tests/tla/runner/RunnerSetup.tla` `SetupGetCapped` and
//! `NoSetupPostResent` model the cap and the POST rule.
const std = @import("std");

/// The first send and one more.
pub const max_sends: u8 = 2;
/// The pause before the second send.
pub const retry_wait_ms: i64 = 500;
/// The time from the start of the first send to the end of the last one.
pub const budget_ms: i64 = 20_000;
/// A second send that would get less time than this, or than one full deadline when that is
/// shorter, is not sent.
pub const min_retry_deadline_ms: i64 = 1_000;

/// What one send of a request ended with.
pub const Result = union(enum) {
    /// The server answered with this HTTP status.
    status: u16,
    /// No answer came: the connection failed or broke, or the request ran past its deadline.
    no_answer,
    /// The call ended for a reason a second send cannot change: a cancel, a reply over the size
    /// cap, or a path tx could not build.
    stopped,
};

pub const Send = struct {
    method: std.http.Method,
    result: Result,
    /// The sends of this request so far, the one that gave `result` included.
    sends: u8,
    /// From the start of the first send to now.
    elapsed_ms: i64,
    /// The deadline one send gets when the budget allows it.
    request_deadline_ms: i64,
};

pub const Plan = union(enum) {
    /// Keep `result`: it is the answer, or the last failure.
    done,
    /// Wait `wait_ms`, then send the same request again within `deadline_ms`.
    send_again: struct { wait_ms: i64, deadline_ms: i64 },
};

pub fn plan(send: Send) Plan {
    if (!send.method.safe()) return .done;
    if (send.request_deadline_ms <= 0) return .done;
    if (send.sends >= max_sends) return .done;
    if (!mayPass(send.result)) return .done;
    const left_ms = budget_ms - send.elapsed_ms - retry_wait_ms;
    const deadline_ms = @min(send.request_deadline_ms, left_ms);
    if (deadline_ms < @min(min_retry_deadline_ms, send.request_deadline_ms)) return .done;
    return .{ .send_again = .{ .wait_ms = retry_wait_ms, .deadline_ms = deadline_ms } };
}

/// Whether a second send can get another result.
fn mayPass(result: Result) bool {
    return switch (result) {
        .no_answer => true,
        .stopped => false,
        .status => |code| code == 408 or code == 429 or (code >= 500 and code <= 599),
    };
}

// --- Tests ---------------------------------------------------------------
