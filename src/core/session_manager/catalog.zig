//! L3: the catalog, `index.jsonl`.
//!
//! The index is derived and rebuildable. It holds one checksummed line per
//! change: `put` (a session's summary), `opened` (a host opened it) and
//! `del` (a tombstone), appended under `index.lock` and never fsynced.
//! Folding it keeps the newest record per id; a tombstone is final, so a
//! deleted id never comes back (`tests/tla/session_manager/Catalog.tla` `NoResurrection`).
//! `list` reads only the index and self-heals entries whose folder is gone;
//! `rebuild` re-derives it from the folders and sweeps `.tmp` and `.trash`.
//!
//! Pure core: `encodeRecord`, `decodeRecord` and `Index.fold`.

const std = @import("std");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const diag = @import("diag.zig");
const lock_wait = @import("lock_wait.zig");

const index_name = "index.jsonl";
const index_tmp_name = "index.jsonl.tmp";
const lock_name = "index.lock";
/// How long an index write sleeps between tries of a held `index.lock`.
const index_lock_retry_ms: u64 = 5;

/// A `.tmp` entry younger than this may be a publish in progress.
const sweep_after_ms: i64 = 60 * 60 * 1000;

const host_count = @typeInfo(schema.Host).@"enum".field_names.len;

pub const Summary = struct {
    id: []const u8,
    role: schema.Role,
    /// The host that created the session.
    host: schema.Host,
    /// The workspace in effect.
    workspace: []const u8,
    /// Raw JSON string, as set.
    title: ?[]const u8 = null,
    /// Raw JSON string, as set (D18).
    language: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    created_ms: u64,
    updated_ms: u64,
    /// Turns that ended, committed or interrupted, but a turn that continues
    /// an earlier one (D111).
    turns: u64,
    /// For each host, the session's message time when that host last
    /// worked in it (D104, D110); older indexes hold the open time. 0 means
    /// never.
    opened_ms: [host_count]u64 = @splat(0),
    /// The log these facts were read from. A reader re-reads the log only
    /// when its own stamp differs, so an entry that a crash, an older build,
    /// or a missing write left behind is repaired on the next list instead of
    /// staying wrong (D107). Zero means an entry no reader can trust.
    log: session_mod.LogStamp = .{},
};

const Record = union(enum) {
    put: Summary,
    /// Read from indexes that older builds wrote; a resume now writes a
    /// whole `put` (D42).
    opened: struct { id: []const u8, host: schema.Host, ts_ms: u64 },
    del: struct { id: []const u8, ts_ms: u64 },
};

// ---------------------------------------------------------------------------
// Pure core

/// Appends one framed index line.
fn encodeRecord(gpa: std.mem.Allocator, out: *std.ArrayList(u8), record: Record) log_mod.FrameError!void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(gpa);
    switch (record) {
        .put => |p| {
            try payload.appendSlice(gpa, "{\"op\":\"put\",\"id\":");
            try schema.appendJsonString(gpa, &payload, p.id);
            try payload.print(gpa, ",\"role\":\"{s}\",\"host\":\"{s}\",\"workspace\":", .{ @tagName(p.role), @tagName(p.host) });
            try schema.appendJsonString(gpa, &payload, p.workspace);
            if (p.title) |title| {
                try payload.appendSlice(gpa, ",\"title\":");
                try payload.appendSlice(gpa, title);
            }
            if (p.language) |language| {
                try payload.appendSlice(gpa, ",\"language\":");
                try payload.appendSlice(gpa, language);
            }
            if (p.parent) |parent| {
                try payload.appendSlice(gpa, ",\"parent\":");
                try schema.appendJsonString(gpa, &payload, parent);
            }
            try payload.print(gpa, ",\"created\":{d},\"updated\":{d},\"turns\":{d},\"opened\":[", .{ p.created_ms, p.updated_ms, p.turns });
            for (p.opened_ms, 0..) |ts, i| {
                if (i > 0) try payload.append(gpa, ',');
                try payload.print(gpa, "{d}", .{ts});
            }
            try payload.append(gpa, ']');
            // The log the entry was made from, and the rules its time and
            // turn count follow. An entry without them, such as one an
            // older fx wrote, is repaired by the next list (D107, D110,
            // D111).
            try payload.print(gpa, ",\"log\":{d},\"log_mtime\":{d},\"updated_key\":\"{s}\",\"turns_key\":\"{s}\"", .{ p.log.len, p.log.mtime_ms, updated_key, turns_key });
        },
        .opened => |o| {
            try payload.appendSlice(gpa, "{\"op\":\"opened\",\"id\":");
            try schema.appendJsonString(gpa, &payload, o.id);
            try payload.print(gpa, ",\"host\":\"{s}\",\"ts\":{d}", .{ @tagName(o.host), o.ts_ms });
        },
        .del => |d| {
            try payload.appendSlice(gpa, "{\"op\":\"del\",\"id\":");
            try schema.appendJsonString(gpa, &payload, d.id);
            try payload.print(gpa, ",\"ts\":{d}", .{d.ts_ms});
        },
    }
    try log_mod.appendFramed(gpa, out, payload.items);
}

