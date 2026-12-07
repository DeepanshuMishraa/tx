//! Pure refresh and token-response rules for Google DPoP-bound plan logins.
//!
//! No I/O, no clock, and no allocation (`RULES.md` R1.5). The caller takes the
//! cross-process lock, reads the saved login inside the lock, asks `decide`,
//! and runs the plan (`tests/tla/gemini_auth/GeminiDpopRefresh.tla`).

const std = @import("std");

/// Refresh when 300 seconds or fewer remain on the access token.
pub const refresh_margin_s: i64 = 300;
/// Cap `use_dpop_nonce` retries at one per refresh (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` NonceRetryAtMostOnce).
pub const max_nonce_retries: u8 = 1;
/// Cap `invalid_dpop_proof` clock-sync retries at one per refresh.
pub const max_clock_retries: u8 = 1;

pub const SavedAccess = struct {
    access_token: []const u8,
    access_token_expires_at_s: i64,
    refresh_token_expires_at_s: i64,
};

pub const Decision = union(enum) {
    adopt,
    refresh,
    sign_in_required,
};

/// Decides inside the refresh lock whether to adopt a live saved access token,
/// refresh it, or ask the person to sign in again.
pub fn decide(saved: ?SavedAccess, rejected_access_token: ?[]const u8, now_s: i64) Decision {
    const current = saved orelse return .sign_in_required;
    // Do not adopt or refresh after the 7-day grant ends (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` NoUseAfterExpiry).
    if (current.refresh_token_expires_at_s <= now_s) return .sign_in_required;

    if (current.access_token.len == 0) return .refresh;
    if (rejected_access_token) |rejected| {
        if (std.mem.eql(u8, current.access_token, rejected)) return .refresh;
    }

    const remaining_s = @as(i128, current.access_token_expires_at_s) - @as(i128, now_s);
    if (remaining_s > refresh_margin_s) return .adopt;
    return .refresh;
}

pub const Attempt = struct {
    nonce_retries: u8 = 0,
    clock_retries: u8 = 0,

    pub fn afterNonceRetry(self: Attempt) Attempt {
        return .{
            .nonce_retries = self.nonce_retries +| 1,
            .clock_retries = self.clock_retries,
        };
    }

    pub fn afterClockRetry(self: Attempt) Attempt {
        return .{
            .nonce_retries = self.nonce_retries,
            .clock_retries = self.clock_retries +| 1,
        };
    }
};

pub const HttpResponse = struct {
    status: u16,
    error_code: ?[]const u8 = null,
    dpop_nonce: ?[]const u8 = null,
    date_header_s: ?i64 = null,
};

pub const TokenResponse = union(enum) {
    offline,
    timeout,
    http: HttpResponse,
};

pub const Step = union(enum) {
    save: SavePlan,
    retry_with_nonce: NonceRetry,
    retry_with_clock: ClockRetry,
    clear_login,
    keep_and_fail,

    pub const SavePlan = struct {
        dpop_nonce: ?[]const u8 = null,
    };

    pub const NonceRetry = struct {
        dpop_nonce: []const u8,
    };

    pub const ClockRetry = struct {
        server_time_s: i64,
    };
};

/// Chooses the next step after one `POST /token` refresh attempt.
pub fn onTokenResponse(attempt: Attempt, response: TokenResponse) Step {
    return switch (response) {
        // Never clear saved tokens on offline or timeout (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` ClearOnlyWithCause).
        .offline, .timeout => .keep_and_fail,
        .http => |http| onHttpResponse(attempt, http),
    };
}

fn onHttpResponse(attempt: Attempt, http: HttpResponse) Step {
    if (http.status == 200) {
        return .{ .save = .{ .dpop_nonce = nonEmpty(http.dpop_nonce) } };
    }
    if (http.status != 400) {
        // Keep stored tokens on 429, 5xx, and unexpected HTTP statuses (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` ClearOnlyWithCause).
        return .keep_and_fail;
    }

    const code = http.error_code orelse return .keep_and_fail;
    if (std.mem.eql(u8, code, "use_dpop_nonce")) {
        // Retry at most once per refresh (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` NonceRetryAtMostOnce).
        if (attempt.nonce_retries >= max_nonce_retries) return .keep_and_fail;
        const nonce = nonEmpty(http.dpop_nonce) orelse return .keep_and_fail;
        return .{ .retry_with_nonce = .{ .dpop_nonce = nonce } };
    }
    if (std.mem.eql(u8, code, "invalid_dpop_proof")) {
        if (attempt.clock_retries >= max_clock_retries) return .keep_and_fail;
        const server_time_s = http.date_header_s orelse return .keep_and_fail;
        return .{ .retry_with_clock = .{ .server_time_s = server_time_s } };
    }
    // Clear the saved login only on explicit grant or client revocation (`tests/tla/gemini_auth/GeminiDpopRefresh.tla` ClearOnlyWithCause).
    if (std.mem.eql(u8, code, "invalid_grant") or std.mem.eql(u8, code, "unauthorized_client")) {
        return .clear_login;
    }
    return .keep_and_fail;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const slice = value orelse return null;
    return if (slice.len == 0) null else slice;
}
