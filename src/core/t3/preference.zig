//! T3 connection preferences stored in this Tx profile.
const std = @import("std");
const io_mod = @import("../shared/io.zig");
const profiles = @import("../shared/profile_paths.zig");
const ModelSelection = @import("session.zig").ModelSelection;
const Allocator = std.mem.Allocator;
const max_selection_bytes = 8 * 1024;

fn path(alloc: Allocator, origin: []const u8, key: []const u8) ![]const u8 {
    const profile = (try profiles.activeRoot(alloc, io_mod.homeDir())) orelse return error.T3ProfileUnavailable;
    defer alloc.free(profile);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(std.mem.trimEnd(u8, origin, "/"), &digest, .{});
    const name = try alloc.print("{s}-{x}.json", .{ key, &digest });
    defer alloc.free(name);
    return std.Io.Dir.path.join(alloc, &.{ profile, "t3", name });
}

pub fn load(alloc: Allocator, origin: []const u8) !?ModelSelection {
    const file = try path(alloc, origin, "last-model");
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, max_selection_bytes)) {
        .bytes => |bytes| bytes,
        .missing => return null,
        .too_large, .unreadable => return error.InvalidT3ModelPreference,
    };
    defer alloc.free(bytes);
    return try parse(alloc, bytes);
}

fn parse(alloc: Allocator, bytes: []const u8) !ModelSelection {
    const selection = try std.json.parseFromSliceLeaky(ModelSelection, alloc, bytes, .{ .allocate = .alloc_always });
    if (selection.instanceId.len == 0 or selection.model.len == 0) return error.InvalidT3ModelPreference;
    for (selection.options) |option| {
        if (option.id.len == 0 or (option.value != .string and option.value != .bool)) return error.InvalidT3ModelPreference;
    }
    return selection;
}

pub fn save(alloc: Allocator, origin: []const u8, selection: ModelSelection) !void {
    const file = try path(alloc, origin, "last-model");
    defer alloc.free(file);
    const bytes = try std.json.Stringify.valueAlloc(alloc, selection, .{});
    defer alloc.free(bytes);
    if (bytes.len >= max_selection_bytes) return error.InvalidT3ModelPreference;
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, bytes);
}

pub const FollowUp = enum {
    steer,
    queue,

    pub fn parseName(name: []const u8) ?FollowUp {
        return std.meta.stringToEnum(FollowUp, name);
    }
};

pub fn loadFollowUp(alloc: Allocator, origin: []const u8) !?FollowUp {
    const file = try path(alloc, origin, "follow-up");
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, 32)) {
        .bytes => |bytes| bytes,
        .missing => return null,
        .too_large, .unreadable => return error.InvalidT3FollowUpPreference,
    };
    defer alloc.free(bytes);
    return FollowUp.parseName(bytes) orelse error.InvalidT3FollowUpPreference;
}

pub fn saveFollowUp(alloc: Allocator, origin: []const u8, mode: FollowUp) !void {
    const file = try path(alloc, origin, "follow-up");
    defer alloc.free(file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, @tagName(mode));
}

/// Whether the transcript shows the errors and warnings T3 reports, such as
/// an MCP server that failed to start. Tx's own failures always show.
pub const ErrorNotices = enum {
    on,
    off,

    pub fn parseName(name: []const u8) ?ErrorNotices {
        return std.meta.stringToEnum(ErrorNotices, std.mem.trim(u8, name, " \t\r\n"));
    }
};

fn errorNoticesPath(alloc: Allocator) ![]const u8 {
    const profile = (try profiles.activeRoot(alloc, io_mod.homeDir())) orelse return error.T3ProfileUnavailable;
    defer alloc.free(profile);
    return std.Io.Dir.path.join(alloc, &.{ profile, "t3", "error-notices" });
}

/// The saved choice, or `on` when none is saved.
pub fn loadErrorNotices(alloc: Allocator) !ErrorNotices {
    const file = try errorNoticesPath(alloc);
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, 32)) {
        .bytes => |bytes| bytes,
        .missing => return .on,
        .too_large, .unreadable => return error.InvalidT3ErrorNoticesPreference,
    };
    defer alloc.free(bytes);
    return ErrorNotices.parseName(bytes) orelse error.InvalidT3ErrorNoticesPreference;
}

pub fn saveErrorNotices(alloc: Allocator, choice: ErrorNotices) !void {
    const file = try errorNoticesPath(alloc);
    defer alloc.free(file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, @tagName(choice));
}