/// The rule a `put`'s `updated` follows: the newest message (D110). An entry
/// that names no rule, or another one, is re-read from its log by the next
/// list.
const updated_key = "message";

/// The rule a `put`'s `turns` follows: each turn that ended, with a turn a
/// later turn continues counted once (D111). An entry that names no rule, or
/// another one, is re-read from its log by the next list.
const turns_key = "ended";

/// Parses one index line, newline included. Null for a line that fails
/// its checksum or does not parse.
pub fn decodeRecord(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}!?Record {
    const payload = log_mod.checkFrame(line) catch return null;
    const object = try std.mem.concat(arena, u8, &.{ payload, "}" });
    const f = schema.Fields.parseObject(arena, object) catch |err| return unreadable(err);
    const op = f.req([]const u8, "op") catch |err| return unreadable(err);
    const id = f.req([]const u8, "id") catch |err| return unreadable(err);
    // The index is outside data: a hand-edited or corrupted line must never
    // carry a name into the session folder, so an id that is not a session id
    // rejects the line like a bad checksum does (R3.1, R3.2).
    if (!schema.validId(id)) return null;
    if (std.mem.eql(u8, op, "put")) {
        var summary: Summary = .{
            .id = id,
            .role = f.req(schema.Role, "role") catch |err| return unreadable(err),
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .workspace = f.req([]const u8, "workspace") catch |err| return unreadable(err),
            .title = f.raw("title"),
            .language = f.raw("language"),
            .parent = f.opt([]const u8, "parent") catch |err| return unreadable(err),
            .created_ms = f.req(u64, "created") catch |err| return unreadable(err),
            .updated_ms = f.req(u64, "updated") catch |err| return unreadable(err),
            .turns = f.req(u64, "turns") catch |err| return unreadable(err),
        };
        // An older build wrote no stamp, so the entry cannot be trusted and
        // the next list repairs it from the log (D107). Half a stamp is a
        // damaged line, not an absent one, so it rejects the line.
        const log_len: ?u64 = f.opt(u64, "log") catch |err| return unreadable(err);
        const log_mtime: ?u64 = f.opt(u64, "log_mtime") catch |err| return unreadable(err);
        if ((log_len == null) != (log_mtime == null)) return null;
        // An entry an older fx wrote holds the time of its newest activity
        // line, not of its newest message, so its stamp proves nothing
        // about its time: the next list repairs it, once (D110).
        const key = f.opt([]const u8, "updated_key") catch |err| return unreadable(err);
        // An entry an older fx wrote may count a continued turn twice, so it
        // is re-read once too (D111).
        const turns_rule = f.opt([]const u8, "turns_key") catch |err| return unreadable(err);
        const current_key = (if (key) |name| std.mem.eql(u8, name, updated_key) else false) and
            (if (turns_rule) |name| std.mem.eql(u8, name, turns_key) else false);
        if (log_len) |len| {
            if (current_key) summary.log = .{ .len = len, .mtime_ms = log_mtime.? };
        }
        const opened = f.raw("opened") orelse return null;
        summary.opened_ms = plainTimes(opened) orelse blk: {
            const times = f.req([]const u64, "opened") catch |err| return unreadable(err);
            if (times.len != host_count) return null;
            break :blk times[0..host_count].*;
        };
        return .{ .put = summary };
    }
    if (std.mem.eql(u8, op, "opened")) {
        return .{ .opened = .{
            .id = id,
            .host = f.req(schema.Host, "host") catch |err| return unreadable(err),
            .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err),
        } };
    }
    if (std.mem.eql(u8, op, "del")) {
        return .{ .del = .{ .id = id, .ts_ms = f.req(u64, "ts") catch |err| return unreadable(err) } };
    }
    return null;
}

/// A field that does not parse makes its index line unreadable, but
/// running out of memory while reading it stays an error.
fn unreadable(err: schema.BodyError) error{OutOfMemory}!?Record {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadBody => null,
    };
}

