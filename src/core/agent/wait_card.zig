//! The card a view shows for a subagent's wait that only the person can
//! continue: a request out of credits, a provider's refusal or an expired
//! sign-in (kind E). The card owns a copy of what it draws, so the subagent's
//! status row stays the only source of truth and the view never borrows it
//! (`tests/tla/subagent/ViewWaits.tla` ShownWhenFree, NoStaleShown).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const recovery = @import("../recovery/recovery.zig");
const types = @import("../shared/types.zig");

pub const Kind = enum {
    sign_in,
    quota,
    /// A provider's daily limit. Waiting for its reset is the only retry, so
    /// the card offers none.
    daily_limit,
    rejected,
    too_long,
    content_filter,

    pub fn of(need: ?recovery.Status.Need) Kind {
        return switch (need orelse return .rejected) {
            .sign_in => .sign_in,
            .quota => .quota,
            .daily_limit => .daily_limit,
            .rejected => .rejected,
            .too_long => .too_long,
            .content_filter => .content_filter,
        };
    }
};

/// What the person can press on the card. `cancel` is Esc: it ends the
/// subagent's turn, and it is not one of the numbered choices.
pub const Choice = enum { retry, sign_in, change_model, open_screen, stop, cancel };

const retry_and_sign_in = [_]Choice{ .retry, .sign_in, .change_model, .open_screen, .stop };
const retry_and_model = [_]Choice{ .retry, .change_model, .open_screen, .stop };
const retry_only = [_]Choice{ .retry, .open_screen, .stop };
const model_only = [_]Choice{ .change_model, .open_screen, .stop };

const name_max_bytes = 64;
const reason_max_bytes = recovery.Text.capacity;
const detail_max_bytes = recovery.Text.capacity;

/// The status text is `reason · what follows`. The keys live after that
/// separator on most waits, so the card cuts there and draws them as choices.
const reason_separator = " \u{b7} ";

/// One subagent's wait, copied into the view that holds it. `asked` is the
/// wait's place in its tree's order (`ChildAgent.wait_asked`): the view
/// returns the copy when the subagent raises a newer wait, and keeps it while
/// the stamp holds (`tests/tla/subagent/ViewWaits.tla` OldestFirst).
pub const WaitCardPrompt = struct {
    active: bool = false,
    asked: u64 = 0,
    kind: Kind = .rejected,
    name: [name_max_bytes]u8 = undefined,
    name_len: usize = 0,
    /// The reason alone: the status row before its separator.
    reason: [reason_max_bytes]u8 = undefined,
    reason_len: usize = 0,
    /// What the wait says besides its reason, such as the sign-in countdown,
    /// which moves every second and must not freeze in the copy.
    detail: [detail_max_bytes]u8 = undefined,
    detail_len: usize = 0,
    selected: usize = 0,

    pub fn isActive(self: *const WaitCardPrompt) bool {
        return self.active;
    }

    pub fn nameText(self: *const WaitCardPrompt) []const u8 {
        return self.name[0..self.name_len];
    }

    pub fn reasonText(self: *const WaitCardPrompt) []const u8 {
        return self.reason[0..self.reason_len];
    }

    pub fn detailText(self: *const WaitCardPrompt) []const u8 {
        return self.detail[0..self.detail_len];
    }

    pub fn clear(self: *WaitCardPrompt) void {
        self.* = .{};
    }

    pub fn choices(self: *const WaitCardPrompt) []const Choice {
        return switch (self.kind) {
            .sign_in, .rejected => &retry_and_sign_in,
            .quota, .too_long => &retry_and_model,
            .content_filter => &retry_only,
            .daily_limit => &model_only,
        };
    }

    pub fn choiceAt(self: *const WaitCardPrompt, index: usize) ?Choice {
        const list = self.choices();
        return if (index < list.len) list[index] else null;
    }

    pub fn highlighted(self: *const WaitCardPrompt) ?Choice {
        return self.choiceAt(self.selected);
    }

    pub fn moveChoice(self: *WaitCardPrompt, delta: i32) void {
        const count = self.choices().len;
        if (count == 0) return;
        const current: i32 = @intCast(@min(self.selected, count - 1));
        self.selected = @intCast(@mod(current + delta, @as(i32, @intCast(count))));
    }

    /// Copies the wait `status` describes, stamped `asked`, under `name`.
    /// Returns whether what the person reads changed, so a caller repaints
    /// the countdown as it ticks and nothing else.
    pub fn sync(self: *WaitCardPrompt, asked: u64, status: types.RouteRecoveryStatus, name: []const u8) bool {
        const text = status.text.slice();
        const cut = std.mem.find(u8, text, reason_separator) orelse text.len;
        const kind = Kind.of(status.need);
        const after_separator = @min(text.len, cut + reason_separator.len);
        const detail = if (kind == .sign_in and cut < text.len) text[after_separator..] else "";
        const changed = !self.active or self.asked != asked or
            !std.mem.eql(u8, self.reasonText(), text[0..cut]) or
            !std.mem.eql(u8, self.detailText(), detail) or
            !std.mem.eql(u8, self.nameText(), name);
        self.active = true;
        self.asked = asked;
        self.kind = kind;
        self.name_len = copyInto(&self.name, name);
        self.reason_len = copyInto(&self.reason, text[0..cut]);
        self.detail_len = copyInto(&self.detail, detail);
        if (self.selected >= self.choices().len) self.selected = 0;
        return changed;
    }

    /// One choice's label, with `buf` backing the name it carries.
    pub fn labelFor(self: *const WaitCardPrompt, choice: Choice, buf: []u8) []const u8 {
        return switch (choice) {
            .retry => "Retry",
            .sign_in => "Sign in",
            .change_model => "Change model",
            .open_screen => fmt_rt.bufPrint(buf, "Open {s}'s screen", .{self.nameText()}) catch "Open its screen",
            .stop => fmt_rt.bufPrint(buf, "Stop {s}", .{self.nameText()}) catch "Stop the subagent",
            .cancel => "Cancel this turn",
        };
    }
};

/// The Enter that follows a card's answer: the card hid the view's draft,
/// and that Enter must not submit it. One keystroke is dropped; any other
/// key disarms the guard, so a later Enter is the person's own.
pub const EnterGuard = struct {
    armed: bool = false,

    pub fn arm(self: *EnterGuard) void {
        self.armed = true;
    }

    /// True when `byte` is the Enter to drop: a carriage return, or the line
    /// feed some keys and pastes send for it.
    pub fn dropEnter(self: *EnterGuard, byte: u8) bool {
        const drop = self.armed and (byte == '\r' or byte == '\n');
        self.armed = false;
        return drop;
    }
};

fn copyInto(buf: []u8, text: []const u8) usize {
    var len = @min(text.len, buf.len);
    // Never end inside a character: a cut can fall in a multi-byte one.
    while (len > 0 and len < text.len and text[len] & 0xc0 == 0x80) len -= 1;
    @memcpy(buf[0..len], text[0..len]);
    return len;
}
