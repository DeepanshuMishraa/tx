//! The host record: which sessions ran together in one fx
//! process, so resuming one of them brings the others back. One JSON file
//! per host in `~/.fx/hosts/`, named by the host's group id, listing the
//! open instances' session ids in launch order, each with the agent profile
//! its instance runs in. Session files never change.
//!
//! The choice of what to restore is pure (`chooseRestore`); reading, writing,
//! and removing files are the edges.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const json_decode = @import("../shared/json_decode.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sort_utils = @import("../shared/sort_utils.zig");

const Allocator = std.mem.Allocator;

pub const format_version: u32 = 1;
pub const group_id_len = 16;
const max_record_bytes = 64 * 1024;

/// How many records `pruneOldest` keeps: the newest by when they were last
/// written. Every resume reads them all, so this bounds that work. An older
/// group's sessions still resume, one at a time.
pub const max_records = 100;
const max_id_len = 128;

/// One host's record. Its slices are borrowed from whoever holds it.
pub const Record = struct {
    group_id: []const u8,
    updated_ms: i64,
    sessions: []const []const u8,
    /// The profile each session's instance runs in, by index. Empty in a
    /// record written before profiles were saved, which names none.
    profiles: []const ?[]const u8 = &.{},
};

/// A session a record lists, with its instance's profile when it names one.
pub const Member = struct {
    id: []const u8,
    profile: ?[]const u8,
};

/// What resuming a session brings back: the group it came from, the profile
/// the resumed session ran in, and the group's other sessions in their saved
/// order. `others` is allocated by `chooseRestore`; its strings are borrowed
/// from the records.
pub const Restore = struct {
    group_id: []const u8,
    profile: ?[]const u8,
    others: []const Member,

    pub fn deinit(self: *Restore, alloc: Allocator) void {
        alloc.free(self.others);
        self.* = undefined;
    }
};

/// Which sessions come back with `resumed`, or null when no record lists it.
/// The newest record that lists `resumed` wins. Each of its other sessions
/// comes back only when no newer record lists it: a session resumed into
/// another host since then belongs to that host's group now.
pub fn chooseRestore(alloc: Allocator, records: []const Record, resumed: []const u8) !?Restore {
    var chosen: ?usize = null;
    for (records, 0..) |record, index| {
        if (!lists(record, resumed)) continue;
        if (chosen) |best| if (!newer(record, records[best])) continue;
        chosen = index;
    }
    const pick = records[chosen orelse return null];
    var profile: ?[]const u8 = null;
    var found = false;
    var others: std.ArrayList(Member) = .empty;
    errdefer others.deinit(alloc);
    for (pick.sessions, 0..) |id, index| {
        if (std.mem.eql(u8, id, resumed)) {
            if (!found) profile = profileAt(pick, index);
            found = true;
            continue;
        }
        if (listsMember(others.items, id)) continue;
        if (movedOn(records, pick, id)) continue;
        try others.append(alloc, .{ .id = id, .profile = profileAt(pick, index) });
    }
    return .{ .group_id = pick.group_id, .profile = profile, .others = try others.toOwnedSlice(alloc) };
}

fn profileAt(record: Record, index: usize) ?[]const u8 {
    return if (index < record.profiles.len) record.profiles[index] else null;
}

fn listsMember(members: []const Member, id: []const u8) bool {
    for (members) |member| if (std.mem.eql(u8, member.id, id)) return true;
    return false;
}

/// Whether `a` was written after `b`. Equal times order by group id, so the
/// choice never depends on the order files are listed in.
fn newer(a: Record, b: Record) bool {
    if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
    return std.mem.order(u8, a.group_id, b.group_id) == .gt;
}

fn lists(record: Record, id: []const u8) bool {
    return listsOne(record.sessions, id);
}

fn listsOne(ids: []const []const u8, id: []const u8) bool {
    for (ids) |value| if (std.mem.eql(u8, value, id)) return true;
    return false;
}

fn movedOn(records: []const Record, pick: Record, id: []const u8) bool {
    for (records) |record| {
        if (newer(record, pick) and lists(record, id)) return true;
    }
    return false;
}

/// Whether `id` is safe as a session or group id, and so as a file name:
/// 1 to 128 ASCII letters, digits, `-`, or `_`.
pub fn isValidId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_len) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

const Wire = struct {
    version: u32,
    updated_ms: i64,
    sessions: []const []const u8,
    profiles: ?[]const ?[]const u8 = null,
};

