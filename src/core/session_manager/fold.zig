//! L2 pure core: lines in, state out.
//!
//! No I/O, no clock, no hidden allocation: every function takes its inputs
//! and returns or updates a value it owns. `plan` decides what a batch may
//! write; `apply` folds a written line into the state; `encodeState` and
//! `decodeState` turn the state into a snapshot and back. Resuming from the
//! newest snapshot must equal a full fold (`tests/tla/session_manager/ResumeSnapshot.tla`).

const std = @import("std");
const schema = @import("schema.zig");

const Interruption = struct { turn: u64, reason: schema.Reason };

/// One child spawned in this session (D22). Owns its slices.
pub const Child = struct {
    id: []u8,
    /// The child's newest work item.
    work_id: []u8,
    /// That work item is spawned and not finished.
    open: bool = true,
    /// How the newest finished work item ended; null before the first finish.
    outcome: ?schema.Outcome = null,
    /// fx's `data` from the newest `child_spawned` and `child_finished`.
    spawn_data: ?[]u8 = null,
    finish_data: ?[]u8 = null,
    /// Seq of the newest line about this child; fx uses it as a generation.
    seq: u64,

    fn deinit(child: Child, gpa: std.mem.Allocator) void {
        gpa.free(child.id);
        gpa.free(child.work_id);
        if (child.spawn_data) |data| gpa.free(data);
        if (child.finish_data) |data| gpa.free(data);
    }

    fn clone(child: Child, gpa: std.mem.Allocator) error{OutOfMemory}!Child {
        var copy = child;
        copy.id = try gpa.dupe(u8, child.id);
        errdefer gpa.free(copy.id);
        copy.work_id = try gpa.dupe(u8, child.work_id);
        errdefer gpa.free(copy.work_id);
        copy.spawn_data = try dupeOptional(gpa, child.spawn_data);
        errdefer if (copy.spawn_data) |data| gpa.free(data);
        copy.finish_data = try dupeOptional(gpa, child.finish_data);
        return copy;
    }

    fn eql(a: Child, b: Child) bool {
        return std.mem.eql(u8, a.id, b.id) and
            std.mem.eql(u8, a.work_id, b.work_id) and
            a.open == b.open and a.outcome == b.outcome and a.seq == b.seq and
            optionalEql(a.spawn_data, b.spawn_data) and
            optionalEql(a.finish_data, b.finish_data);
    }
};

