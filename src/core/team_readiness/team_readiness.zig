//! Decides what fx knows about each Vercel team of an fx login before the
//! person picks one, which row the team list offers, and what a pick does.
//!
//! The team list (`/v2/teams`) can mark a team `limited`: the login has not
//! signed in to it, for example through the team's SAML single sign-on. fx
//! asks AI Gateway for every other team's model list when the list loads,
//! and the answers decide each row. Only a lasting answer refuses a team; a
//! passing failure is asked again within a cap. A team that needs a sign-in
//! is never refused: picking it starts Vercel's step-up sign-in for that
//! team.
//!
//! The module performs no I/O, reads no clock, never allocates, and imports
//! only the standard library. Its callers carry out its answers.
//! `tests/tla/team_readiness/TeamPick.tla` models it (design A, `list_check`).

/// Requests fx sends for one team's model list before it stops asking
/// (`tests/tla/team_readiness/TeamPick.tla` RetriesBounded, MaxTries).
pub const max_tries_per_team: u8 = 2;

/// How long fx waits before it asks again after a passing failure.
pub const retry_wait_ms: u32 = 1_000;

/// Teams fx checks when the list loads. A row past the cap is checked when
/// the person picks it.
pub const max_checked_teams: usize = 16;

/// Model list requests in flight at once while the list loads.
pub const max_checks_in_flight: usize = 4;

/// How long the list waits for its checks before it opens. A team still
/// unanswered then stays `unchecked`, and a pick of it asks first.
pub const max_check_wait_ms: u32 = 4_000;

/// Why `/v2/teams` marked a team `limited`.
pub const LimitedBy = struct {
    scope: bool = false,
    mfa: bool = false,
    invalidated: bool = false,
};

/// One team as the team list describes it.
pub const Listed = struct {
    limited: bool = false,
    limited_by: LimitedBy = .{},
    saml_enforced: bool = false,
};

/// The answer to one model list request for a team.
pub const Answer = union(enum) {
    /// HTTP 200 with this many models.
    models: usize,
    /// Any other HTTP status.
    http_status: u16,
    /// No answer: the connection failed or the request timed out.
    no_answer,
};

/// Why AI Gateway will not serve a team for this login.
pub const Refusal = enum {
    /// HTTP 403.
    no_access,
    /// HTTP 401 for this team, while the login may work for others.
    login_not_accepted_here,
    /// HTTP 200 with an empty model list.
    no_models,
    /// Another 4xx status, such as 402.
    refused,
};

/// What fx knows about one team.
pub const State = union(enum) {
    /// Not asked yet: past `max_checked_teams`, or the check was cancelled.
    unchecked,
    usable,
    refused: struct { reason: Refusal, http_status: u16 },
    /// The login must sign in to this team first; `saml` says whether the
    /// team enforces SAML single sign-on.
    needs_team_sign_in: struct { saml: bool },
    /// A passing failure that lasted through every try. `http_status` is 0
    /// when there was no answer.
    busy: struct { http_status: u16 },

    /// Whether the list may offer this row as the default.
    fn offerable(self: State) bool {
        return switch (self) {
            .unchecked, .usable, .busy => true,
            .refused, .needs_team_sign_in => false,
        };
    }
};

/// The state a team starts in, from the team list alone. A `limited` team
/// needs a sign-in and gets no request; every other team is asked.
pub fn fromList(listed: Listed) State {
    if (!listed.limited) return .unchecked;
    return .{ .needs_team_sign_in = .{ .saml = listed.saml_enforced } };
}

/// What fx does after one answer.
pub const Next = union(enum) {
    settled: State,
    /// Ask again after this many milliseconds.
    retry_after_ms: u32,
};

/// Turns the answer to request number `tries_before + 1` into a state, or a
/// retry while a passing failure has tries left
/// (`tests/tla/team_readiness/TeamPick.tla` PassingNeverRefused, RetriesBounded).
pub fn afterAnswer(tries_before: u8, answer: Answer) Next {
    const passing_status: u16 = switch (answer) {
        .models => |count| return .{ .settled = if (count > 0)
            .usable
        else
            .{ .refused = .{ .reason = .no_models, .http_status = 200 } } },
        .no_answer => 0,
        .http_status => |status| switch (status) {
            401 => return refusedWith(.login_not_accepted_here, status),
            403 => return refusedWith(.no_access, status),
            429, 500...599 => status,
            else => return refusedWith(.refused, status),
        },
    };
    if (tries_before + 1 < max_tries_per_team) return .{ .retry_after_ms = retry_wait_ms };
    return .{ .settled = .{ .busy = .{ .http_status = passing_status } } };
}

fn refusedWith(reason: Refusal, status: u16) Next {
    return .{ .settled = .{ .refused = .{ .reason = reason, .http_status = status } } };
}

