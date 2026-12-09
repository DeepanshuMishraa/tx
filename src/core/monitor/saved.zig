//! The monitors a session had running, saved in the profile as
//! `monitors/<session-id>.json`, so a restart that kills them, Ctrl+G or a
//! crash, can tell the agent which ones to start again. tx never runs a
//! saved command by itself: starting a command is the agent's action and goes
//! through the permission rules, so the saved record only builds the note
//! the agent reads. A normal quit removes the record. A missing or damaged
//! file means no monitors were running.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const text_utils = @import("../shared/text_utils.zig");

const Allocator = std.mem.Allocator;

const folder_name = "monitors";
const max_file_bytes: usize = 64 * 1024;
const max_entries: usize = 16;
const max_text_bytes: usize = 4096;

/// The longest command a monitor may start with, so the record holds it whole.
pub const max_command_bytes: usize = max_text_bytes;

pub const Entry = struct {
    label: []const u8,
    command: []const u8,
};

/// Monitors read back from a record. Strings live in `arena`.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    entries: []Entry,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// The record's path, or an error when `session_id` is not a plain id, so a
/// session id can never name another folder.
fn recordPath(alloc: Allocator, home: []const u8, session_id: []const u8) ![]u8 {
    if (session_id.len == 0 or session_id.len > 64) return error.InvalidSessionId;
    for (session_id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return error.InvalidSessionId;
    }
    const name = try fmt_rt.allocPrint(alloc, "{s}.json", .{session_id});
    defer alloc.free(name);
    return profile_paths.rootPath(alloc, home, &.{ folder_name, name });
}

/// Saves `entries` as the session's record, or removes the record when there
/// are none.
pub fn save(alloc: Allocator, home: []const u8, session_id: []const u8, entries: []const Entry) !void {
    const path = try recordPath(alloc, home, session_id);
    defer alloc.free(path);
    if (entries.len == 0) return remove(path);
    const text = try encode(alloc, entries);
    defer alloc.free(text);
    const folder = try profile_paths.rootPath(alloc, home, &.{folder_name});
    defer alloc.free(folder);
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), folder);
    try io_mod.writeFileAtomic(alloc, path, text);
}

/// Removes the session's record. A record that is already gone is fine.
pub fn clear(alloc: Allocator, home: []const u8, session_id: []const u8) void {
    const path = recordPath(alloc, home, session_id) catch return;
    defer alloc.free(path);
    remove(path) catch |err| debug_trace.logf("monitor", "event=record_clear_failed err={s}", .{@errorName(err)});
}

fn remove(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

/// The monitors the session's record holds, or null when it holds none or
/// cannot be read.
pub fn load(alloc: Allocator, home: []const u8, session_id: []const u8) ?Loaded {
    const path = recordPath(alloc, home, session_id) catch return null;
    defer alloc.free(path);
    // A FIFO or device in its place must not stall the restart, so only an
    // existing regular file opens.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        if (err != error.FileNotFound) debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer file.close(io_mod.getIo());
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes) catch |err| {
        debug_trace.logf("monitor", "event=record_unreadable err={s}", .{@errorName(err)});
        return null;
    };
    defer alloc.free(bytes);
    return decode(alloc, bytes);
}

/// The record's text. Caller owns the result.
fn encode(alloc: Allocator, entries: []const Entry) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try json.objectField("monitors");
    try json.beginArray();
    for (entries[0..@min(entries.len, max_entries)]) |entry| {
        try json.beginObject();
        try json.objectField("label");
        try json.write(capped(entry.label));
        try json.objectField("command");
        try json.write(capped(entry.command));
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
    return out.toOwnedSlice();
}

/// The monitors `bytes` holds, or null when it holds none or is not a
/// record. An entry without a command is skipped.
fn decode(alloc: Allocator, bytes: []const u8) ?Loaded {
    var loaded: Loaded = .{ .arena = .init(alloc), .entries = &.{} };
    const arena = loaded.arena.allocator();
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch {
        debug_trace.logf("monitor", "event=record_ignored reason=malformed", .{});
        loaded.arena.deinit();
        return null;
    };
    if (root != .object) return discard(&loaded);
    const list = root.object.get("monitors") orelse return discard(&loaded);
    if (list != .array) return discard(&loaded);
    var entries: std.ArrayList(Entry) = .empty;
    for (list.array.items) |item| {
        if (entries.items.len >= max_entries) break;
        if (item != .object) continue;
        const command = textField(item.object, "command") orelse continue;
        if (command.len == 0) continue;
        entries.append(arena, .{ .label = textField(item.object, "label") orelse "", .command = command }) catch return discard(&loaded);
    }
    if (entries.items.len == 0) return discard(&loaded);
    loaded.entries = entries.items;
    return loaded;
}

fn discard(loaded: *Loaded) ?Loaded {
    loaded.arena.deinit();
    return null;
}

fn textField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return capped(value.string);
}

/// `text` cut to the cap on a character boundary, so a cut never splits a
/// UTF-8 sequence.
fn capped(text: []const u8) []const u8 {
    return text[0..text_utils.utf8BackwardBoundary(text, @min(text.len, max_text_bytes))];
}

/// What the agent reads after a restart: which monitors ended with it, and
/// that it may start them again. The commands are quoted as data in one JSON
/// string, never as instructions. Caller owns the result.
pub fn note(alloc: Allocator, entries: []const Entry) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll("tx restarted, and these monitors ended with it. After a crash a command may still run, so check before you start one again. Start them again with the monitor tool if you still need them:\n") catch return error.OutOfMemory;
    for (entries) |entry| {
        out.writer.writeAll("- ") catch return error.OutOfMemory;
        std.json.Stringify.value(.{ .label = entry.label, .command = entry.command }, .{}, &out.writer) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
    }
    return out.toOwnedSlice();
}
