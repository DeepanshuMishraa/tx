//! Tool messages: reading `tools/list` pages into a caller-owned `Store`,
//! writing `tools/list` and `tools/call` requests, and reading a `tools/call`
//! answer. Readers return slices of the input, like `wire`; only `Store`
//! copies, into memory it owns. `core/catalog.zig` decides when to list,
//! restart, publish, or fail; this file holds the data.

const std = @import("std");
const http_headers = @import("http_headers.zig");
const wire = @import("wire.zig");
const mrtr = @import("mrtr.zig");

/// The longest a list may stay fresh (24 hours, like `rmcp`).
pub const max_ttl_ms: u32 = 24 * 60 * 60 * 1000;

pub const Page = struct {
    /// The raw `tools` array.
    tools: []const u8,
    /// The raw `nextCursor` string, quotes included, sent back as is. Cursors
    /// are opaque, and an empty string is a cursor.
    next_cursor: ?[]const u8,
    /// How long the page stays fresh: `ttlMs`, or 0 when it is absent,
    /// negative, or not an integer, at most `max_ttl_ms`.
    ttl_ms: u32,
};

/// Reads a complete `tools/list` result.
pub fn parsePage(result: []const u8) wire.DecodeError!Page {
    var found: [3]?[]const u8 = undefined;
    try wire.objectFields(result, &.{ "tools", "nextCursor", "ttlMs" }, &found);
    const cursor = found[1];
    if (cursor) |c| if (c[0] != '"' and !std.mem.eql(u8, c, "null")) return error.InvalidResult;
    const ttl = wire.decimal(found[2] orelse "0") orelse 0;
    return .{
        .tools = found[0] orelse return error.InvalidResult,
        .next_cursor = if (cursor) |c| (if (c[0] == '"') c else null) else null,
        .ttl_ms = @intCast(@min(ttl, max_ttl_ms)),
    };
}

pub const Tool = struct {
    name: []const u8,
    /// The tool's definition as the server sent it.
    raw: []const u8,
};

/// Tools in server order, copied into memory the list owns.
pub const List = struct {
    bytes: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,
    /// Finds a tool by name in constant time, so gathering a large list stays
    /// linear: open addressing over `spans`, each slot a tool's index
    /// + 1 (0 is empty), a power of two at least twice the tools.
    slots: std.ArrayList(u32) = .empty,

    const Span = struct { raw_start: u32, raw_len: u32, name_start: u32, name_len: u32 };

    pub fn deinit(list: *List, gpa: std.mem.Allocator) void {
        list.bytes.deinit(gpa);
        list.spans.deinit(gpa);
        list.slots.deinit(gpa);
    }

    pub fn clear(list: *List) void {
        list.bytes.clearRetainingCapacity();
        list.spans.clearRetainingCapacity();
        list.slots.clearRetainingCapacity();
    }

    pub fn len(list: *const List) usize {
        return list.spans.items.len;
    }

    /// A number that changes when the list's tools do, so a reader that worked something out of them knows when to
    /// do it again.
    pub fn fingerprint(list: *const List) u64 {
        return std.hash.Wyhash.hash(list.spans.items.len, list.bytes.items);
    }

    pub fn get(list: *const List, index: usize) Tool {
        const s = list.spans.items[index];
        return .{
            .name = list.bytes.items[s.name_start..][0..s.name_len],
            .raw = list.bytes.items[s.raw_start..][0..s.raw_len],
        };
    }

    pub fn find(list: *const List, name: []const u8) ?Tool {
        const slots = list.slots.items;
        if (slots.len == 0) return null;
        var at = slotFor(name, slots.len);
        while (slots[at] != 0) : (at = (at + 1) & (slots.len - 1)) {
            const tool = list.get(slots[at] - 1);
            if (std.mem.eql(u8, tool.name, name)) return tool;
        }
        return null;
    }

    /// Makes room in `slots` for one more tool, before it is appended, so
    /// running out of memory never leaves a tool unindexed.
    fn reserve(list: *List, gpa: std.mem.Allocator) std.mem.Allocator.Error!void {
        const n = list.len() + 1;
        if (n * 2 <= list.slots.items.len) return;
        const size = std.math.ceilPowerOfTwo(usize, @max(16, n * 2)) catch return error.OutOfMemory;
        try list.slots.resize(gpa, size);
        @memset(list.slots.items, 0);
        for (0..list.len()) |i| list.place(i);
    }

    /// Indexes tool `index`, which `reserve` made room for.
    fn place(list: *List, index: usize) void {
        const slots = list.slots.items;
        var at = slotFor(list.get(index).name, slots.len);
        while (slots[at] != 0) at = (at + 1) & (slots.len - 1);
        slots[at] = @intCast(index + 1);
    }

    fn slotFor(name: []const u8, slots: usize) usize {
        return @as(usize, @truncate(std.hash.Wyhash.hash(0, name))) & (slots - 1);
    }
};