/// Everything the log implies about a session except its identity, which
/// is line 1. Owns every slice; free with `deinit`.
pub const State = struct {
    /// Number of the open turn, if one is open.
    open_turn: ?u64 = null,
    /// The open turn carries a `turn_cancelling` line: the person cancelled
    /// it, so a reopen or a close ends it as cancelled (D108).
    open_turn_cancelling: bool = false,
    /// Highest turn number started; the next turn is this plus one.
    last_turn: u64 = 0,
    committed: u64 = 0,
    interrupted: u64 = 0,
    /// Of the ended turns, those that continue an earlier one, as fx sends a
    /// turn a crash cut off again: their start holds an item of a type the
    /// host names as a continuation. The list counts the turn they continue,
    /// not them (D111).
    continued: u64 = 0,
    /// The open turn holds a continuation item (D111).
    open_turn_continues: bool = false,
    last_interrupted: ?Interruption = null,
    /// Newest `set` value per key, as raw JSON.
    prefs: ?[]u8 = null,
    title: ?[]u8 = null,
    permissions: ?[]u8 = null,
    usage: ?[]u8 = null,
    workspace: ?[]u8 = null,
    language: ?[]u8 = null,
    client_prompt: ?[]u8 = null,
    tool_identities: ?[]u8 = null,
    moved_files: ?[]u8 = null,
    compaction_records: ?[]u8 = null,
    v1_source: ?[]u8 = null,
    /// Every child spawned in this session, in first-spawn order (D22).
    children: std.ArrayList(Child) = .empty,
    last_compaction_seq: ?u64 = null,
    /// Byte offset of the newest `compacted` line. fx's `data` there may
    /// keep a tail of earlier lines, which the adapter reads back to.
    compaction_offset: ?u64 = null,
    /// The last line is `closed`.
    clean_exit: bool = false,
    last_seq: u64 = 0,
    /// `ts` of line 1 and of the newest message, else the created time; 0
    /// before the publish (D20, D110). The session fills both in the copies it hands out, from the
    /// log it reads and writes; the fold and snapshots leave them alone.
    created_ms: u64 = 0,
    updated_ms: u64 = 0,

    pub fn deinit(state: *State, gpa: std.mem.Allocator) void {
        inline for (setting_fields) |name| {
            if (@field(state, name)) |value| gpa.free(value);
        }
        for (state.children.items) |child| child.deinit(gpa);
        state.children.deinit(gpa);
        state.* = undefined;
    }

    /// Forgets every child: a fork owns none of its source's (D5).
    pub fn clearChildren(state: *State, gpa: std.mem.Allocator) void {
        for (state.children.items) |child| child.deinit(gpa);
        state.children.clearRetainingCapacity();
    }

    /// A deep copy owned through `gpa`.
    pub fn clone(state: *const State, gpa: std.mem.Allocator) error{OutOfMemory}!State {
        var copy: State = state.*;
        copy.children = .empty;
        inline for (setting_fields) |name| @field(copy, name) = null;
        errdefer copy.deinit(gpa);
        inline for (setting_fields) |name| {
            if (@field(state, name)) |value| @field(copy, name) = try gpa.dupe(u8, value);
        }
        try copy.children.ensureTotalCapacity(gpa, state.children.items.len);
        for (state.children.items) |child| copy.children.appendAssumeCapacity(try child.clone(gpa));
        return copy;
    }

    fn settingPtr(state: *State, key: schema.SetKey) *?[]u8 {
        return switch (key) {
            inline else => |k| &@field(state, @tagName(k)),
        };
    }

    fn findChild(state: *const State, id: []const u8) ?usize {
        for (state.children.items, 0..) |child, i| {
            if (std.mem.eql(u8, child.id, id)) return i;
        }
        return null;
    }

    /// The child's newest work item, if it is unfinished.
    fn openWork(state: *const State, id: []const u8) ?[]const u8 {
        const child = state.children.items[state.findChild(id) orelse return null];
        return if (child.open) child.work_id else null;
    }

    fn spawnChild(state: *State, gpa: std.mem.Allocator, seq: u64, spawned: schema.Body.WorkItem) error{OutOfMemory}!void {
        const work_id = try gpa.dupe(u8, spawned.work_id);
        errdefer gpa.free(work_id);
        const data = try dupeOptional(gpa, spawned.data);
        errdefer if (data) |d| gpa.free(d);
        if (state.findChild(spawned.child)) |i| {
            const known = &state.children.items[i];
            gpa.free(known.work_id);
            if (known.spawn_data) |d| gpa.free(d);
            known.work_id = work_id;
            known.spawn_data = data;
            known.open = true;
            known.seq = seq;
            return;
        }
        const id = try gpa.dupe(u8, spawned.child);
        errdefer gpa.free(id);
        try state.children.append(gpa, .{ .id = id, .work_id = work_id, .spawn_data = data, .seq = seq });
    }

    /// Closes the child's open work item. A finish for any other work is
    /// not a line the manager writes, and changes nothing.
    fn finishChild(state: *State, gpa: std.mem.Allocator, seq: u64, finished: schema.Body.Finished) error{OutOfMemory}!void {
        const known = &state.children.items[state.findChild(finished.child) orelse return];
        if (!known.open or !std.mem.eql(u8, known.work_id, finished.work_id)) return;
        const data = try dupeOptional(gpa, finished.data);
        if (known.finish_data) |d| gpa.free(d);
        known.finish_data = data;
        known.open = false;
        known.outcome = finished.outcome;
        known.seq = seq;
    }

    /// The turns the list counts: each that ended, but a turn that
    /// continues an earlier one, which the earlier one already counts (D111).
    pub fn listedTurns(state: *const State) u64 {
        // Saturating: an older snapshot counted from lines that disagree
        // with it must not crash a listing (R3.1).
        return (state.committed +| state.interrupted) -| state.continued;
    }

    fn endContinuation(state: *State) void {
        if (state.open_turn_continues) state.continued += 1;
        state.open_turn_continues = false;
    }

    /// Field-by-field equality of the folded fields (not the two times),
    /// used by the fold-equivalence checks.
    pub fn eql(a: *const State, b: *const State) bool {
        if (a.open_turn != b.open_turn or a.last_turn != b.last_turn) return false;
        if (a.open_turn_cancelling != b.open_turn_cancelling) return false;
        if (a.committed != b.committed or a.interrupted != b.interrupted) return false;
        if (a.continued != b.continued or a.open_turn_continues != b.open_turn_continues) return false;
        if (!std.meta.eql(a.last_interrupted, b.last_interrupted)) return false;
        inline for (setting_fields) |name| {
            if (!optionalEql(@field(a, name), @field(b, name))) return false;
        }
        if (a.children.items.len != b.children.items.len) return false;
        for (a.children.items, b.children.items) |x, y| {
            if (!x.eql(y)) return false;
        }
        return a.last_compaction_seq == b.last_compaction_seq and
            a.compaction_offset == b.compaction_offset and
            a.clean_exit == b.clean_exit and
            a.last_seq == b.last_seq;
    }
};