/// Whether AI Gateway refused the login itself: every team fx asked about
/// answered 401. A 401 for one team while another team is served or still
/// open is that team's refusal (`tests/tla/team_readiness/TeamPick.tla` TeamLevel401NotLogin).
/// `rows` is a slice whose items have a `state: State` field.
pub fn loginRefusedEverywhere(rows: anytype) bool {
    var asked: usize = 0;
    for (rows) |row| switch (row.state) {
        .needs_team_sign_in => {},
        .refused => |refused| {
            if (refused.reason != .login_not_accepted_here) return false;
            asked += 1;
        },
        .unchecked, .usable, .busy => return false,
    };
    return asked > 0;
}

/// The row the list offers: the saved team when fx can use it, else the
/// first team it can use, else a team that needs a sign-in, so Enter starts
/// that sign-in, else the saved team (`tests/tla/team_readiness/TeamPick.tla` NeverDefaultKnownRefused,
/// KnowableDefaultNotRefused). `rows` is a slice whose items have a
/// `state: State` field.
pub fn defaultIndex(rows: anytype, saved: ?usize) usize {
    if (saved) |index| {
        if (index < rows.len and rows[index].state.offerable()) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state.offerable()) return index;
    }
    if (saved) |index| {
        if (index < rows.len and rows[index].state == .needs_team_sign_in) return index;
    }
    for (rows, 0..) |row, index| {
        if (row.state == .needs_team_sign_in) return index;
    }
    return if (saved) |index| (if (index < rows.len) index else 0) else 0;
}

/// The mark a team row shows, or "" for a team fx can use or has not asked
/// about. The TUI team column and `fx teams` show the same marks.
pub fn rowMark(state: State) []const u8 {
    return switch (state) {
        .usable, .unchecked => "",
        .busy => "AI Gateway busy",
        .needs_team_sign_in => |needs| if (needs.saml) "needs SSO sign-in" else "needs sign-in",
        .refused => |refused| switch (refused.reason) {
            .no_access => "no access",
            .login_not_accepted_here => "no access (HTTP 401)",
            .no_models => "no models",
            .refused => "refused by AI Gateway",
        },
    };
}

/// What a pick of a row does.
pub const PickPlan = enum {
    /// Switch now, with the model list fx already has.
    switch_now,
    /// Switch, and warn that AI Gateway did not answer for the team.
    switch_with_warning,
    /// Ask AI Gateway about the team first.
    check_first,
    /// Say why the team cannot be used, and keep the list open.
    show_refusal,
    /// Start Vercel's step-up sign-in for the team, and wait for it.
    sign_in_to_team,
};

pub fn pickPlan(state: State) PickPlan {
    return switch (state) {
        .usable => .switch_now,
        .busy => .switch_with_warning,
        .unchecked => .check_first,
        .refused => .show_refusal,
        .needs_team_sign_in => .sign_in_to_team,
    };
}

/// What fx does when a team sign-in finishes.
pub const SignInPlan = enum {
    /// Save the new login and select the team.
    select,
    /// Save the new login and select the team, with the warning that AI
    /// Gateway did not answer for it.
    select_with_warning,
    /// Keep the old login: the team still needs a sign-in for the new one.
    keep_old_still_limited,
    /// Keep the old login: AI Gateway refuses the team for the new one.
    keep_old_refused,
    /// Keep the old login: the new login's team list has no such team, for
    /// example because the browser signed in to another Vercel account.
    keep_old_team_missing,
};

/// Decides from the target team's state with the new login, or null when
/// the new login's team list does not have the team
/// (`tests/tla/team_readiness/TeamPick.tla` SsoSuccessSelectsTeam, OldLoginKeptOnFailedSso).
pub fn afterTeamSignIn(target_with_new_login: ?State) SignInPlan {
    const state = target_with_new_login orelse return .keep_old_team_missing;
    return switch (state) {
        .usable => .select,
        .busy, .unchecked => .select_with_warning,
        .needs_team_sign_in => .keep_old_still_limited,
        .refused => .keep_old_refused,
    };
}

/// Whether a team sign-in's plan saves the new login. Every other plan
/// keeps the old login and revokes the new one.
pub fn savesNewLogin(plan: SignInPlan) bool {
    return switch (plan) {
        .select, .select_with_warning => true,
        .keep_old_still_limited, .keep_old_refused, .keep_old_team_missing => false,
    };
}

/// Whether a team the old login could use is lost with the new one. A SAML
/// grant belongs to one login, so a step-up for one team can lose another
/// (`tests/tla/team_readiness/TeamPick.tla` SwapLossTold). `with_new_login` is null when the new
/// login's team list no longer has the team.
pub fn lostWithNewLogin(with_old_login: State, with_new_login: ?State) bool {
    if (with_old_login != .usable) return false;
    const now = with_new_login orelse return true;
    return now == .refused or now == .needs_team_sign_in;
}
