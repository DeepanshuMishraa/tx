//! Plans the token requests of one command-auth connection: send the held
//! token, join or start a helper run, deliver a printed token, fail, or stop
//! a run. Each function is one action of tests/tla/configured_provider/
//! ConfiguredAuth.tla (design "b") for a single connection. Pure: no I/O,
//! no clock, no allocation.

/// Token generation. 1 is the first token a helper prints.
pub const Gen = u32;

pub const Reason = enum { helper };

pub const max_waiters: u16 = 1024;

pub const State = struct {
    /// 0 means no token is held.
    cached: Gen = 0,
    cached_expired: bool = false,
    running: bool = false,
    waiters: u16 = 0,
    newest: Gen = 0,
    /// Set by `shutdown`: every later request fails.
    closed: bool = false,
};

pub const Plan = union(enum) {
    /// Send now with this token.
    send: Gen,
    /// Join the run already in flight.
    wait,
    /// Start a helper run, then wait on it.
    start_and_wait,
    /// Give this token to every waiting request.
    deliver: Gen,
    /// End every waiting request with this reason.
    fail_waiters: Reason,
    /// End the calling request.
    fail: Reason,
    /// Stop the helper: nobody waits on it.
    stop_run,
    none,
};

/// ConfiguredAuth.tla Begin and Replay.
pub fn need(state: *State) Plan {
    if (state.closed) return .{ .fail = .helper };
    if (state.cached != 0 and !state.cached_expired) return .{ .send = state.cached };
    return joinOrStart(state);
}

/// ConfiguredAuth.tla Shutdown. The run stops, nobody waits on it, and every
/// later request fails.
pub fn shutdown(state: *State) Plan {
    state.closed = true;
    state.waiters = 0;
    if (!state.running) return .none;
    state.running = false;
    return .stop_run;
}

/// ConfiguredAuth.tla Collect. A woken request takes the token its connection
/// holds only while that token is not marked expired. Otherwise it plans again.
pub fn deliverable(state: *const State, has_token: bool) bool {
    return has_token and state.cached != 0 and !state.cached_expired;
}

/// ConfiguredAuth.tla HelperPrints.
pub fn printed(state: *State) Plan {
    if (!state.running) return .none;
    state.newest += 1;
    state.cached = state.newest;
    state.cached_expired = false;
    state.running = false;
    state.waiters = 0;
    return .{ .deliver = state.newest };
}

/// ConfiguredAuth.tla HelperFails and Deadline.
pub fn runEnded(state: *State) Plan {
    if (!state.running) return .none;
    state.running = false;
    state.waiters = 0;
    return .{ .fail_waiters = .helper };
}

/// ConfiguredAuth.tla Reject's cache step. The transport calls it on every
/// 401; the one replay is decided by `auth_transition.decideAuthReplay`, and
/// the replay asks for a token with `need`, as a new request does.
pub fn refused(state: *State, sent: Gen) void {
    if (sent != 0 and state.cached == sent) {
        state.cached = 0;
        state.cached_expired = false;
    }
}

/// ConfiguredAuth.tla Expire. Gen 0 means no token, so it never marks one.
pub fn expired(state: *State, gen: Gen) void {
    if (gen != 0 and state.cached == gen) state.cached_expired = true;
}

/// ConfiguredAuth.tla Cancel. `was_waiting` is false when the request had
/// already sent its token, so it held no place in a run.
pub fn cancelled(state: *State, was_waiting: bool) Plan {
    if (!was_waiting) return .none;
    if (state.waiters > 0) state.waiters -= 1;
    if (state.waiters == 0 and state.running) {
        state.running = false;
        return .stop_run;
    }
    return .none;
}

fn joinOrStart(state: *State) Plan {
    if (state.waiters == max_waiters) return .{ .fail = .helper };
    state.waiters += 1;
    if (state.running) return .wait;
    state.running = true;
    return .start_and_wait;
}