/// Pure: `opened` as `encodeRecord` writes it, `[t,t,...]` with one plain
/// unsigned number per host, read without a second JSON parse. Null for
/// anything else, which that parse then decides, so results never differ.
fn plainTimes(raw: []const u8) ?[host_count]u64 {
    if (raw.len < 2 or raw[0] != '[' or raw[raw.len - 1] != ']') return null;
    var times: [host_count]u64 = undefined;
    var it = std.mem.splitScalar(u8, raw[1 .. raw.len - 1], ',');
    for (&times) |*time| {
        const digits = it.next() orelse return null;
        if (digits.len == 0 or digits.len > 19 or (digits.len > 1 and digits[0] == '0')) return null;
        for (digits) |c| if (c < '0' or c > '9') return null;
        time.* = std.fmt.parseInt(u64, digits, 10) catch return null;
    }
    return if (it.next() == null) times else null;
}

const Entry = struct {
    summary: Summary,
    deleted: bool,
};

/// The folded index: the newest summary per id, and every tombstone.
/// Owns everything through its arena.
const Index = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.array_hash_map.String(Entry) = .empty,
    /// Lines that failed their checksum or did not parse.
    damaged_lines: u64 = 0,
    /// Lines folded.
    lines: u64 = 0,

    fn deinit(index: *Index) void {
        index.arena.deinit();
    }

    /// Pure: about how large the index is with one line per id, from the
    /// `folded_bytes` it was folded from and the share of its lines that
    /// are still the newest of their id.
    fn liveBytes(index: *const Index, folded_bytes: usize) usize {
        if (index.lines == 0) return 0;
        // At most `folded_bytes`, so the cast holds.
        return @intCast(@as(u128, folded_bytes) * @min(index.entries.count(), index.lines) / index.lines);
    }

    /// Pure: folds index bytes. A bad line is counted and skipped; a torn
    /// final line is ignored.
    fn fold(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!Index {
        var index: Index = .{ .arena = .init(gpa) };
        errdefer index.deinit();
        const arena = index.arena.allocator();
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, bytes, at, '\n')) |nl| : (at = nl + 1) {
            const record = (try decodeRecord(arena, bytes[at .. nl + 1])) orelse {
                index.damaged_lines += 1;
                continue;
            };
            index.lines += 1;
            try index.apply(record);
        }
        return index;
    }

    fn apply(index: *Index, record: Record) error{OutOfMemory}!void {
        const arena = index.arena.allocator();
        switch (record) {
            .put => |summary| {
                const slot = try index.entries.getOrPut(arena, summary.id);
                if (slot.found_existing) {
                    // A tombstone is final.
                    if (slot.value_ptr.deleted) return;
                    var merged = summary;
                    for (&merged.opened_ms, slot.value_ptr.summary.opened_ms) |*ts, old| ts.* = @max(ts.*, old);
                    slot.value_ptr.summary = merged;
                } else {
                    slot.value_ptr.* = .{ .summary = summary, .deleted = false };
                }
            },
            .opened => |o| if (index.entries.getPtr(o.id)) |entry| {
                const i = @backingInt(o.host);
                entry.summary.opened_ms[i] = @max(entry.summary.opened_ms[i], o.ts_ms);
            },
            .del => |d| {
                const slot = try index.entries.getOrPut(arena, d.id);
                if (!slot.found_existing) {
                    slot.value_ptr.summary = .{ .id = d.id, .role = .root, .host = .app, .workspace = "", .created_ms = d.ts_ms, .updated_ms = d.ts_ms, .turns = 0 };
                }
                slot.value_ptr.deleted = true;
            },
        }
    }

    fn isDeleted(index: *const Index, id: []const u8) bool {
        const entry = index.entries.get(id) orelse return false;
        return entry.deleted;
    }
};

// ---------------------------------------------------------------------------
// Effectful shell

const Error = error{ Busy, OutOfMemory } || storage.IoFault;

pub const Filter = union(enum) { all, workspace: []const u8 };

/// Where the next page of `list` starts.
pub const Cursor = struct {
    updated_ms: u64,
    id_buffer: [255]u8 = undefined,
    id_len: usize = 0,

    fn id(c: *const Cursor) []const u8 {
        return c.id_buffer[0..c.id_len];
    }
};

pub const Page = struct {
    arena: std.heap.ArenaAllocator,
    /// Newest first.
    items: []Summary,
    next: ?Cursor,

    pub fn deinit(page: *Page) void {
        page.arena.deinit();
    }
};

pub const Target = union(enum) {
    /// The newest updated root session in the workspace, from any host.
    last,
    /// The root session this host last worked in, in the workspace (`-c`, D104).
    last_opened: schema.Host,
};

pub const Rebuilt = struct { sessions: u64, swept: u64 };