pub const Added = struct {
    added: u32 = 0,
    /// Tools with no `name`, an empty or non-string one, or whose `inputSchema` isn't an object. Such a tool takes no
    /// name, so a later tool of the same name is kept.
    invalid: u32 = 0,
    /// Tools whose `inputSchema` is an object and whose `name` is a string written with an escape. fx does not decode
    /// it: a stored tool's name is a slice of the server's own bytes. Such a tool takes no name either.
    escaped_name: u32 = 0,
    /// Tools the host's reading (`Store.judge`) left out, by the reason it gave. Such a tool takes no name either.
    refused: Dropped = .{},
    /// Tools with a field written twice, `name` included: no copy of it is trusted over the other.
    repeated_field: u32 = 0,
    /// Tools that are no JSON object, or that fx could not read for another reason.
    unreadable: u32 = 0,
    /// Tools named like one kept earlier: the first tool that passes the structure check and the host's reading wins.
    duplicate: u32 = 0,
    /// Over HTTP, tools with an invalid `x-mcp-header`; the first
    /// one is named, for the warning the spec asks for.
    bad_headers: u32 = 0,
    /// Of `bad_headers`, the tools whose check gave up for size: a schema nested or branching past what it handles.
    /// They are over a limit, not wrong.
    header_limit: u32 = 0,
    first_bad: ?struct { name: []const u8, reason: http_headers.Invalid } = null,

    /// What this page left out, by reason.
    pub fn dropped(a: Added) Dropped {
        var d: Dropped = .{};
        d.add(.unnamed, a.invalid);
        d.add(.escaped_name, a.escaped_name);
        d.add(.repeated_field, a.repeated_field);
        d.add(.over_limit, a.header_limit);
        d.add(.unusable, a.unreadable);
        d.add(.repeated_name, a.duplicate);
        d.add(.bad_header, a.bad_headers -| a.header_limit);
        d.merge(a.refused);
        return d;
    }
};

pub const AddError = wire.DecodeError || std.mem.Allocator.Error;

/// Whether the raw JSON value is a string that holds an escape: `plainString` gives null for it, and for a value that is
/// no string at all.
fn isEscapedString(raw: []const u8) bool {
    return raw.len >= 2 and raw[0] == '"' and wire.plainString(raw) == null;
}

