//! The retry plan for one sandbox call (V3, V5, V6, V7). Pure: no I/O, no clock, no allocation.
//! Callers carry out the plan and keep the budget they pass in. Each row below is one test.

/// The call being answered. `exec` is the command request itself.
pub const Step = enum { user, setup, generation, marker, push, patch, extend, exec };

/// A remote run recovers a session. An isolated run never does (I3).
pub const Mode = enum { remote, isolated };

/// What the call's answer says.
pub const Outcome = union(enum) {
    ok,
    /// The push's answer that the folder is missing (V5, `Cannot open`).
    cannot_open,
    /// 404 or 410: the session or the sandbox is gone (V3).
    gone: u16,
    /// Any other failure. The caller keeps its own detail.
    failed: u16,
};

/// What the run already used: one repair (a push, V5) and one resume (every session call before exec, V3).
/// The budget is per run, so it is never reset inside one run.
pub const Used = struct {
    repaired: bool = false,
    recovered: bool = false,
};

pub const Refusal = enum {
    /// The folder is still missing after one repair (V5).
    folder_missing,
    /// The session ended, and recovery is not allowed or is already used (V3).
    session_ended,
    /// The command request got 404 or 410 before its command line, and this run cannot resume: the command
    /// did not run (V3, V6, V7).
    not_sent,
    /// Any other failure. The caller keeps its own detail.
    failed,
};

pub const Plan = union(enum) {
    done,
    /// Repair the folder once, then send the call again (V5).
    repair,
    /// One resume GET, then send the call again (V3).
    resume_session,
    refuse: Refusal,
};

/// The one definition of which statuses mean a gone session (V3).
pub fn statusOutcome(status: u16) Outcome {
    return if (status == 404 or status == 410) .{ .gone = status } else .{ .failed = status };
}

/// V13: a 401 or 403 from a call before the exec means Vercel rejected the login, so the run stops (N11).
pub fn loginRejected(status: u16) bool {
    return status == 401 or status == 403;
}

pub fn plan(step: Step, mode: Mode, outcome: Outcome, used: Used) Plan {
    return switch (outcome) {
        .ok => .done,
        .cannot_open => if (step == .push and !used.repaired)
            .repair
        else
            .{ .refuse = if (step == .push) .folder_missing else .failed },
        .gone => if (step == .exec)
            (if (mode == .remote and !used.recovered) Plan.resume_session else Plan{ .refuse = .not_sent })
        else if (mode == .isolated or used.recovered)
            .{ .refuse = .session_ended }
        else
            .resume_session,
        .failed => .{ .refuse = .failed },
    };
}
