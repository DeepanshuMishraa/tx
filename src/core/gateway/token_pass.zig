//! Token Pass is Vercel's monthly credit for a small set of featured
//! open-weight models. AI Gateway serves them through the `token-pass`
//! provider and bills them to the team's Token Pass credit while it lasts,
//! whatever credential the request uses. See
//! https://vercel.com/docs/ai-gateway/token-pass.
//!
//! AI Gateway marks each model a team's Token Pass pays for with
//! `token_pass: true` in the coding-agent model catalog, and only for a team
//! with an active pass, so fx keeps no list of its own. fx learns that a team
//! has Token Pass from those marks, from the credits endpoint, which it asks
//! when a session starts, and from a response that names `token-pass` as the
//! provider that served it. Until then, and for a team without Token Pass, fx
//! shows nothing about Token Pass. This file imports only the standard
//! library and `durable_model.zig`; `token_pass_team.zig` holds what the
//! process knows of its team.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const durable_model = @import("../shared/durable_model.zig");

/// The model an AI Gateway session starts on when the team has Token Pass
/// and nothing else chose the model.
pub const default_model = "deepseek/deepseek-v4.1-flash";

/// What fx says when it starts a session on `default_model`.
pub const default_model_notice = "Token Pass is active, so fx uses " ++ default_model ++ ". Change it with /model.";

/// The most Token Pass models fx keeps for a team, and the bytes their IDs
/// share. A team's pass pays for a handful of models; one ID may be as long as
/// any saved model ID (`durable_model.max_bytes`), and a mark past either
/// limit is dropped, and the trace says so.
pub const max_team_models = 64;
pub const max_team_model_bytes = 8 * 1024;

/// The models AI Gateway marks as paid by a team's Token Pass, in a fixed
/// buffer so any thread can take a copy without allocating. The IDs share
/// one pool, so a copy stays small however long one ID is.
pub const TeamModels = struct {
    bytes: [max_team_model_bytes]u8 = undefined,
    ends: [max_team_models]u16 = @splat(0),
    count: u8 = 0,

    /// Adds `id`. Returns false when the set is full, the pool has no room,
    /// or `id` is empty or longer than a saved model ID.
    pub fn add(self: *TeamModels, id: []const u8) bool {
        if (self.contains(id)) return true;
        if (self.count == max_team_models or id.len == 0 or id.len > durable_model.max_bytes) return false;
        const start = self.used();
        if (id.len > self.bytes.len - start) return false;
        @memcpy(self.bytes[start..][0..id.len], id);
        self.ends[self.count] = @intCast(start + id.len);
        self.count += 1;
        return true;
    }

    pub fn contains(self: *const TeamModels, id: []const u8) bool {
        for (0..self.count) |index| {
            if (std.ascii.eqlIgnoreCase(self.idAt(index), id)) return true;
        }
        return false;
    }

    fn used(self: *const TeamModels) usize {
        return if (self.count == 0) 0 else self.ends[self.count - 1];
    }

    fn idAt(self: *const TeamModels, index: usize) []const u8 {
        const start: usize = if (index == 0) 0 else self.ends[index - 1];
        return self.bytes[start..self.ends[index]];
    }
};

/// What fx knows of a team's Token Pass: whether the team has one, and the
/// models AI Gateway marks as paid by it.
pub const Team = struct {
    has_pass: bool = false,
    models: TeamModels = .{},

    /// Whether Token Pass credit pays for `model` for this team.
    pub fn paysFor(self: *const Team, model: []const u8) bool {
        return self.has_pass and self.models.contains(model);
    }
};

/// What AI Gateway last said about a team's Token Pass.
pub const Answer = enum { has_pass, no_pass };

/// The model a session starts on when nothing chose it: the Token Pass
/// default for a team with Token Pass, and `builtin_default` otherwise.
fn startModel(builtin_default: []const u8, has_pass: bool) []const u8 {
    return if (has_pass) default_model else builtin_default;
}

