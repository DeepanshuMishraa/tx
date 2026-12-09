//! The themes tx can show and the one way to load them. Outside code
//! imports only this file.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const shared_theme = @import("../shared/theme.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");
const source = @import("source.zig");
const catalog = @import("catalog.zig");

pub const LoadError = source.LoadError;
pub const Problem = source.Problem;
pub const Broken = source.Broken;
pub const Resolved = source.Resolved;
pub const Source = source.PinnedSource;
pub const resolveNamed = source.resolveNamed;
pub const Check = source.Check;
pub const check = source.check;
pub const validThemeName = source.validThemeName;
pub const Catalog = catalog.Snapshot;
pub const Entry = catalog.Entry;
pub const Clash = catalog.Clash;
pub const Dirs = catalog.Dirs;
pub const Live = catalog.Live;
pub const describe = catalog.describe;

/// Lists the themes in `dirs` now, as `scanProfile` does for other folders.
pub fn scanIn(gpa: std.mem.Allocator, dirs: Dirs) !Catalog {
    return catalog.scan(gpa, dirs, null, null);
}

/// The themes that need no file: `off`, `tx`, and the ones tx ships.
pub fn builtinCatalog(gpa: std.mem.Allocator) !Catalog {
    return catalog.scan(gpa, .{}, null, null);
}

/// Lists the profile's themes now. For commands that may wait on the disk,
/// such as `tx config` and `tx doctor`; a running TUI reads `Live`.
pub fn scanProfile(gpa: std.mem.Allocator) !Catalog {
    var dirs_arena = std.heap.ArenaAllocator.init(gpa);
    defer dirs_arena.deinit();
    return catalog.scan(gpa, try Dirs.ofProfile(dirs_arena.allocator()), null, null);
}

/// Most names a list of choices spells out before it counts the rest.
const max_listed_choices = 24;

/// Writes the values a theme setting takes, as "off, tx, light, dark,
/// geist, ..., or beige": the reserved words, then every theme in `list`
/// that loads.
pub fn writeChoices(writer: *std.Io.Writer, list: *const Catalog) std.Io.Writer.Error!void {
    var names: [max_listed_choices + 1][]const u8 = undefined;
    var count: usize = 0;
    var more: usize = 0;
    for ([_][]const u8{ "off", "tx", "light", "dark" }) |word| {
        names[count] = word;
        count += 1;
    }
    for (list.entries) |entry| {
        if (entry.kind == .reserved or entry.problem != null) continue;
        if (count == max_listed_choices) {
            more += 1;
            continue;
        }
        names[count] = entry.name;
        count += 1;
    }
    for (names[0..count], 0..) |name, index| {
        if (index > 0) try writer.writeAll(if (index + 1 == count and more == 0) ", or " else ", ");
        try writer.writeAll(name);
    }
    if (more > 0) try fmt_rt.print(writer, ", or one of {d} more that /theme lists", .{more});
}

/// A `theme` value, as `settings.json`, `TX_THEME`, `tx config set theme`,
/// and `/theme` take it.
pub const Value = union(enum) {
    /// The terminal's own colors.
    off,
    /// tx's own colors, which follow the terminal's light or dark mode. The
    /// default.
    tx,
    light,
    dark,
    named: []const u8,

    /// The value as tx saves it: a reserved word in lower case, or the name.
    pub fn text(self: Value) []const u8 {
        return switch (self) {
            .named => |name| name,
            inline else => |_, tag| @tagName(tag),
        };
    }
};

/// The values that are not theme names, so a theme file cannot take one.
pub const reserved_values = [_][]const u8{ "off", "tx", "light", "dark" };

/// Reads a `theme` value. Null for an empty one, which leaves the theme
/// unset. Reserved words match in any case.
pub fn parseValue(text: []const u8) ?Value {
    if (text.len == 0) return null;
    inline for (.{ "off", "tx", "light", "dark" }) |word| {
        if (std.ascii.eqlIgnoreCase(text, word)) return @field(Value, word);
    }
    return .{ .named = text };
}

/// The theme value in effect: the name `/theme` or startup chose, the
/// pinned `off`, `light`, or `dark`, or `tx`.
pub fn activeValue() []const u8 {
    if (shared_theme.sourceName()) |name| return name;
    return switch (shared_theme.sourcePin()) {
        .off => "off",
        .light => "light",
        .dark => "dark",
        .none => "tx",
    };
}