/// `index.lock`, opened once and kept for the manager's life (it is never
/// renamed or removed). The flock excludes other processes; `mutex`
/// excludes this process's threads, which share one open file and so one
/// flock. A crash drops both, as before.
pub const IndexLock = struct {
    mutex: std.Io.Mutex = .init,
    file: ?storage.File = null,
    /// An append folds the index to see whether to rewrite it only once it
    /// is twice this: its size with one line per id as this manager last
    /// folded or rewrote it, or its whole size when that fold found it too
    /// live to rewrite; 0 until then. So each fold is paid for by as many
    /// appended bytes.
    baseline_bytes: std.atomic.Value(usize) = .init(0),

    pub fn close(lock: *IndexLock, s: storage.Storage) void {
        if (lock.file) |file| s.closeFile(file);
        lock.file = null;
    }
};

pub const Catalog = struct {
    env: *const session_mod.Env,
    lock: *IndexLock,

    pub fn put(cat: Catalog, summary: Summary) Error!void {
        try cat.append(.{ .put = summary });
        cat.env.observeCatalog(summary.id, .index_put);
    }

    pub fn del(cat: Catalog, id: []const u8, ts_ms: u64) Error!void {
        try cat.append(.{ .del = .{ .id = id, .ts_ms = ts_ms } });
        cat.env.observeCatalog(id, .index_del);
    }

    /// Reads and folds the index without its lock. The file only grows,
    /// or is replaced whole by a rename, so a reader always sees a prefix
    /// of whole lines plus at most one torn line, which the fold ignores.
    /// Damaged lines are dropped by rewriting the index, reported once, and
    /// a rewrite the store refuses clears `write_allowed` for the pass.
    fn load(cat: Catalog, gpa: std.mem.Allocator, write_allowed: *bool) Error!Index {
        const bytes = try cat.readIndex(gpa);
        defer gpa.free(bytes);
        var index = try Index.fold(gpa, bytes);
        errdefer index.deinit();
        cat.lock.baseline_bytes.store(index.liveBytes(bytes.len), .monotonic);
        if (index.damaged_lines > 0) {
            cat.rewriteDamaged(&index) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // The fold already dropped the damaged lines, so the listing
                // is right without the rewrite; a store that will not take it,
                // whether its lock is held or its folder read-only, is a stale
                // index, not a failed command (R3.1, D107). Either way the
                // refusal stands for the whole pass, so no later write in it
                // waits out the lock again (R2.3).
                else => {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = "" });
                },
            };
        }
        return index;
    }

    /// Drops the folded index's damaged lines from the file, under its lock.
    fn rewriteDamaged(cat: Catalog, index: *Index) Error!void {
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        try cat.writeFresh(index);
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = "", .count = index.damaged_lines });
        index.damaged_lines = 0;
    }

    /// Root sessions, newest updated first, `limit` per page. Entries whose
    /// folder is gone are tombstoned and skipped (self-heal), and entries
    /// whose log no longer matches them are re-read from that log first, so a
    /// listing never shows a time or a turn count the log does not hold
    /// (D107).
    pub fn list(cat: Catalog, gpa: std.mem.Allocator, filter: Filter, cursor: ?Cursor, limit: usize) Error!Page {
        // One refusal to write means the store will not take writes now, such
        // as when another fx holds the index lock or the profile is read-only.
        // Each attempt can wait out the lock's deadline, so this pass tries
        // once and keeps the rest of its repairs in memory (R2.3, D107).
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        var page: Page = .{ .arena = .init(gpa), .items = &.{}, .next = null };
        errdefer page.deinit();
        const arena = page.arena.allocator();
        try cat.refreshStale(arena, &index, &write_allowed);
        const candidates = try sorted(arena, &index, filter, cursor);
        var items: std.ArrayList(Summary) = .empty;
        var i: usize = 0;
        while (i < candidates.len and items.items.len < limit) : (i += 1) {
            if (!try cat.healIfGone(candidates[i].id, &write_allowed)) continue;
            try items.append(arena, try copySummary(arena, candidates[i].*));
        }
        if (i < candidates.len and items.items.len == limit) {
            const last = items.items[items.items.len - 1];
            var next: Cursor = .{ .updated_ms = last.updated_ms, .id_len = last.id.len };
            @memcpy(next.id_buffer[0..last.id.len], last.id);
            page.next = next;
        }
        page.items = items.items;
        return page;
    }

    /// Resolves `.last` or `.last_opened{host}` to an id the caller owns.
    pub fn resolve(cat: Catalog, gpa: std.mem.Allocator, workspace: []const u8, target: Target) Error!?[]u8 {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        try cat.refreshStale(arena_state.allocator(), &index, &write_allowed);
        while (true) {
            var best: ?*const Summary = null;
            var best_key: u64 = 0;
            var it = index.entries.iterator();
            while (it.next()) |kv| {
                const entry = kv.value_ptr;
                if (entry.deleted or entry.summary.role != .root) continue;
                if (!std.mem.eql(u8, entry.summary.workspace, workspace)) continue;
                const key = switch (target) {
                    .last => entry.summary.updated_ms,
                    .last_opened => |host| entry.summary.opened_ms[@backingInt(host)],
                };
                if (key == 0 and target == .last_opened) continue;
                // A tie resolves as `list` sorts: the smaller id first (D11).
                const better = best == null or key > best_key or
                    (key == best_key and std.mem.lessThan(u8, entry.summary.id, best.?.id));
                if (better) {
                    best = &entry.summary;
                    best_key = key;
                }
            }
            const found = best orelse return null;
            if (try cat.healIfGone(found.id, &write_allowed)) return try gpa.dupe(u8, found.id);
            // Gone: its tombstone is in the file now; forget it here too.
            index.entries.getPtr(found.id).?.deleted = true;
        }
    }

    pub fn isDeleted(cat: Catalog, gpa: std.mem.Allocator, id: []const u8) Error!bool {
        var write_allowed = true;
        var index = try cat.load(gpa, &write_allowed);
        defer index.deinit();
        return index.isDeleted(id);
    }

    /// Re-derives the index from the session folders under `index.lock`,
    /// keeping tombstones and each host's open times from the old index,
    /// then sweeps `.trash` and old `.tmp` entries.
    pub fn rebuild(cat: Catalog, gpa: std.mem.Allocator) Error!Rebuilt {
        const env = cat.env;
        const s = env.s;
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const old_bytes = try cat.readIndex(gpa);
        defer gpa.free(old_bytes);
        var old = try Index.fold(gpa, old_bytes);
        defer old.deinit();

        var fresh: Index = .{ .arena = .init(gpa) };
        defer fresh.deinit();
        const arena = fresh.arena.allocator();
        var sessions: u64 = 0;
        var listing = s.list(env.root);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (entry.kind != .directory or !schema.validId(entry.name)) continue;
            const id = try arena.dupe(u8, entry.name);
            var summary = session_mod.readSummary(env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Damaged or unreadable: listed by id so it can be recovered.
                else => {
                    try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
                    sessions += 1;
                    continue;
                },
            };
            defer summary.deinit(gpa);
            var derived = try summaryFrom(arena, &summary);
            if (old.entries.get(id)) |known| derived.opened_ms = known.summary.opened_ms;
            if (old.isDeleted(id)) continue;
            try fresh.apply(.{ .put = derived });
            sessions += 1;
        }
        if (env.isPlanted(.rebuild_resurrects)) try cat.plantedResurrect(&fresh);
        var it = old.entries.iterator();
        while (it.next()) |kv| {
            if (kv.value_ptr.deleted) try fresh.apply(.{ .del = .{ .id = try arena.dupe(u8, kv.key_ptr.*), .ts_ms = kv.value_ptr.summary.updated_ms } });
        }
        try cat.writeFresh(&fresh);
        const swept = try cat.sweep();
        if (swept > 0) diag.report(env.diagnostics, .{ .kind = .rebuild_swept, .session_id = "", .count = swept });
        env.observeCatalog("", .rebuilt);
        return .{ .sessions = sessions, .swept = swept };
    }

    /// Hooks only: the planted Catalog bug lists `.trash` entries as live.
    fn plantedResurrect(cat: Catalog, fresh: *Index) Error!void {
        const s = cat.env.s;
        const trash = s.openDir(cat.env.root, ".trash") catch return;
        defer s.closeDir(trash);
        var listing = s.list(trash);
        while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
            if (!schema.validId(entry.name)) continue;
            const id = try fresh.arena.allocator().dupe(u8, entry.name);
            try fresh.apply(.{ .put = .{ .id = id, .role = .root, .host = .app, .workspace = "/w", .created_ms = 0, .updated_ms = 0, .turns = 0 } });
        }
    }

    // -- internals -----------------------------------------------------------

    fn append(cat: Catalog, record: Record) Error!void {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        encodeRecord(gpa, &line, record) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.TooLarge => error.Io,
        };
        const lock = try cat.acquireIndexLock();
        defer cat.releaseIndexLock(lock);
        const file = s.openFile(env.root, index_name, .read_write) catch |err| switch (err) {
            error.NotFound => s.createFile(env.root, index_name) catch |io_err| return storage.ioFault(io_err),
            else => |io_err| return storage.ioFault(io_err),
        };
        defer s.closeDerived(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        // A crash may have left half a line; never glue a record onto it.
        const end = log_mod.lastLineEnd(s, file, len) catch |io_err| return storage.ioFault(io_err);
        if (end != len) s.setLength(file, end) catch |io_err| return storage.ioFault(io_err);
        s.writeAt(file, line.items, end) catch |io_err| return storage.ioFault(io_err);
        const size = end + line.items.len;
        if (size <= env.options.index_compact_bytes or size <= 2 * cat.lock.baseline_bytes.load(.monotonic)) return;
        const bytes = try cat.readIndex(gpa);
        defer gpa.free(bytes);
        var index = try Index.fold(gpa, bytes);
        defer index.deinit();
        // Rewritten once at least half its lines are stale; otherwise looked
        // at again only once it has doubled, so each fold is paid for by as
        // many appended bytes and a live index is not rewritten every time.
        if (bytes.len >= 2 * index.liveBytes(bytes.len)) try cat.writeFresh(&index) else cat.lock.baseline_bytes.store(bytes.len, .monotonic);
    }

    /// Replaces the index with one line per id, atomically: a temporary
    /// file, synced, renamed over the old one. Caller holds `index.lock`.
    fn writeFresh(cat: Catalog, index: *const Index) Error!void {
        const env = cat.env;
        const s = env.s;
        const gpa = env.gpa;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        var it = index.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            const record: Record = if (entry.deleted)
                .{ .del = .{ .id = entry.summary.id, .ts_ms = entry.summary.updated_ms } }
            else
                .{ .put = entry.summary };
            encodeRecord(gpa, &bytes, record) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.TooLarge => error.Io,
            };
        }
        s.deleteFile(env.root, index_tmp_name) catch |err| switch (err) {
            error.NotFound => {},
            else => |io_err| return storage.ioFault(io_err),
        };
        const file = s.createFile(env.root, index_tmp_name) catch |io_err| return storage.ioFault(io_err);
        defer s.closeFile(file);
        if (bytes.items.len > 0) s.writeAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        s.sync(file) catch |io_err| return storage.ioFault(io_err);
        s.rename(env.root, index_tmp_name, env.root, index_name) catch |io_err| return storage.ioFault(io_err);
        cat.lock.baseline_bytes.store(bytes.items.len, .monotonic);
        s.syncDir(env.root) catch |io_err| return storage.ioFault(io_err);
    }

    /// The whole index file; empty when there is none. Caller owns it.
    fn readIndex(cat: Catalog, gpa: std.mem.Allocator) Error![]u8 {
        const s = cat.env.s;
        const file = s.openFile(cat.env.root, index_name, .read_only) catch |err| return switch (err) {
            error.NotFound => try gpa.alloc(u8, 0),
            else => |io_err| storage.ioFault(io_err),
        };
        defer s.closeFile(file);
        const len = s.length(file) catch |io_err| return storage.ioFault(io_err);
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(gpa);
        try bytes.resize(gpa, @intCast(len));
        const n = s.readAt(file, bytes.items, 0) catch |io_err| return storage.ioFault(io_err);
        // Shorter only if a writer cut a torn tail meanwhile.
        bytes.shrinkRetainingCapacity(n);
        return bytes.toOwnedSlice(gpa);
    }

    fn acquireIndexLock(cat: Catalog) Error!storage.File {
        const env = cat.env;
        const s = env.s;
        cat.lock.mutex.lockUncancelable(s.io);
        errdefer cat.lock.mutex.unlock(s.io);
        const file = cat.lock.file orelse blk: {
            const opened_file = s.openFile(env.root, lock_name, .read_write) catch |err| switch (err) {
                error.NotFound => s.createFile(env.root, lock_name) catch |create_err| switch (create_err) {
                    // Another process created it first.
                    error.AlreadyExists => s.openFile(env.root, lock_name, .read_write) catch |io_err| return storage.ioFault(io_err),
                    else => |io_err| return storage.ioFault(io_err),
                },
                else => |io_err| return storage.ioFault(io_err),
            };
            cat.lock.file = opened_file;
            break :blk opened_file;
        };
        const wait: lock_wait.Wait = .{ .budget_ms = env.options.lock_wait_ms, .retry_ms = index_lock_retry_ms };
        const started = std.Io.Timestamp.now(s.io, .awake);
        var sleeps: u64 = 0;
        // flock has no timed wait, so the wait polls a non-blocking try between short sleeps.
        while (!(s.tryLock(file) catch |io_err| return storage.ioFault(io_err))) : (sleeps += 1) {
            const elapsed_ms = lock_wait.elapsedMs(started, std.Io.Timestamp.now(s.io, .awake));
            switch (lock_wait.afterFailedTry(wait, elapsed_ms, sleeps)) {
                .give_up => return error.Busy,
                .sleep_ms => |ms| s.io.sleep(.fromMilliseconds(@intCast(ms)), .awake) catch return error.Busy,
            }
        }
        return file;
    }

    fn releaseIndexLock(cat: Catalog, file: storage.File) void {
        cat.env.s.unlock(file);
        cat.lock.mutex.unlock(cat.env.s.io);
    }

    /// Whether the session's folder still exists; if not, it is tombstoned
    /// (`tests/tla/session_manager/Catalog.tla` `Heal`) and reported once.
    /// One `stat` of the folder, no open: a published folder always holds
    /// its synced log (publish renames it in whole, delete renames it away),
    /// so the folder alone decides. `rebuild` checks the logs themselves.
    /// Reads the log behind every live root entry whose stamp no longer
    /// matches it, and writes the entry again from that log. One stat per
    /// entry, and the log is read only when it changed, so a listing stays
    /// cheap while no entry can keep a time or a turn count the log dropped
    /// (D107). An entry an older fx wrote carries no stamp, so it is re-read
    /// once and then matches.
    fn refreshStale(cat: Catalog, arena: std.mem.Allocator, index: *Index, write_allowed: *bool) error{OutOfMemory}!void {
        var stale: std.ArrayList([]const u8) = .empty;
        var it = index.entries.iterator();
        while (it.next()) |kv| {
            const entry = kv.value_ptr;
            if (entry.deleted or entry.summary.role != .root) continue;
            const stamp = cat.logStamp(entry.summary.id) orelse continue;
            if (stamp.same(entry.summary.log)) continue;
            try stale.append(arena, kv.key_ptr.*);
        }
        for (stale.items) |id| {
            const before = index.entries.getPtr(id) orelse continue;
            var summary = session_mod.readSummary(cat.env, id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // Unreadable or damaged: the entry stands, and the doctor's
                // recover path is where it gets fixed (D70).
                else => continue,
            };
            defer summary.deinit(cat.env.gpa);
            var fixed = summaryFrom(arena, &summary) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
            };
            // The host times a resume or a turn credited are in the index
            // only, so they carry over (D104).
            fixed.opened_ms = before.summary.opened_ms;
            try index.apply(.{ .put = fixed });
            // The listing already holds the repaired entry, so a store that
            // will not take the write, such as one whose index lock another
            // fx holds or one that is read-only, records a stale index and
            // returns the right answer anyway (R2.1, D107).
            if (!write_allowed.*) {
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                continue;
            }
            cat.put(fixed) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    write_allowed.* = false;
                    diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                },
            };
        }
    }

    /// The log's stamp for `id`, which a cached entry must match, or null
    /// when there is no log to match. A session whose folder or log cannot be
    /// read is no reason to fail the whole listing, so this probe answers
    /// null and says so in the trace; the entry then stands as it is, and the
    /// heal, the live listing, or the doctor report that session by its own
    /// rules (R3.1).
    fn logStamp(cat: Catalog, id: []const u8) ?session_mod.LogStamp {
        if (!schema.validId(id)) return null;
        const s = cat.env.s;
        const dir = s.openDir(cat.env.root, id) catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        defer s.closeDir(dir);
        const st = s.stat(dir, "log.jsonl") catch |err| switch (err) {
            error.NotFound => return null,
            else => {
                diag.report(cat.env.diagnostics, .{ .kind = .index_unreadable, .session_id = id });
                return null;
            },
        };
        if (st.kind != .file) return null;
        return .{ .len = st.size, .mtime_ms = std.math.cast(u64, st.mtime_ms) orelse 0 };
    }

    fn healIfGone(cat: Catalog, id: []const u8, write_allowed: *bool) Error!bool {
        const s = cat.env.s;
        const present = if (s.stat(cat.env.root, id)) |st| st.kind == .directory else |err| switch (err) {
            error.NotFound => false,
            else => |io_err| return storage.ioFault(io_err),
        };
        if (present) return true;
        if (!write_allowed.*) {
            diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
            return false;
        }
        cat.del(id, nowMs(cat.env)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Its folder is gone, so the listing leaves it out either way; a
            // store that will not take the tombstone is a stale index, not a
            // failed command (R3.1, D107).
            else => {
                write_allowed.* = false;
                diag.report(cat.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
                return false;
            },
        };
        diag.report(cat.env.diagnostics, .{ .kind = .index_healed, .session_id = id, .count = 1 });
        cat.env.observeCatalog(id, .healed);
        return false;
    }

    /// The live roots `filter` keeps that follow `cursor`, newest first,
    /// pointing into `index`.
    fn sorted(arena: std.mem.Allocator, index: *const Index, filter: Filter, cursor: ?Cursor) error{OutOfMemory}![]const *const Summary {
        var out: std.ArrayList(*const Summary) = .empty;
        for (index.entries.values()) |*entry| {
            if (entry.deleted or entry.summary.role != .root) continue;
            switch (filter) {
                .all => {},
                .workspace => |w| if (!std.mem.eql(u8, entry.summary.workspace, w)) continue,
            }
            if (cursor) |c| if (!isAfter(entry.summary, c)) continue;
            try out.append(arena, &entry.summary);
        }
        // Ids are unique, so the order is total: no stable sort, which
        // moves whole summaries, is needed.
        std.mem.sortUnstable(*const Summary, out.items, {}, newerFirst);
        return out.items;
    }

    /// Removes `.trash` entries, and `.tmp` entries old enough that no
    /// publish can still be writing them. Caller holds `index.lock`.
    fn sweep(cat: Catalog) Error!u64 {
        const env = cat.env;
        const s = env.s;
        var swept: u64 = 0;
        const now = std.math.cast(i64, nowMs(env)) orelse std.math.maxInt(i64);
        for ([_][]const u8{ ".trash", ".tmp" }) |folder| {
            const dir = s.openDir(env.root, folder) catch |err| switch (err) {
                error.NotFound => continue,
                else => |io_err| return storage.ioFault(io_err),
            };
            defer s.closeDir(dir);
            var names: std.ArrayList([]u8) = .empty;
            defer {
                for (names.items) |n| env.gpa.free(n);
                names.deinit(env.gpa);
            }
            var listing = s.list(dir);
            while (listing.next() catch |io_err| return storage.ioFault(io_err)) |entry| {
                try names.append(env.gpa, try env.gpa.dupe(u8, entry.name));
            }
            for (names.items) |name| {
                if (!schema.validId(name)) continue;
                if (std.mem.eql(u8, folder, ".tmp")) {
                    const st = s.stat(dir, name) catch continue;
                    if (now - st.mtime_ms < sweep_after_ms) continue;
                }
                s.deleteTree(dir, name) catch |io_err| return storage.ioFault(io_err);
                swept += 1;
            }
        }
        return swept;
    }
};