/// The start model for a session still on one of the two start models, or
/// null when it runs another model, which keeps its place. The caller
/// decides that nothing else chose the session's model.
pub fn startModelFor(current: []const u8, builtin_default: []const u8, has_pass: bool) ?[]const u8 {
    if (!std.mem.eql(u8, current, builtin_default) and !std.mem.eql(u8, current, default_model)) return null;
    return startModel(builtin_default, has_pass);
}

/// Whether fx offers Fast mode for a model that `supports_fast_mode`, where
/// `paid_by_pass` says the team's Token Pass pays for it. Token Pass credit
/// does not pay for Fast mode, so such a model offers none.
pub fn offersFastMode(paid_by_pass: bool, supports_fast_mode: bool) bool {
    return supports_fast_mode and !paid_by_pass;
}

/// How a credential names its team, for the saved answer.
pub const IdentityKind = enum {
    /// fx login: the account and the team it chose. Its token changes as it
    /// renews, so the token is not part of the identity.
    login,
    /// An AI Gateway API key, which belongs to one team.
    api_key,
    /// A Vercel OIDC token: the team and project its claims name. The token
    /// renews often, and its claims stay the same.
    oidc,
    /// A token fx cannot name across renewals, such as an OIDC token without
    /// those claims: named by its team alone, for one run, and fx saves no
    /// answer for it.
    session_token,
};

/// The length of an `identity`: hex of the first 16 bytes of a SHA-256.
pub const identity_len = 32;

/// A name for the credential's team that holds no secret: a hash of `kind`,
/// `subject` (the account ID for a login, the key for an API key, the team
/// and project for an OIDC token), and the team fx sends with requests.
/// Writes into `buf` and returns it.
pub fn identity(buf: *[identity_len]u8, kind: IdentityKind, subject: []const u8, team: ?[]const u8) []const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@tagName(kind));
    hash.update(&.{0});
    hash.update(subject);
    hash.update(&.{0});
    hash.update(team orelse "");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    buf.* = std.fmt.bytesToHex(digest[0 .. identity_len / 2].*, .lower);
    return buf;
}

/// The provider AI Gateway reports for a request Token Pass served.
const provider_slug = "token-pass";

/// Where a team buys Token Pass.
pub const purchase_url = "https://vercel.com/get/token-pass";

/// The dim line under the Vercel team notice for a team that AI Gateway says
/// has no active Token Pass.
/// "Vercel Token Pass" is an OSC 8 link to `purchase_url`, so the terminal
/// shows the name and not the address.
pub const offer_line = "Get $150 of tokens for $30 with \x1b]8;;" ++ purchase_url ++ "\x1b\\Vercel Token Pass\x1b]8;;\x1b\\.";

/// Plain-text form of `offer_line` for CLI output where OSC 8 escapes are not
/// rendered.
pub const plain_offer_line = "Get $150 of tokens for $30 with Vercel Token Pass (" ++ purchase_url ++ ").";

/// Confirmation line when a team has an active Token Pass and no balance was
/// returned.
pub const active_line = "Vercel Token Pass is active.";

/// How a Token Pass login or team notice formats links.
pub const LinkStyle = enum { osc8, plain };

/// What fx shows under a Vercel login or team selection notice.
pub const TeamNotice = union(enum) {
    /// The team has an active Token Pass, with its raw remaining credit when
    /// AI Gateway returned one.
    active: ?[]const u8,
    /// AI Gateway explicitly said the team has no active Token Pass.
    offer,
    /// Neither `/credits` nor the model catalog proved Token Pass status.
    none,
};