/// Why fx leaves one tool out of what a server listed. The set is closed and `words` gives each its fixed words, so
/// nothing the server wrote reaches a screen; the host shows them beside a server's status.
pub const Drop = enum {
    /// No `name`, an empty one or one that is not a string, or an `inputSchema` that is not an object (`Store.addPage`).
    unnamed,
    /// A `name` that is a string written with an escape, in a tool whose `inputSchema` is an object (`Store.addPage`).
    escaped_name,
    /// A field of the tool written twice, `name` included (`Store.addPage`).
    repeated_field,
    /// A name an earlier tool already has: the first one that the engine's structure check and the host's reading both
    /// keep wins (`Store.addPage`).
    repeated_name,
    /// An `x-mcp-header` annotation that is not valid (`Store.addPage`).
    bad_header,
    /// A schema or another field past fx's size or nesting limits.
    over_limit,
    /// A definition fx cannot use for another reason: a field of the wrong type, a schema dialect it doesn't read.
    unusable,

    pub fn words(why: Drop) []const u8 {
        return switch (why) {
            .unnamed => "a name or schema is missing",
            .escaped_name => "a name is written with an escape",
            .repeated_field => "a field is written twice",
            .repeated_name => "a name is used by two tools",
            .bad_header => "an x-mcp-header is not valid",
            .over_limit => "a limit on size or nesting is passed",
            .unusable => "a definition can't be used",
        };
    }
};

/// How many tools of one list fx left out, by reason. A value with no words in it: it copies like a number.
pub const Dropped = struct {
    counts: [drop_reasons]u32 = @splat(0),

    const drop_reasons = std.enums.values(Drop).len;

    pub fn add(d: *Dropped, why: Drop, n: u32) void {
        d.counts[@backingInt(why)] +|= n;
    }

    pub fn merge(d: *Dropped, other: Dropped) void {
        for (&d.counts, other.counts) |*mine, theirs| mine.* +|= theirs;
    }

    pub fn total(d: Dropped) u32 {
        var sum: u32 = 0;
        for (d.counts) |n| sum +|= n;
        return sum;
    }

    /// The reason every left-out tool has; null when none was left out or the reasons differ.
    pub fn single(d: Dropped) ?Drop {
        var found: ?Drop = null;
        for (d.counts, 0..) |n, k| {
            if (n == 0) continue;
            if (found != null) return null;
            found = @fromBackingInt(@intCast(k));
        }
        return found;
    }
};

/// Why fx refused the server's answer to `tools/list`. The set is closed, and `words` gives each its fixed
/// words, so nothing the server wrote reaches a screen: the host shows them beside a server's status.
pub const Refusal = enum {
    /// A JSON-RPC error reply.
    error_reply,
    /// A result that is not `complete`, such as `input_required`.
    not_complete,
    /// A field of the result is written twice, plain or escaped.
    repeated_field,
    /// `tools` is no array.
    tools_not_a_list,
    /// Anything else that is no tool list.
    unreadable,
    /// An HTTP status that no other flow reads (not a sign-in, nor a session's end) and a body with no
    /// JSON-RPC message. `text` puts the status number in the words.
    http_status,
    /// The same, for a status that says the server can't answer now: `temporaryStatus`. The list is refused
    /// like any other, and the words say it is temporary.
    http_unavailable,
    /// A 2xx answer sent with a content type that is not JSON.
    not_json,

    pub fn words(refusal: Refusal) []const u8 {
        return switch (refusal) {
            .error_reply => "the server answered the list with an error",
            .not_complete => "the server's answer was not a finished list",
            .repeated_field => "a field is written twice",
            .tools_not_a_list => "\"tools\" is not a list",
            .unreadable => "the answer is not a readable tool list",
            .http_status, .http_unavailable => "the server answered the list with an HTTP error",
            .not_json => "the list is not valid JSON",
        };
    }

    /// The words of a refusal, with the status number for the HTTP ones (a number fx read, never server text).
    /// They fit `text_max` bytes.
    pub fn text(refusal: Refusal, status: u16, buf: *[text_max]u8) []const u8 {
        if (status == 0) return refusal.words();
        const temporary: []const u8 = switch (refusal) {
            .http_status => "",
            .http_unavailable => ", which is temporary",
            else => return refusal.words(),
        };
        return std.mem.print(buf, "the server answered the list with HTTP {d}{s}", .{ status, temporary }) catch refusal.words();
    }

    /// The refusal for an HTTP answer to `tools/list` that no other flow reads, by its status.
    pub fn ofStatus(status: u16) Refusal {
        return if (temporaryStatus(status)) .http_unavailable else .http_status;
    }
};