fn nowMs(env: *const session_mod.Env) u64 {
    return std.math.cast(u64, std.Io.Timestamp.now(env.s.io, .real).toMilliseconds()) orelse 0;
}

fn newerFirst(_: void, a: *const Summary, b: *const Summary) bool {
    if (a.updated_ms != b.updated_ms) return a.updated_ms > b.updated_ms;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// Whether `s` sorts after the cursor's entry.
fn isAfter(s: Summary, c: Cursor) bool {
    if (s.updated_ms != c.updated_ms) return s.updated_ms < c.updated_ms;
    return std.mem.lessThan(u8, c.id(), s.id);
}

fn copySummary(arena: std.mem.Allocator, s: Summary) error{OutOfMemory}!Summary {
    var copy = s;
    copy.id = try arena.dupe(u8, s.id);
    copy.workspace = try arena.dupe(u8, s.workspace);
    if (s.title) |t| copy.title = try arena.dupe(u8, t);
    if (s.language) |l| copy.language = try arena.dupe(u8, l);
    if (s.parent) |p| copy.parent = try arena.dupe(u8, p);
    return copy;
}

/// The index record for a session read from its folder.
fn summaryFrom(arena: std.mem.Allocator, summary: *const session_mod.Summary) error{OutOfMemory}!Summary {
    const identity = &summary.identity;
    const state = &summary.state;
    // A saved workspace that is not text leaves line 1's in effect.
    const workspace = if (state.workspace) |raw|
        (try schema.jsonText(arena, raw)) orelse identity.workspace
    else
        identity.workspace;
    return .{
        .id = try arena.dupe(u8, identity.id),
        .role = identity.role,
        .host = identity.host,
        .workspace = try arena.dupe(u8, workspace),
        .title = if (state.title) |t| try arena.dupe(u8, t) else null,
        .language = if (state.language) |l| try arena.dupe(u8, l) else null,
        .parent = if (identity.parent) |p| try arena.dupe(u8, p) else null,
        .created_ms = summary.created_ms,
        .updated_ms = summary.updated_ms,
        .turns = state.listedTurns(),
        .log = summary.log,
    };
}

// ---------------------------------------------------------------------------
// Tests (pure)
