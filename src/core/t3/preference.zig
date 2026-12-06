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

test "T3 saved model preferences accept settings that can be dispatched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const selected = try parse(alloc, "{\"instanceId\":\"codex\",\"model\":\"test\",\"options\":[{\"id\":\"reasoningEffort\",\"value\":\"high\"}]}");
    try std.testing.expectEqualStrings("high", selected.options[0].value.string);
    try std.testing.expectError(error.InvalidT3ModelPreference, parse(alloc, "{\"instanceId\":\"codex\",\"model\":\"test\",\"options\":[{\"id\":\"reasoningEffort\",\"value\":42}]}"));
}

fn fuzzPreference(_: void, smith: *std.testing.Smith) !void {
    var buffer: [512]u8 = undefined;
    const bytes = buffer[0..@intCast(smith.slice(&buffer))];
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parsed = parse(alloc, bytes) catch return;
    const encoded = try std.json.Stringify.valueAlloc(alloc, parsed, .{});
    const decoded = try parse(alloc, encoded);
    try std.testing.expectEqualStrings(encoded, try std.json.Stringify.valueAlloc(alloc, decoded, .{}));
}

test "T3 model preferences round-trip on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzPreference, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"instanceId\":\"codex\",\"model\":\"test\",\"options\":[{\"id\":\"reasoningEffort\",\"value\":\"high\"}]}",
        "{\"instanceId\":\"codex\",\"model\":\"test\"}",
        "null",
    }) ++ @import("fuzz_corpus").t3_model_preference.*) });
}