/// The HTTP statuses that say the server can't answer now but may later: 429 (too many requests) and 503
/// (unavailable). `fx mcp show` names each in the words it has for them (`verbs.zig`).
pub const temporary_statuses = [_]u16{ 429, 503 };

fn temporaryStatus(status: u16) bool {
    return std.mem.findScalar(u16, &temporary_statuses, status) != null;
}

/// The most bytes `Refusal.text` writes.
pub const text_max = 64;

/// The refusal for a page that `parsePage` or `Store.addPage` could not read.
pub fn refusalOf(err: wire.DecodeError) Refusal {
    return switch (err) {
        error.DuplicateField => .repeated_field,
        error.NotAnArray => .tools_not_a_list,
        else => .unreadable,
    };
}

/// The host's reading of a tool that passed the structure check, so that a name is taken only by a tool the host keeps.
/// `refuses` gives the reason to leave the tool object `raw` out, or null to keep it; the host decides, and the
/// engine only asks. It is called from the thread that steps the server.
pub const Judge = struct {
    context: *const anyopaque,
    refuses: *const fn (context: *const anyopaque, raw: []const u8) std.mem.Allocator.Error!?Drop,
};

/// The tool list of one server: the current list, the one being gathered by
/// a running listing, and the cursor for its next page. The effects of
/// `core/catalog.zig` say which method to call.
pub const Store = struct {
    current: List = .{},
    gathering: List = .{},
    cursor: std.ArrayList(u8) = .empty,
    has_cursor: bool = false,
    /// Streamable HTTP: drop tools whose `x-mcp-header` annotations are
    /// invalid. Other transports may ignore them.
    check_headers: bool = false,
    /// The host's reading of each tool the structure check keeps. With none, every such tool is kept.
    judge: ?Judge = null,

    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        store.current.deinit(gpa);
        store.gathering.deinit(gpa);
        store.cursor.deinit(gpa);
    }

    /// Adds a page's tools to the list being gathered and keeps its cursor.
    /// Each malformed tool is skipped and counted, so one bad definition
    /// doesn't hide the others. A tool takes its name only after the structure check and the host's reading keep it, so
    /// a later tool of that name is kept when an earlier one was left out. On error, the caller fails the listing,
    /// which discards the partial list.
    pub fn addPage(store: *Store, gpa: std.mem.Allocator, page: Page) AddError!Added {
        var added: Added = .{};
        var elements: wire.Elements = undefined;
        try elements.init(page.tools);
        while (try elements.next()) |raw| {
            var found: [2]?[]const u8 = undefined;
            wire.objectFields(raw, &.{ "name", "inputSchema" }, &found) catch |err| {
                switch (err) {
                    error.DuplicateField => added.repeated_field += 1,
                    else => added.unreadable += 1,
                }
                continue;
            };
            const name_raw = found[0] orelse "";
            const name = wire.plainString(name_raw) orelse "";
            const schema = found[1] orelse "";
            if (schema.len == 0 or schema[0] != '{') {
                added.invalid += 1;
                continue;
            }
            if (name.len == 0) {
                if (isEscapedString(name_raw)) added.escaped_name += 1 else added.invalid += 1;
                continue;
            }
            if (store.judge) |judge| if (try judge.refuses(judge.context, raw)) |why| {
                added.refused.add(why, 1);
                continue;
            };
            if (store.gathering.find(name) != null) {
                added.duplicate += 1;
                continue;
            }
            if (store.check_headers) {
                var annotations: [http_headers.max_annotations]http_headers.Annotation = undefined;
                if (http_headers.annotations(schema, &annotations)) |_| {} else |reason| {
                    added.bad_headers += 1;
                    if (reason == error.TooMany or reason == error.Malformed) added.header_limit += 1;
                    if (added.first_bad == null) added.first_bad = .{ .name = name, .reason = reason };
                    continue;
                }
            }
            const list = &store.gathering;
            const start = list.bytes.items.len;
            if (start + raw.len > std.math.maxInt(u32)) return error.OutOfMemory;
            try list.reserve(gpa);
            try list.spans.ensureUnusedCapacity(gpa, 1);
            try list.bytes.appendSlice(gpa, raw);
            const name_offset = @intFromPtr(name.ptr) - @intFromPtr(raw.ptr);
            list.spans.appendAssumeCapacity(.{
                .raw_start = @intCast(start),
                .raw_len = @intCast(raw.len),
                .name_start = @intCast(start + name_offset),
                .name_len = @intCast(name.len),
            });
            list.place(list.len() - 1);
            added.added += 1;
        }
        store.cursor.clearRetainingCapacity();
        store.has_cursor = page.next_cursor != null;
        if (page.next_cursor) |c| try store.cursor.appendSlice(gpa, c);
        return added;
    }

    /// The cursor for the next page, raw.
    pub fn nextCursor(store: *const Store) ?[]const u8 {
        return if (store.has_cursor) store.cursor.items else null;
    }

    /// Drops the pages gathered so far.
    pub fn discard(store: *Store) void {
        store.gathering.clear();
        store.has_cursor = false;
    }

    /// The gathered list becomes the current one.
    pub fn publish(store: *Store) void {
        std.mem.swap(List, &store.current, &store.gathering);
        store.discard();
    }
};