/// Whether the footer shows the selected provider's usage limits as meters
/// beside the model and thinking level. Off until `/widget on`.
pub const UsageWidget = enum {
    on,
    off,

    pub fn parseName(name: []const u8) ?UsageWidget {
        return std.meta.stringToEnum(UsageWidget, std.mem.trim(u8, name, " \t\r\n"));
    }
};

fn usageWidgetPath(alloc: Allocator) ![]const u8 {
    const profile = (try profiles.activeRoot(alloc, io_mod.homeDir())) orelse return error.T3ProfileUnavailable;
    defer alloc.free(profile);
    return std.Io.Dir.path.join(alloc, &.{ profile, "t3", "usage-widget" });
}

/// The saved choice, or `off` when none is saved.
pub fn loadUsageWidget(alloc: Allocator) !UsageWidget {
    const file = try usageWidgetPath(alloc);
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, 32)) {
        .bytes => |bytes| bytes,
        .missing => return .off,
        .too_large, .unreadable => return error.InvalidT3UsageWidgetPreference,
    };
    defer alloc.free(bytes);
    return UsageWidget.parseName(bytes) orelse error.InvalidT3UsageWidgetPreference;
}

pub fn saveUsageWidget(alloc: Allocator, choice: UsageWidget) !void {
    const file = try usageWidgetPath(alloc);
    defer alloc.free(file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, @tagName(choice));
}

/// Whether T3 edits show their diff under their row. Off until `i` turns it on.
pub const InlineDiffs = enum {
    on,
    off,

    pub fn parseName(name: []const u8) ?InlineDiffs {
        return std.meta.stringToEnum(InlineDiffs, std.mem.trim(u8, name, " \t\r\n"));
    }
};

fn inlineDiffsPath(alloc: Allocator) ![]const u8 {
    const profile = (try profiles.activeRoot(alloc, io_mod.homeDir())) orelse return error.T3ProfileUnavailable;
    defer alloc.free(profile);
    return std.Io.Dir.path.join(alloc, &.{ profile, "t3", "inline-diffs" });
}

/// The saved choice, or `off` when none is saved.
pub fn loadInlineDiffs(alloc: Allocator) !InlineDiffs {
    const file = try inlineDiffsPath(alloc);
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, 32)) {
        .bytes => |bytes| bytes,
        .missing => return .off,
        .too_large, .unreadable => return error.InvalidT3InlineDiffsPreference,
    };
    defer alloc.free(bytes);
    return InlineDiffs.parseName(bytes) orelse error.InvalidT3InlineDiffsPreference;
}

pub fn saveInlineDiffs(alloc: Allocator, choice: InlineDiffs) !void {
    const file = try inlineDiffsPath(alloc);
    defer alloc.free(file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, @tagName(choice));
}

const max_command_usage_bytes = 4 * 1024;

fn commandUsagePath(alloc: Allocator) ![]const u8 {
    const profile = (try profiles.activeRoot(alloc, io_mod.homeDir())) orelse return error.T3ProfileUnavailable;
    defer alloc.free(profile);
    return std.Io.Dir.path.join(alloc, &.{ profile, "t3", "command-usage" });
}

/// Fills `counts[i]` with how often `names[i]` was run from the `/` picker,
/// zero for a command never counted. The file holds one `<name> <count>`
/// per line; a line naming no command in `names` is skipped.
pub fn loadCommandUsage(alloc: Allocator, names: []const []const u8, counts: []u32) !void {
    std.debug.assert(names.len == counts.len);
    @memset(counts, 0);
    const file = try commandUsagePath(alloc);
    defer alloc.free(file);
    const bytes = switch (io_mod.readRegularFile(alloc, file, max_command_usage_bytes)) {
        .bytes => |bytes| bytes,
        .missing => return,
        .too_large, .unreadable => return error.InvalidT3CommandUsage,
    };
    defer alloc.free(bytes);
    parseCommandUsage(bytes, names, counts);
}

pub fn parseCommandUsage(bytes: []const u8, names: []const []const u8, counts: []u32) void {
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = words.next() orelse continue;
        const count = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        for (names, counts) |known, *slot| {
            if (std.mem.eql(u8, known, name)) slot.* = count;
        }
    }
}

pub fn saveCommandUsage(alloc: Allocator, names: []const []const u8, counts: []const u32) !void {
    std.debug.assert(names.len == counts.len);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    for (names, counts) |name, count| {
        if (count == 0) continue;
        try bytes.print(alloc, "{s} {d}\n", .{ name, count });
    }
    const file = try commandUsagePath(alloc);
    defer alloc.free(file);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), std.Io.Dir.path.dirname(file).?);
    try io_mod.writeFileAtomic(alloc, file, bytes.items);
}