const setting_fields = .{ "prefs", "title", "permissions", "usage", "workspace", "language", "client_prompt", "tool_identities", "moved_files", "compaction_records", "v1_source" };

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn dupeOptional(gpa: std.mem.Allocator, value: ?[]const u8) error{OutOfMemory}!?[]u8 {
    return if (value) |v| try gpa.dupe(u8, v) else null;
}

// ---------------------------------------------------------------------------
// Folding written lines

const Line = struct {
    seq: u64,
    /// Byte offset of the line in the log.
    offset: u64,
    body: schema.Body,
    /// An item of a type the host names as a continuation: its turn
    /// continues an earlier one (D111). The caller knows the names; the
    /// fold only counts (D17).
    continues: bool = false,
};

/// Folds one written line into `state`. Snapshot lines change nothing but
/// `last_seq`: they are a cache. In a forked session, child lines at or
/// before `fork_seq` belong to the source and are skipped.
pub fn apply(gpa: std.mem.Allocator, state: *State, fork_seq: u64, line: Line) error{OutOfMemory}!void {
    switch (line.body) {
        .session_created, .snapshot, .closed, .input_accepted, .input_delivered, .input_withdrawn => {},
        .item => if (line.continues and state.open_turn != null) {
            state.open_turn_continues = true;
        },
        .turn_started => |t| {
            state.open_turn = t.turn;
            state.open_turn_cancelling = false;
            state.open_turn_continues = false;
            state.last_turn = @max(state.last_turn, t.turn);
        },
        .turn_cancelling => state.open_turn_cancelling = true,
        .compacted => {
            state.last_compaction_seq = line.seq;
            state.compaction_offset = line.offset;
        },
        .turn_committed => {
            state.open_turn = null;
            state.open_turn_cancelling = false;
            state.committed += 1;
            state.endContinuation();
        },
        .turn_interrupted => |i| {
            state.open_turn = null;
            state.open_turn_cancelling = false;
            state.interrupted += 1;
            state.endContinuation();
            state.last_interrupted = .{ .turn = i.turn, .reason = i.reason };
        },
        .set => |s| {
            const copy = try gpa.dupe(u8, s.value);
            const slot = state.settingPtr(s.key);
            if (slot.*) |old| gpa.free(old);
            slot.* = copy;
        },
        .child_spawned => |c| if (line.seq > fork_seq) try state.spawnChild(gpa, line.seq, c),
        .child_finished => |c| if (line.seq > fork_seq) try state.finishChild(gpa, line.seq, c),
    }
    state.last_seq = line.seq;
    state.clean_exit = line.body == .closed;
}

// ---------------------------------------------------------------------------
// Planning a batch: the turn and child rules

/// What a caller asks the manager to append. The manager stamps turn
/// numbers; hosts never choose them.
pub const Event = union(enum) {
    turn_started,
    item: Piece,
    compacted: []const u8,
    turn_committed,
    turn_interrupted: schema.Reason,
    /// The person's cancel of the open turn, once per turn (D108).
    turn_cancelling,
    set: schema.Body.Setting,
    child_spawned: schema.Body.WorkItem,
    child_finished: schema.Body.Finished,
    input_accepted: schema.Body.InputAccepted,
    input_delivered: schema.Body.InputRef,
    input_withdrawn: schema.Body.InputRef,
};

/// One completed piece of a turn: fx's data, and the blobs it refers to.
pub const Piece = struct {
    /// fx's name for the piece, such as `steering` or `tool_result` (D17).
    type: []const u8,
    data: []const u8,
    blobs: []const []const u8 = &.{},
};

const TransitionError = error{InvalidTransition};