/// The theme value the `/theme` list marks current: `activeValue()`, or
/// none ("") while the active name does not show because its file for the
/// terminal's mode does not load. It reads no file, so the list can ask it
/// on every key.
pub fn markedValue() []const u8 {
    if (shared_theme.sourceName() != null and !shared_theme.sourceShown()) return "";
    return activeValue();
}

/// The theme value whose colors show, for a notice that says what tx keeps:
/// `activeValue()`, or null when the active name does not load and tx shows
/// its own colors in its place.
pub fn shownValue(gpa: std.mem.Allocator, terminal_light: bool) error{OutOfMemory}!?[]const u8 {
    const name = shared_theme.sourceName() orelse return activeValue();
    return switch (try check(gpa, name, terminal_light)) {
        .loads => name,
        .missing, .broken => null,
    };
}

/// Where a configured theme name came from.
pub const Origin = enum { settings, env };

/// Writes why tx does not show the theme `origin` names, with how to fix
/// it: at startup tx shows its own colors, and a running tx keeps the theme
/// `kept` names. Writes nothing and returns false when `resolved` is a theme
/// tx shows, or one for the other light/dark mode, which tx stands in for
/// with its own colors by design.
pub fn writeFallbackNotice(writer: *std.Io.Writer, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) std.Io.Writer.Error!bool {
    const origin_text = switch (origin) {
        .settings => "settings.json",
        .env => "TX_THEME",
    };
    switch (resolved.*) {
        .theme, .other_mode => return false,
        .missing => {
            try writer.print("{s} names {f}, which this tx doesn't have, so ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            try writer.writeAll(switch (origin) {
                .settings => "pick one with /theme, or run tx config set theme tx",
                .env => "unset TX_THEME, or set it to a theme /theme lists",
            });
        },
        .broken => |*broken| {
            try writer.print("{s} names {f}, but ", .{ origin_text, text_utils.terminalSafe(name) });
            try writeBroken(writer, broken);
            try writer.writeAll(", so ");
            try writeOutcome(writer, kept);
            try writer.writeAll(" · ");
            const fix_file = broken.problem != .in_two_mods;
            try writer.writeAll(switch (origin) {
                .settings => if (fix_file) "fix the file, or pick another with /theme" else "pick another with /theme",
                .env => if (fix_file) "fix the file, or unset TX_THEME" else "unset TX_THEME, or set it to a theme /theme lists",
            });
        },
    }
    return true;
}

/// Writes "tx keeps <kept>", or "tx uses its own colors" when `kept` is null.
pub fn writeOutcome(writer: *std.Io.Writer, kept: ?[]const u8) std.Io.Writer.Error!void {
    if (kept) |theme| return writer.print("tx keeps {f}", .{text_utils.terminalSafe(theme)});
    try writer.writeAll("tx uses its own colors");
}

/// Writes where a broken theme is and what is wrong with it, as
/// "~/.tx/themes/mine.json is not valid JSON".
pub fn writeBroken(writer: *std.Io.Writer, broken: *const Broken) std.Io.Writer.Error!void {
    if (broken.problem == .in_two_mods) return writer.writeAll("more than one mod has it");
    if (broken.mod()) |mod| {
        try writer.print("mod {f}'s {f}.json", .{ text_utils.terminalSafe(mod), text_utils.terminalSafe(broken.file()) });
    } else {
        try writer.print("{s}/themes/{f}.json", .{ profile_paths.displayRoot(), text_utils.terminalSafe(broken.file()) });
    }
    try fmt_rt.print(writer, " {s}", .{broken.problem.text()});
}

/// The broken file a catalog entry lists, or null for a theme that loads.
pub fn brokenOf(entry: *const Entry) ?Broken {
    const problem = entry.problem orelse return null;
    return Broken.init(problem, entry.name, entry.mod);
}

/// `writeFallbackNotice` into memory the caller owns, or null when there is
/// nothing to say.
pub fn fallbackNotice(alloc: std.mem.Allocator, origin: Origin, name: []const u8, resolved: *const Resolved, kept: ?[]const u8) error{OutOfMemory}!?[]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const wrote = writeFallbackNotice(&out.writer, origin, name, resolved, kept) catch return error.OutOfMemory;
    if (!wrote) return null;
    return try out.toOwnedSlice();
}