/// The record's file contents. The caller owns the bytes.
pub fn encode(alloc: Allocator, record: Record) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.json.Stringify.value(Wire{
        .version = format_version,
        .updated_ms = record.updated_ms,
        .sessions = record.sessions,
        .profiles = if (record.profiles.len > 0) record.profiles else null,
    }, .{ .emit_null_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

/// Reads record `group_id` from `bytes`, copying every string into `arena`.
/// Rejects another version, a malformed file, any unsafe id or profile name,
/// and a profile list that doesn't match the sessions. `encode` writes each
/// id and name as a JSON string, so one saved as an array of numbers is not
/// fx's.
pub fn decode(arena: Allocator, group_id: []const u8, bytes: []const u8) !Record {
    if (!isValidId(group_id)) return error.InvalidHostRecord;
    const wire = json_decode.text_only.parseFromSliceLeaky(Wire, arena, bytes, .{ .ignore_unknown_fields = true }) catch
        return error.InvalidHostRecord;
    if (wire.version != format_version) return error.InvalidHostRecord;
    const sessions = try arena.alloc([]const u8, wire.sessions.len);
    for (wire.sessions, sessions) |id, *copy| {
        if (!isValidId(id)) return error.InvalidHostRecord;
        copy.* = try arena.dupe(u8, id);
    }
    const names = wire.profiles orelse &.{};
    if (wire.profiles != null and names.len != sessions.len) return error.InvalidHostRecord;
    const profiles = try arena.alloc(?[]const u8, names.len);
    for (names, profiles) |name, *copy| {
        copy.* = if (name) |value| copy: {
            if (!isValidId(value)) return error.InvalidHostRecord;
            break :copy try arena.dupe(u8, value);
        } else null;
    }
    return .{
        .group_id = try arena.dupe(u8, group_id),
        .updated_ms = wire.updated_ms,
        .sessions = sessions,
        .profiles = profiles,
    };
}

/// Every record in `dir_path`, in an arena the caller frees with `deinit`.
/// A missing folder holds none; a file that can't be read is skipped and
/// logged.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    records: []const Record,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn loadAll(alloc: Allocator, dir_path: []const u8) !Loaded {
    const io = io_mod.getIo();
    var loaded: Loaded = .{ .arena = .init(alloc), .records = &.{} };
    errdefer loaded.arena.deinit();
    const arena = loaded.arena.allocator();
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return loaded,
        else => return err,
    };
    defer dir.close(io);
    var records: std.ArrayList(Record) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const group_id = entry.name[0 .. entry.name.len - ".json".len];
        const bytes = dir.readFileAlloc(io, entry.name, arena, .limited(max_record_bytes)) catch |err| {
            debug_trace.logf("host", "host_record_skipped file={s} err={s}", .{ entry.name, @errorName(err) });
            continue;
        };
        const record = decode(arena, group_id, bytes) catch |err| {
            debug_trace.logf("host", "host_record_skipped file={s} err={s}", .{ entry.name, @errorName(err) });
            continue;
        };
        try records.append(arena, record);
    }
    loaded.records = records.items;
    return loaded;
}

/// Writes `record` whole to `dir_path`, creating the folder when needed.
pub fn write(alloc: Allocator, dir_path: []const u8, record: Record) !void {
    if (!isValidId(record.group_id)) return error.InvalidHostRecord;
    for (record.sessions) |id| if (!isValidId(id)) return error.InvalidHostRecord;
    if (record.profiles.len > 0 and record.profiles.len != record.sessions.len) return error.InvalidHostRecord;
    for (record.profiles) |name| if (name) |value| if (!isValidId(value)) return error.InvalidHostRecord;
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), dir_path);
    const path = try filePath(alloc, dir_path, record.group_id);
    defer alloc.free(path);
    const bytes = try encode(alloc, record);
    defer alloc.free(bytes);
    try io_mod.writeFileAtomic(alloc, path, bytes);
}

/// The groups of `records` past the newest `keep`, oldest last written
/// first, leaving out `keep_group`, which the caller is about to use.
/// Caller owns the slice; its strings are borrowed from `records`.
pub fn staleGroups(alloc: Allocator, records: []const Record, keep: usize, keep_group: ?[]const u8) ![]const []const u8 {
    const order = try alloc.alloc(usize, records.len);
    defer alloc.free(order);
    for (order, 0..) |*slot, index| slot.* = index;
    sort_utils.sort(usize, order, records, struct {
        fn lessThan(list: []const Record, a: usize, b: usize) bool {
            return newer(list[a], list[b]);
        }
    }.lessThan);
    var stale: std.ArrayList([]const u8) = .empty;
    errdefer stale.deinit(alloc);
    var kept: usize = 0;
    for (order) |index| {
        const record = records[index];
        if (keep_group) |group| if (std.mem.eql(u8, record.group_id, group)) continue;
        if (kept < keep) {
            kept += 1;
            continue;
        }
        try stale.append(alloc, record.group_id);
    }
    std.mem.reverse([]const u8, stale.items);
    return stale.toOwnedSlice(alloc);
}

/// Removes from `dir_path` the records `staleGroups` picks out of `records`
/// with `max_records`. Returns how many it removed; one that can't be
/// removed is logged and left.
pub fn pruneOldest(alloc: Allocator, dir_path: []const u8, records: []const Record, keep_group: ?[]const u8) !usize {
    const stale = try staleGroups(alloc, records, max_records, keep_group);
    defer alloc.free(stale);
    var removed: usize = 0;
    for (stale) |group| {
        remove(alloc, dir_path, group) catch |err| {
            debug_trace.logf("host", "host_record_prune_failed group={s} err={s}", .{ group, @errorName(err) });
            continue;
        };
        removed += 1;
    }
    if (removed > 0) debug_trace.eventf("host", "host_records_pruned", .{}, "removed={d} kept={d}", .{ removed, records.len - removed });
    return removed;
}

/// Removes record `group_id` from `dir_path`, if it is there.
pub fn remove(alloc: Allocator, dir_path: []const u8, group_id: []const u8) !void {
    if (!isValidId(group_id)) return error.InvalidHostRecord;
    const path = try filePath(alloc, dir_path, group_id);
    defer alloc.free(path);
    std.Io.Dir.deleteFileAbsolute(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
}

fn filePath(alloc: Allocator, dir_path: []const u8, group_id: []const u8) ![]u8 {
    return alloc.print("{s}/{s}.json", .{ dir_path, group_id });
}

/// A new random group id of lowercase hex.
pub fn newGroupId() [group_id_len]u8 {
    var bytes: [group_id_len / 2]u8 = undefined;
    io_mod.getIo().random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}
