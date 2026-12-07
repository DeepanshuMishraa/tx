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