/// Decides what Token Pass notice to show at login or team selection.
/// A credits reply from this run wins over catalog marks; a catalog without
/// marks proves nothing when `/credits` did not answer.
pub fn resolveTeamNotice(
    credits_answer: ?Answer,
    remaining: ?[]const u8,
    catalog_has_marks: bool,
) TeamNotice {
    if (credits_answer) |answer| return switch (answer) {
        .has_pass => .{ .active = remaining },
        .no_pass => .offer,
    };
    if (catalog_has_marks) return .{ .active = null };
    return .none;
}

/// Formats a non-negative decimal credit string as `$X.XX` into `buf`, or
/// returns null when `raw` is not a plain finite dollar amount.
pub fn formatCreditAmount(buf: []u8, raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > 32) return null;
    var dots: usize = 0;
    var digits: usize = 0;
    for (raw) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte == '.' and dots == 0) {
            dots += 1;
        } else {
            return null;
        }
    }
    if (digits == 0) return null;
    const amount = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(amount) or amount < 0 or amount >= 1e12) return null;
    return std.mem.print(buf, "${d:.2}", .{amount}) catch null;
}

/// Formats `notice` for display, or returns null when nothing should be shown.
/// Caller owns the returned slice when non-null.
pub fn formatTeamNotice(
    alloc: std.mem.Allocator,
    notice: TeamNotice,
    link_style: LinkStyle,
) std.mem.Allocator.Error!?[]u8 {
    return switch (notice) {
        .active => |remaining| blk: {
            if (remaining) |raw| {
                var amount_buf: [32]u8 = undefined;
                if (formatCreditAmount(&amount_buf, raw)) |formatted| {
                    break :blk try fmt_rt.allocPrint(alloc, "Vercel Token Pass is active ({s} remaining).", .{formatted});
                }
            }
            break :blk try alloc.dupe(u8, active_line);
        },
        .offer => try alloc.dupe(u8, switch (link_style) {
            .osc8 => offer_line,
            .plain => plain_offer_line,
        }),
        .none => null,
    };
}

/// The dashboard's Token Pass tab, which shows the remaining credit and the
/// reset date. Vercel fills in the signed-in team for `[team]`.
pub const dashboard_url = "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway%2Ftoken-pass";

/// Whether `provider` is the one AI Gateway names for a request Token Pass
/// served.
pub fn isTokenPassProvider(provider: []const u8) bool {
    return std.ascii.eqlIgnoreCase(provider, provider_slug);
}

/// A call fx makes on its own during a session, beside the session's turns.
pub const SideCall = enum {
    /// The automatic permission review. It needs reliable structured tool
    /// calls within the reviewer's output budget.
    review,
    /// The session title, within a 128-token reply.
    title,
    /// The vision tool, which reads images for a model that cannot.
    vision,
};

/// The Token Pass model for each side call. The reviewer must return one
/// structured decision within its output budget and its 30-second deadline:
/// DeepSeek V4.1 Flash does, while GLM 5.3 Flash can spend the budget on
/// reasoning and GLM 5.3 can miss the deadline. GLM 5.3 Flash writes a title
/// well within 128 tokens and reads images, so it takes both of those calls.
fn sideCallModel(call: SideCall) []const u8 {
    return switch (call) {
        .review => "deepseek/deepseek-v4.1-flash",
        .title, .vision => "zai/glm-5.3-flash",
    };
}

/// The model for an AI Gateway side call: fx's Token Pass model for the call
/// when the team's Token Pass pays for both it and the session's model, so
/// the whole session stays on Token Pass credit, and `fallback_model`
/// otherwise.
pub fn modelForSideCall(call: SideCall, session_model: []const u8, fallback_model: []const u8, team: *const Team) []const u8 {
    const chosen = sideCallModel(call);
    return if (team.paysFor(session_model) and team.paysFor(chosen)) chosen else fallback_model;
}

/// The Token Pass model of another family that retries a summary a Token
/// Pass model could not write. Null when the team's Token Pass does not pay
/// for `primary` or for that model, which leaves the choice to the
/// compactor.
pub fn compactionFallback(primary: []const u8, team: *const Team) ?[]const u8 {
    if (!team.paysFor(primary)) return null;
    const fallback = if (std.ascii.startsWithIgnoreCase(primary, "zai/")) "deepseek/deepseek-v4.1-flash" else "zai/glm-5.3";
    return if (team.paysFor(fallback)) fallback else null;
}