/// A `tools/list` request; `cursor` is a raw cursor from `Store.nextCursor`.
pub fn writeList(out: *std.Io.Writer, id: wire.RequestId, meta: wire.Meta, cursor: ?[]const u8) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "tools/list", meta);
    if (cursor) |c| {
        try w.field("cursor");
        try w.raw(c);
    }
    try w.end();
}

/// A `tools/call` request. `arguments` is a raw JSON object, `{}` when null.
/// A retry of an input_required round adds its answers and state.
pub fn writeCall(out: *std.Io.Writer, id: wire.RequestId, meta: wire.Meta, name: []const u8, arguments: ?[]const u8, retry: mrtr.Retry) wire.EncodeError!void {
    var w: wire.Writer = try .request(out, id, "tools/call", meta);
    try w.field("name");
    try w.string(name);
    try w.field("arguments");
    try w.raw(arguments orelse "{}");
    try mrtr.writeRetry(&w, retry);
    try w.end();
}

pub const Call = union(enum) {
    /// A tool result. One with `is_error` goes to the model too.
    /// `structured` is passed on unvalidated.
    result: struct { content: []const u8, structured: ?[]const u8, is_error: bool },
    /// More input is needed: the raw result. Never cached.
    input_required: []const u8,
    /// A protocol error.
    failure: wire.Failure,
    /// A result that isn't a tool result.
    invalid,
};

/// Reads the answer to a `tools/call` request.
pub fn classifyCall(body: @FieldType(wire.Response, "body")) Call {
    switch (body) {
        .failure => |failure| return .{ .failure = failure },
        .result => |result| {
            switch (result.kind) {
                .input_required => return .{ .input_required = result.raw },
                .unrecognized => return .invalid,
                .complete => {},
            }
            var found: [3]?[]const u8 = undefined;
            wire.objectFields(result.raw, &.{ "content", "structuredContent", "isError" }, &found) catch return .invalid;
            const content = found[0] orelse return .invalid;
            const is_error = found[2] orelse "false";
            if (content[0] != '[') return .invalid;
            if (!std.mem.eql(u8, is_error, "true") and !std.mem.eql(u8, is_error, "false")) return .invalid;
            return .{ .result = .{ .content = content, .structured = found[1], .is_error = is_error[0] == 't' } };
        },
    }
}

/// An answer saying the tool or its arguments are unknown suggests the list
/// changed, so the list goes stale.
pub fn suggestsChangedList(call: Call) bool {
    return call == .failure and (call.failure.code == wire.code.method_not_found or call.failure.code == wire.code.invalid_params);
}