/// Pure: checks every event of a batch in order, as if the earlier ones
/// were already written, and fills `out` with the bodies to write. Nothing
/// changes when any event is refused, so a refused batch writes nothing.
pub fn plan(state: *const State, events: []const Event, out: []schema.Body) TransitionError!void {
    std.debug.assert(out.len == events.len);
    var open_turn = state.open_turn;
    var cancelling = state.open_turn_cancelling;
    var last_turn = state.last_turn;
    for (events, 0..) |event, i| {
        out[i] = switch (event) {
            .turn_started => blk: {
                if (open_turn != null) return error.InvalidTransition;
                last_turn += 1;
                open_turn = last_turn;
                cancelling = false;
                break :blk .{ .turn_started = .{ .turn = last_turn } };
            },
            .turn_cancelling => blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                if (cancelling) return error.InvalidTransition;
                cancelling = true;
                break :blk .{ .turn_cancelling = .{ .turn = turn } };
            },
            .item => |piece| .{ .item = .{
                .turn = open_turn orelse return error.InvalidTransition,
                .type = piece.type,
                .data = piece.data,
                .blobs = piece.blobs,
            } },
            .compacted => |data| .{ .compacted = .{ .turn = open_turn, .data = data } },
            .turn_committed => blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                open_turn = null;
                cancelling = false;
                break :blk .{ .turn_committed = .{ .turn = turn } };
            },
            .turn_interrupted => |reason| blk: {
                const turn = open_turn orelse return error.InvalidTransition;
                open_turn = null;
                cancelling = false;
                break :blk .{ .turn_interrupted = .{ .turn = turn, .reason = reason } };
            },
            .set => |s| .{ .set = s },
            // One unfinished work item per child (`tests/tla/session_manager/Subagents.tla`
            // OneOpenWork); a finish names exactly that one.
            .child_spawned => |c| blk: {
                if (openWorkAt(state, events[0..i], c.child) != null) return error.InvalidTransition;
                break :blk .{ .child_spawned = c };
            },
            .child_finished => |c| blk: {
                const open = openWorkAt(state, events[0..i], c.child) orelse return error.InvalidTransition;
                if (!std.mem.eql(u8, open, c.work_id)) return error.InvalidTransition;
                break :blk .{ .child_finished = c };
            },
            .input_accepted => |a| .{ .input_accepted = a },
            .input_delivered => |r| .{ .input_delivered = r },
            .input_withdrawn => |r| .{ .input_withdrawn = r },
        };
    }
}

/// The child's unfinished work item after `earlier` events of the batch,
/// already checked in order, are applied to `state`.
fn openWorkAt(state: *const State, earlier: []const Event, child: []const u8) ?[]const u8 {
    var open = state.openWork(child);
    for (earlier) |event| switch (event) {
        .child_spawned => |c| if (std.mem.eql(u8, c.child, child)) {
            open = c.work_id;
        },
        .child_finished => |c| if (std.mem.eql(u8, c.child, child)) {
            open = null;
        },
        else => {},
    };
    return open;
}

// ---------------------------------------------------------------------------
// Snapshots

/// Appends the state as one JSON object (without `last_seq` and
/// `clean_exit`, which the snapshot line's own position gives).
pub fn encodeState(gpa: std.mem.Allocator, out: *std.ArrayList(u8), state: *const State) error{OutOfMemory}!void {
    try out.print(gpa, "{{\"open_turn\":", .{});
    try printOptional(gpa, out, state.open_turn);
    // Written only when set, so a snapshot an older fx wrote, without the
    // field, reads the same (D108).
    if (state.open_turn_cancelling) try out.appendSlice(gpa, ",\"open_turn_cancelling\":true");
    if (state.open_turn_continues) try out.appendSlice(gpa, ",\"open_turn_continues\":true");
    try out.print(gpa, ",\"last_turn\":{d},\"committed\":{d},\"interrupted\":{d},\"continued\":{d},\"last_interrupted\":", .{
        state.last_turn, state.committed, state.interrupted, state.continued,
    });
    if (state.last_interrupted) |i| {
        try out.print(gpa, "{{\"turn\":{d},\"reason\":\"{s}\"}}", .{ i.turn, @tagName(i.reason) });
    } else try out.appendSlice(gpa, "null");
    // Raw values are written only when present, so a value that is the
    // JSON `null` stays distinct from no value.
    inline for (setting_fields) |name| {
        if (@field(state, name)) |value| try appendRawField(gpa, out, name, value);
    }
    try out.appendSlice(gpa, ",\"children\":[");
    for (state.children.items, 0..) |child, i| {
        if (i > 0) try out.append(gpa, ',');
        try out.appendSlice(gpa, "{\"id\":");
        try schema.appendJsonString(gpa, out, child.id);
        try out.appendSlice(gpa, ",\"work_id\":");
        try schema.appendJsonString(gpa, out, child.work_id);
        try out.print(gpa, ",\"open\":{s},\"seq\":{d}", .{ if (child.open) "true" else "false", child.seq });
        if (child.outcome) |outcome| try out.print(gpa, ",\"outcome\":\"{s}\"", .{@tagName(outcome)});
        if (child.spawn_data) |data| try appendRawField(gpa, out, "spawn_data", data);
        if (child.finish_data) |data| try appendRawField(gpa, out, "finish_data", data);
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, "],\"last_compaction_seq\":");
    try printOptional(gpa, out, state.last_compaction_seq);
    try out.appendSlice(gpa, ",\"compaction_offset\":");
    try printOptional(gpa, out, state.compaction_offset);
    try out.append(gpa, '}');
}