/// What fx knows of the current team's Token Pass. `unknown` covers a team
/// without one and a team fx has not heard about yet.
pub const Status = enum { unknown, active };

/// The current credential's Token Pass status. It starts from the answer fx
/// saved for the team, turns active when AI Gateway says the team has Token
/// Pass, and back to unknown when it says the team has no active Token Pass.
/// Its owner resets it when the credential or the team changes. It is read
/// and written on the main thread only.
pub const Tracker = struct {
    status: Status = .unknown,

    /// A tracker that starts from the answer fx saved for the team.
    pub fn fromSaved(saved: ?Answer) Tracker {
        return .{ .status = if (saved == .has_pass) .active else .unknown };
    }

    pub fn hasPass(self: Tracker) bool {
        return self.status == .active;
    }

    /// Records that AI Gateway said the team has Token Pass: a credits reply
    /// with Token Pass credit, or a response Token Pass served. Returns true
    /// when the status changed.
    pub fn observeCredit(self: *Tracker) bool {
        return self.markActive();
    }

    /// Records that AI Gateway said the team has no active Token Pass: a
    /// credits reply with `token_pass: null`, or a request it denied for that
    /// reason. Returns true when the status changed.
    pub fn observeNoPass(self: *Tracker) bool {
        if (self.status == .unknown) return false;
        self.status = .unknown;
        return true;
    }

    fn markActive(self: *Tracker) bool {
        if (self.status == .active) return false;
        self.status = .active;
        return true;
    }
};

/// The Token Pass reasons AI Gateway gives for a `403`
/// `no_providers_available` error.
pub const DeniedCause = enum {
    /// A Token Pass key's credit is used up for this billing period.
    credit_used_up,
    /// A Token Pass key called a model that is not featured, or Fast mode.
    scoped_key_model,
    /// The credential's team has no active Token Pass.
    no_active_pass,
};

const DeniedMarker = struct { text: []const u8, cause: DeniedCause };

// The message text each cause includes, from the Token Pass errors table.
const denied_markers = [_]DeniedMarker{
    .{ .text = "Token Pass credits are used up", .cause = .credit_used_up },
    .{ .text = "scoped to Vercel Token Pass", .cause = .scoped_key_model },
    .{ .text = "requires an active Vercel Token Pass", .cause = .no_active_pass },
};

/// The Token Pass cause a Gateway error message names, if any.
pub fn deniedCause(message: []const u8) ?DeniedCause {
    for (denied_markers) |marker| {
        if (std.ascii.findIgnoreCase(message, marker.text) != null) return marker.cause;
    }
    return null;
}

/// What the user can do about `cause`, as one line.
pub fn deniedHint(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "This API key spends only Token Pass credit, so it does not fall back to AI Gateway credits. " ++
            "Wait for the next billing period, or use a standard API key or fx login.",
        .scoped_key_model => "This API key works only with Token Pass models at standard speed. " ++
            "Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "Subscribe in the Token Pass tab at " ++ dashboard_url ++
            ", or switch to the team that has Token Pass with fx teams or /login.",
    };
}

/// What the user can do about `cause`, as notice tree rows; the TUI notice shows these, the CLI keeps `deniedHint`.
pub fn deniedActionRows(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "└ This API key spends only Token Pass credit. Wait for the next billing period, or use a standard API key or /login.",
        .scoped_key_model => "└ This API key works only with Token Pass models at standard speed. Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "├ \x1b]8;;" ++ dashboard_url ++ "\x1b\\Subscribe to Token Pass\x1b]8;;\x1b\\\n└ Or switch to the team that has Token Pass: /login",
    };
}
