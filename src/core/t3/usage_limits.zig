//! A provider's subscription limits as T3 reports them in `server.getConfig`
//! (`providers[].usageLimits`), for `/usage` and the `/widget` meter. Pure:
//! the caller hands in the provider entry and the clock.
const std = @import("std");

const Value = std.json.Value;

/// The windows T3 names; `session` is the short one, such as Claude's 5 hours.
pub const Kind = enum {
    session,
    weekly,
    monthly,
    other,

    fn parse(name: []const u8) Kind {
        return std.meta.stringToEnum(Kind, name) orelse .other;
    }

    fn order(self: Kind) u8 {
        return @backingInt(self);
    }
};

pub const Window = struct {
    kind: Kind,
    /// T3's label, such as "Session" or "Weekly".
    label: []const u8,
    used_percent: u8,
    resets_at_ms: ?i64 = null,
    duration_mins: ?u32 = null,

    pub fn remainingPercent(self: Window) u8 {
        return 100 - self.used_percent;
    }

    /// A short name for the footer: "5h" for a 300-minute session, "week",
    /// "month", or T3's label. May use `out`.
    pub fn shortLabel(self: Window, out: []u8) []const u8 {
        return switch (self.kind) {
            .session => if (self.duration_mins) |mins|
                (if (mins % 60 == 0) std.fmt.bufPrint(out, "{d}h", .{mins / 60}) else std.fmt.bufPrint(out, "{d}m", .{mins})) catch "session"
            else
                "session",
            .weekly => "week",
            .monthly => "month",
            .other => if (self.label.len != 0) self.label else "limit",
        };
    }
};

pub const max_windows = 4;

pub const Windows = struct {
    items: [max_windows]Window = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Windows) []const Window {
        return self.items[0..self.len];
    }
};

pub const Limits = union(enum) {
    /// Shortest window first.
    windows: Windows,
    /// T3 reached the provider but it reports no limits, with T3's reason.
    unavailable: []const u8,
};

pub const Report = struct {
    limits: Limits,
    checked_at_ms: ?i64,
};

/// The limits in a `server.getConfig` provider entry, or null when T3
/// reports none for it (a provider without a subscription, or not signed in).
pub fn parse(provider: Value) ?Report {
    const limits = field(provider, "usageLimits");
    if (limits != .object) return null;
    const checked_at_ms = parseTimestamp(string(field(limits, "checkedAt")));
    const unavailable = field(limits, "unavailable");
    if (unavailable == .object) {
        const message = string(field(unavailable, "message"));
        return .{ .checked_at_ms = checked_at_ms, .limits = .{ .unavailable = if (message.len != 0)
            message
        else if (std.mem.eql(u8, string(field(unavailable, "reason")), "unsupported"))
            "This account has no subscription limits."
        else
            "T3 couldn't read the limits." } };
    }
    var windows: Windows = .{};
    for (array(field(limits, "windows"))) |entry| {
        if (windows.len == max_windows) break;
        const used: f64 = switch (field(entry, "usedPercent")) {
            .integer => |value| @floatFromInt(value),
            .float => |value| value,
            else => continue,
        };
        const minutes = field(entry, "windowDurationMins");
        windows.items[windows.len] = .{
            .kind = Kind.parse(string(field(entry, "kind"))),
            .label = string(field(entry, "label")),
            .used_percent = @intFromFloat(@round(std.math.clamp(used, 0, 100))),
            .resets_at_ms = parseTimestamp(string(field(entry, "resetsAt"))),
            .duration_mins = if (minutes == .integer and minutes.integer > 0 and minutes.integer <= std.math.maxInt(u32)) @intCast(minutes.integer) else null,
        };
        windows.len += 1;
    }
    if (windows.len == 0) return .{ .checked_at_ms = checked_at_ms, .limits = .{ .unavailable = "No limits reported." } };
    std.mem.sort(Window, windows.items[0..windows.len], {}, shorterFirst);
    return .{ .checked_at_ms = checked_at_ms, .limits = .{ .windows = windows } };
}

fn shorterFirst(_: void, left: Window, right: Window) bool {
    return left.kind.order() < right.kind.order();
}

/// "42m", "3h 5m" or "1d 10h" until `at_ms`; "now" once it passed.
pub fn formatDuration(out: []u8, from_ms: i64, at_ms: i64) []const u8 {
    if (at_ms <= from_ms) return "now";
    const minutes: u64 = @intCast(@divFloor(at_ms - from_ms, std.time.ms_per_min));
    const days = minutes / (24 * 60);
    const hours = minutes % (24 * 60) / 60;
    const mins = minutes % 60;
    return (if (days > 0)
        std.fmt.bufPrint(out, "{d}d {d}h", .{ days, hours })
    else if (hours > 0)
        std.fmt.bufPrint(out, "{d}h {d}m", .{ hours, mins })
    else
        std.fmt.bufPrint(out, "{d}m", .{@max(mins, 1)})) catch "";
}

/// Milliseconds since the Unix epoch for T3's UTC timestamps, such as
/// `2026-12-07T15:40:00.245Z`, or null for any other form.
pub fn parseTimestamp(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null;
    if (text[text.len - 1] != 'Z') return null;
    const year = number(text[0..4]) orelse return null;
    const month = number(text[5..7]) orelse return null;
    const day = number(text[8..10]) orelse return null;
    const hour = number(text[11..13]) orelse return null;
    const minute = number(text[14..16]) orelse return null;
    const second = number(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    var millis: i64 = 0;
    const rest = text[19 .. text.len - 1];
    if (rest.len != 0) {
        if (rest[0] != '.' or rest.len < 2) return null;
        var scale: i64 = 100;
        for (rest[1..]) |byte| {
            if (byte < '0' or byte > '9') return null;
            millis += (byte - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    const days = daysFromCivil(year, month, day);
    return ((days * 24 + hour) * 60 + minute) * std.time.ms_per_min + second * std.time.ms_per_s + millis;
}

fn number(digits: []const u8) ?i64 {
    return std.fmt.parseInt(i64, digits, 10) catch null;
}

/// Days since 1970-01-01 in the proleptic Gregorian calendar.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const shifted_month = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * shifted_month + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}