fn appendRawField(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime name: []const u8, value: []const u8) error{OutOfMemory}!void {
    try out.appendSlice(gpa, ",\"" ++ name ++ "\":");
    try out.appendSlice(gpa, value);
}

fn printOptional(gpa: std.mem.Allocator, out: *std.ArrayList(u8), value: ?u64) error{OutOfMemory}!void {
    if (value) |v| try out.print(gpa, "{d}", .{v}) else try out.appendSlice(gpa, "null");
}

/// Rebuilds a State from a snapshot's `state` object. `arena` holds only
/// parsing scratch; the result is owned through `gpa`.
pub fn decodeState(gpa: std.mem.Allocator, arena: std.mem.Allocator, raw: []const u8) schema.BodyError!State {
    return (try decodeSnapshotState(gpa, arena, raw)).state;
}

/// A snapshot's state, and whether the snapshot counted the turns that
/// continue earlier ones. One an older fx wrote did not, and its
/// `continued` reads 0 until the caller counts them (D111).
pub const DecodedState = struct { state: State, counts_continued: bool };

/// `decodeState`, saying whether the snapshot held `continued`.
pub fn decodeSnapshotState(gpa: std.mem.Allocator, arena: std.mem.Allocator, raw: []const u8) schema.BodyError!DecodedState {
    const f = try schema.Fields.parseObject(arena, raw);
    const continued = try f.opt(u64, "continued");
    var state: State = .{
        .open_turn = try f.opt(u64, "open_turn"),
        .open_turn_cancelling = try f.opt(bool, "open_turn_cancelling") orelse false,
        .last_turn = try f.req(u64, "last_turn"),
        .committed = try f.req(u64, "committed"),
        .interrupted = try f.req(u64, "interrupted"),
        .continued = continued orelse 0,
        .open_turn_continues = try f.opt(bool, "open_turn_continues") orelse false,
        .last_interrupted = try f.opt(Interruption, "last_interrupted"),
        .last_compaction_seq = try f.opt(u64, "last_compaction_seq"),
        .compaction_offset = try f.opt(u64, "compaction_offset"),
    };
    errdefer state.deinit(gpa);
    inline for (setting_fields) |name| {
        if (f.raw(name)) |value| @field(state, name) = try gpa.dupe(u8, value);
    }
    for (try schema.rawElements(arena, try f.rawReq("children"))) |raw_child| {
        const c = try schema.Fields.parseObject(arena, raw_child);
        const id = try gpa.dupe(u8, try c.req([]const u8, "id"));
        errdefer gpa.free(id);
        const work_id = try gpa.dupe(u8, try c.req([]const u8, "work_id"));
        errdefer gpa.free(work_id);
        const spawn_data = try dupeOptional(gpa, c.raw("spawn_data"));
        errdefer if (spawn_data) |data| gpa.free(data);
        const finish_data = try dupeOptional(gpa, c.raw("finish_data"));
        errdefer if (finish_data) |data| gpa.free(data);
        try state.children.append(gpa, .{
            .id = id,
            .work_id = work_id,
            .open = try c.req(bool, "open"),
            .outcome = try c.opt(schema.Outcome, "outcome"),
            .spawn_data = spawn_data,
            .finish_data = finish_data,
            .seq = try c.req(u64, "seq"),
        });
    }
    // A turn continues another only once it ended, so more continued turns
    // than ended ones, or counts that overflow, are a damaged snapshot (R3.1).
    const ended = std.math.add(u64, state.committed, state.interrupted) catch return error.BadBody;
    if (state.continued > ended) return error.BadBody;
    return .{ .state = state, .counts_continued = continued != null };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// An in-memory log: bodies with seqs, no bytes. Snapshots hold encoded state.
const MemLog = struct {
    arena: std.heap.ArenaAllocator,
    lines: std.ArrayList(Line) = .empty,

    fn init() MemLog {
        return .{ .arena = .init(testing.allocator) };
    }

    fn deinit(m: *MemLog) void {
        m.arena.deinit();
    }

    fn add(m: *MemLog, body: schema.Body) !void {
        const seq = m.lines.items.len + 1;
        try m.lines.append(m.arena.allocator(), .{ .seq = seq, .offset = seq * 100, .body = body });
    }
};
