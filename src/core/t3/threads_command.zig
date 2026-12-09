//! `tx threads --json`: every T3 thread from every project, grouped, for
//! Rex's "Tx: Threads…" palette. One read of T3's shell snapshot gives each
//! thread's pending approval or question, which `t3 thread list` lacks, and
//! covers every project, which `t3 thread list` doesn't.
const std = @import("std");
const connection = @import("connection.zig");
const rpc = @import("rpc.zig");
const thread_group = @import("thread_group.zig");
const failure = @import("failure.zig");
const io_mod = @import("../shared/io.zig");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// One row of the output.
pub const Row = struct {
    threadId: []const u8,
    title: []const u8,
    group: []const u8,
    projectId: []const u8,
    projectTitle: []const u8,
    projectRoot: []const u8,
};

/// The rows for a T3 shell snapshot: available top-level threads, ordered by
/// group (`thread_group.order`); pins in T3's order, others newest first. Strings borrow
/// from `snapshot`; the slice belongs to `alloc`.
pub fn rows(alloc: Allocator, snapshot: Value) ![]Row {
    const Entry = struct { group: thread_group.Group, when: []const u8, pin_key: []const u8, row: Row };
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(alloc);
    for (array(field(snapshot, "threads"))) |thread| {
        if (!available(thread)) continue;
        if (string(field(field(thread, "lineage"), "parentThreadId")).len != 0) continue;
        const project_id = string(field(thread, "projectId"));
        const project = projectById(snapshot, project_id);
        const group = thread_group.of(thread);
        const title = string(field(thread, "title"));
        try entries.append(alloc, .{
            .group = group,
            .when = activityTime(thread),
            .pin_key = string(field(thread, "pinOrderKey")),
            .row = .{
                .threadId = string(field(thread, "id")),
                .title = if (title.len != 0) title else "Untitled thread",
                .group = @tagName(group),
                .projectId = project_id,
                .projectTitle = string(field(project, "title")),
                .projectRoot = string(field(project, "workspaceRoot")),
            },
        });
    }
    std.mem.sort(Entry, entries.items, {}, struct {
        fn before(_: void, a: Entry, b: Entry) bool {
            if (a.group != b.group) return @backingInt(a.group) < @backingInt(b.group);
            // Pins keep T3's order, by its fractional `pinOrderKey`.
            if (a.group == .pinned and !std.mem.eql(u8, a.pin_key, b.pin_key)) return std.mem.order(u8, a.pin_key, b.pin_key) == .lt;
            // T3's fixed-width UTC timestamps sort chronologically as strings.
            return std.mem.order(u8, a.when, b.when) == .gt;
        }
    }.before);
    const out = try alloc.alloc(Row, entries.items.len);
    for (entries.items, out) |entry, *row| row.* = entry.row;
    return out;
}

/// Reads the snapshot from the local T3 server (or `TX_T3_URL`) and prints
/// the rows as JSON. On failure, prints what went wrong and what to do.
pub fn run(alloc: Allocator, io: std.Io) !void {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const snapshot = read(arena, io) catch |err| {
        const why = failure.explain(err) orelse @errorName(err);
        const message = try std.fmt.allocPrint(arena, "tx: couldn't list T3 threads: {s}\n", .{why});
        std.Io.File.stderr().writeStreamingAll(io, message) catch {};
        return err;
    };
    const listed = try rows(arena, snapshot);
    const json = try std.json.Stringify.valueAlloc(arena, listed, .{});
    try std.Io.File.stdout().writeStreamingAll(io, json);
    try std.Io.File.stdout().writeStreamingAll(io, "\n");
}

fn read(arena: Allocator, io: std.Io) !Value {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(arena, &client, io_mod.getenv("TX_T3_URL") orelse "", io_mod.getenv("TX_T3_TOKEN_FILE") orelse "");
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    var exchange = try rpc.Exchange.open(&client, endpoint, .threads, @as(struct {}, .{}));
    defer exchange.deinit();
    const reply = try exchange.next(arena, .fromSeconds(15)) orelse return error.MissingT3ThreadList;
    if (reply != .events) return error.MissingT3ThreadList;
    for (reply.events) |event| {
        if (!std.mem.eql(u8, string(field(event, "kind")), "snapshot")) continue;
        const snapshot = field(event, "snapshot");
        if (snapshot == .object) return snapshot;
    }
    return error.MissingT3ThreadList;
}

fn available(thread: Value) bool {
    const archived = field(thread, "archived");
    return !(archived == .bool and archived.bool) and field(thread, "archivedAt") == .null and
        field(thread, "deletedAt") == .null and string(field(thread, "id")).len != 0;
}

fn projectById(snapshot: Value, id: []const u8) Value {
    if (id.len == 0) return .null;
    for (array(field(snapshot, "projects"))) |project| {
        if (std.mem.eql(u8, string(field(project, "id")), id)) return project;
    }
    return .null;
}

fn activityTime(thread: Value) []const u8 {
    const updated_at = string(field(thread, "updatedAt"));
    return if (updated_at.len != 0) updated_at else string(field(thread, "createdAt"));
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}
