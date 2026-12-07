const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const result_store = @import("../session/result_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const compactor = @import("../compactor/compactor.zig");
const json_depth = @import("../shared/json_depth.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_args = @import("tool_args.zig");
const tool_dispatch = @import("tool_dispatch.zig");
const tool_presentation = @import("tool_presentation.zig");
const toolbox = @import("toolbox.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

/// Longest search text a row repeats, after terminal-safe encoding.
const max_query_label_bytes = 60;

/// Room for a handle that a `request` written as JSON text spells with
/// escapes, which `presentation` decodes on the stack. A handle written with
/// escapes that decodes to more keeps the tool's default label. No handle comes
/// near it: a replay handle is at most 128 bytes and a record ID is a letter
/// and a number. A handle without escapes is read in the text, whatever its
/// length.
pub const max_escaped_handle_bytes = 1024;

/// A handle as `validate` resolves it: without surrounding whitespace, plus
/// the `.txt` a stored result or image handle may omit.
const HandleNormalization = struct {
    trimmed: []const u8,
    suffix: []const u8,
};

pub fn classifyHandleNormalization(handle: []const u8) HandleNormalization {
    const trimmed = std.mem.trim(u8, handle, " \t\r\n");
    const suffix = if ((std.mem.startsWith(u8, trimmed, "result-") or result_store.isImageHandle(trimmed)) and
        std.mem.findScalar(u8, trimmed, '.') == null)
        ".txt"
    else
        "";
    return .{ .trimmed = trimmed, .suffix = suffix };
}

/// What a call asks for, read the way the tool's `decode` and `validate` read it,
/// so its row can say what the agent is reading.
const RequestView = struct {
    kind: Kind,
    /// The handle without surrounding whitespace. Empty for a history search.
    handle: []const u8 = "",
    query: []const u8 = "",

    const Kind = enum { range, query, images, record, history_search };
};

fn requestView(alloc: Allocator, args: std.json.ObjectMap) Allocator.Error!?RequestView {
    const object = (try tool_args.unwrapRequest(alloc, args)) orelse return null;
    if (object.get("search") != null) return .{ .kind = .history_search };
    const handle = switch (object.get("handle") orelse return null) {
        .string => |value| std.mem.trim(u8, value, " \t\r\n"),
        else => return null,
    };
    if (handle.len == 0) return null;
    const query = if (object.get("query")) |value| (if (value == .string) value.string else "") else "";
    const kind = handleKind(handle, query.len > 0);
    return .{ .kind = kind, .handle = handle, .query = if (kind == .query) query else "" };
}

/// What a call with this handle asks for: a saved record, saved images, a
/// search of the output, or a range of it. `has_query` is whether `query` is a
/// string that is not empty.
fn handleKind(handle: []const u8, has_query: bool) RequestView.Kind {
    var record_buffer: compactor.RecordFileBuffer = undefined;
    if (compactor.recordFile(&record_buffer, handle) != null) return .record;
    if (result_store.isImageHandle(handle)) return .images;
    return if (has_query) .query else .range;
}

/// What the row needs from a request: its kind and handle, without any text
/// that a label repeats.
const PresentedRequest = struct {
    kind: RequestView.Kind,
    handle: []const u8,
};

/// The fields of a request written as JSON text that choose its row's label.
const TextFields = struct {
    /// `search` is there, whatever its value.
    search: bool = false,
    /// `handle` is there: a string that decodes to no more than the buffer
    /// holds is in `handle`, anything else leaves it null.
    has_handle: bool = false,
    handle: ?[]const u8 = null,
    /// `query` is there: `query_text` is whether it is a string that is not
    /// empty.
    has_query: bool = false,
    query_text: bool = false,
};

/// The request `request_text` holds, read the way `tool_args.unwrapRequest`
/// and `requestView` read it, but in place, so the row's label does not depend
/// on how long the text is. The hook has no allocator, and the stack buffer
/// that once held a parse of the text (4096 bytes, which a parse of a two-field
/// request outgrew at about 2.2 KB) gave a long text the default label.
///
/// - Nothing is allocated. The scan reads `search`, `handle` and `query` at the
///   top of the text and skips every other value with `std.json.Scanner`.
/// - Its work is linear in the text and its memory is fixed: the scanner's
///   nesting list and, for a handle written with escapes, `handle_buffer`. A
///   handle without escapes is a slice of the text. One written with escapes
///   that decodes to more than `max_escaped_handle_bytes` keeps the default
///   label.
/// - Text that nests deeper than tool input may (`json_depth.max_depth`, 64
///   levels, checked first), is not valid JSON, has anything after its object,
///   or is not an object names nothing.
/// - A parse refuses a text that repeats a field, at any depth, because
///   `std.json` fails on a duplicate by default. The scan sees a repeat of a
///   field it reads, and the text then names nothing. It does not see a repeat
///   of another field, since that takes memory in proportion to the number of
///   fields. Such a text gets the label of what it reads, though decode refuses
///   the call.
///
/// The result may point into `handle_buffer`.
fn scanRequestText(request_text: []const u8, handle_buffer: *[max_escaped_handle_bytes]u8) ?PresentedRequest {
    if (json_depth.exceeds(request_text)) return null;
    // The scanner's allocator holds one bit for each level of nesting: 8 bytes
    // for 64 levels, in a list that grows by one cache line (128 bytes on the
    // targets fx builds for) past what it needs. If a target needed more, the
    // scan would find no label, and the 64-level test would fail.
    var nesting: [512]u8 = undefined;
    var nesting_allocator = std.heap.FixedBufferAllocator.init(&nesting);
    var scanner = std.json.Scanner.initCompleteInput(nesting_allocator.allocator(), request_text);
    defer scanner.deinit();
    const fields = scanFields(&scanner, handle_buffer) catch return null;
    if (fields.search) return .{ .kind = .history_search, .handle = "" };
    const handle = std.mem.trim(u8, fields.handle orelse return null, " \t\r\n");
    if (handle.len == 0) return null;
    return .{ .kind = handleKind(handle, fields.query_text), .handle = handle };
}

/// The longest name of a field the row reads.
const longest_field_name = "handle".len;

/// The fields the row reads in the object the scanner is at the start of, read
/// to the end of the text. Any error means the text names nothing, including
/// `error.DuplicateField` for a repeat of a field it reads.
fn scanFields(scanner: *std.json.Scanner, handle_buffer: []u8) !TextFields {
    switch (try scanner.next()) {
        .object_begin => {},
        else => return error.NotObject,
    }
    var fields: TextFields = .{};
    while (true) {
        switch (try scanner.peekNextTokenType()) {
            .object_end => {
                _ = try scanner.next();
                break;
            },
            .string => {},
            else => return error.SyntaxError,
        }
        var name_buffer: [longest_field_name]u8 = undefined;
        const name = try readString(scanner, &name_buffer) orelse "";
        // A field that repeats makes a parse of the text fail, so the text
        // names nothing.
        if (std.mem.eql(u8, name, "search")) {
            if (fields.search) return error.DuplicateField;
            fields.search = true;
            try scanner.skipValue();
        } else if (std.mem.eql(u8, name, "handle")) {
            if (fields.has_handle) return error.DuplicateField;
            fields.has_handle = true;
            fields.handle = switch (try scanner.peekNextTokenType()) {
                .string => try readString(scanner, handle_buffer),
                else => blk: {
                    try scanner.skipValue();
                    break :blk null;
                },
            };
        } else if (std.mem.eql(u8, name, "query")) {
            if (fields.has_query) return error.DuplicateField;
            fields.has_query = true;
            fields.query_text = switch (try scanner.peekNextTokenType()) {
                .string => try stringIsNotEmpty(scanner),
                else => blk: {
                    try scanner.skipValue();
                    break :blk false;
                },
            };
        } else {
            try scanner.skipValue();
        }
    }
    // A parse of the text ends where its object ends.
    switch (try scanner.next()) {
        .end_of_document => {},
        else => return error.SyntaxError,
    }
    return fields;
}

/// The string at the scanner: its text when it has no escape, else its decoded
/// bytes in `buffer`. Null when it decodes to more than `buffer` holds. The
/// string's tokens are as `std.json.Token` describes: any number of partial
/// pieces, then the last piece as `.string`.
fn readString(scanner: *std.json.Scanner, buffer: []u8) !?[]const u8 {
    var len: usize = 0;
    var fits = true;
    var escaped = false;
    while (true) switch (try scanner.next()) {
        .string => |last| {
            if (!escaped) return last;
            appendPiece(buffer, &len, &fits, last);
            return if (fits) buffer[0..len] else null;
        },
        .partial_string => |text| {
            escaped = true;
            appendPiece(buffer, &len, &fits, text);
        },
        inline .partial_string_escaped_1,
        .partial_string_escaped_2,
        .partial_string_escaped_3,
        .partial_string_escaped_4,
        => |bytes| {
            escaped = true;
            appendPiece(buffer, &len, &fits, &bytes);
        },
        else => return error.SyntaxError,
    };
}

fn appendPiece(buffer: []u8, len: *usize, fits: *bool, piece: []const u8) void {
    if (!fits.* or piece.len > buffer.len - len.*) {
        fits.* = false;
        return;
    }
    @memcpy(buffer[len.*..][0..piece.len], piece);
    len.* += piece.len;
}

/// Whether the string at the scanner has any byte, which is so for any string
/// with an escape in it.
fn stringIsNotEmpty(scanner: *std.json.Scanner) !bool {
    var escaped = false;
    while (true) switch (try scanner.next()) {
        .string => |last| return escaped or last.len > 0,
        .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => escaped = true,
        else => return error.SyntaxError,
    };
}

/// The request a call's `request` wrapper or its own arguments hold, read
/// without allocating. Text the model wrote as JSON is scanned in place.
fn presentedRequest(args: std.json.ObjectMap, handle_buffer: *[max_escaped_handle_bytes]u8) ?PresentedRequest {
    if (args.get("request")) |request| {
        if (request == .string) return scanRequestText(request.string, handle_buffer);
    }
    // An object, or the arguments themselves: nothing is read from text, so
    // nothing is allocated.
    var no_memory: [0]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&no_memory);
    const view = (requestView(fixed.allocator(), args) catch return null) orelse return null;
    return .{ .kind = view.kind, .handle = view.handle };
}

/// Parses `arguments_json` in the presentation scratch. Each caller copies out
/// what it returns, so the parse tree does not stay in the caller's allocator.
fn parseArguments(arguments_json: []const u8) Allocator.Error!?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, arguments_json, .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    if (parsed.value != .object) {
        parsed.deinit();
        return null;
    }
    return parsed;
}

fn outputNoun(handle: []const u8, command: []const u8, other: []const u8) []const u8 {
    return if (command_replay_store.isReplayHandle(handle)) command else other;
}

/// The word a row puts before "output" for an output whose source no call
/// names: "command" for a command's saved output, "saved" for any other.
pub fn savedOutputNoun(handle: []const u8) []const u8 {
    return outputNoun(handle, "command", "saved");
}

/// A saved record a call opens: what it is, and its ID in upper case, such as
/// "T5". `requestView` admits only a record ID: one letter, then digits.
pub const OpenedRecordId = struct {
    kind: Kind,
    id: []u8,

    pub const Kind = enum { turn, tool_call, compaction };
};

fn recordKind(letter: u8) OpenedRecordId.Kind {
    return switch (std.ascii.toUpper(letter)) {
        'M' => .turn,
        'T' => .tool_call,
        else => .compaction,
    };
}

fn recordNoun(kind: OpenedRecordId.Kind) []const u8 {
    return switch (kind) {
        .turn => "turn",
        .tool_call => "tool call",
        .compaction => "compaction",
    };
}

/// A saved record by its kind and ID, such as "tool call T5". The caller
/// owns the result.
fn recordName(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    return fmt_rt.allocPrint(alloc, "{s} {c}{s}", .{ recordNoun(recordKind(handle[0])), std.ascii.toUpper(handle[0]), handle[1..] });
}

/// `query` as a row repeats it: terminal-safe, cut short past
/// `max_query_label_bytes`, and in double quotes. The caller owns the result.
fn quotedQuery(alloc: Allocator, query: []const u8) Allocator.Error![]u8 {
    var encoded = try text_utils.encodeTerminalSafe(alloc, query, max_query_label_bytes);
    defer encoded.deinit(alloc);
    return fmt_rt.allocPrint(alloc, "\"{s}\"", .{encoded.bytes});
}

/// `handle` as `validate` opens it. The caller owns the result.
fn restoredHandle(alloc: Allocator, handle: []const u8) Allocator.Error![]u8 {
    const normalization = classifyHandleNormalization(handle);
    return std.mem.concat(alloc, u8, &.{ normalization.trimmed, normalization.suffix });
}

fn readPresentation(
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_default: []const u8,
) tool_dispatch.CallPresentation {
    return .{
        .activity_kind = .read,
        .action_label = action_label,
        .completed_action_label = completed_action_label,
        .label_arg_kind = .none,
        .label_arg_default = label_arg_default,
    };
}

/// Labels a call by what it reads instead of one shared "tool result" label.
/// The resolved row text from `displayTarget` replaces the default object.
pub fn presentation(args: std.json.ObjectMap) ?tool_dispatch.CallPresentation {
    // The hook passes no allocator, and every label below is static text, so
    // a request written as JSON text is scanned in place.
    var handle_buffer: [max_escaped_handle_bytes]u8 = undefined;
    const request = presentedRequest(args, &handle_buffer) orelse return null;
    return switch (request.kind) {
        .range => readPresentation("Reading", "Read", outputNoun(request.handle, "more command output", "more output")),
        .query => readPresentation("Searching", "Searched", outputNoun(request.handle, "command output", "saved output")),
        .images => readPresentation("Reloading", "Reloaded", "saved images"),
        .record => readPresentation("Opening", "Opened", "earlier conversation"),
        .history_search => readPresentation("Searching", "Searched", "earlier conversation"),
    };
}

/// The saved output a call reads, with the suffix `validate` restores, or null
/// for a history search, a saved record, or arguments `decode` rejects. The
/// caller owns the returned handle.
pub fn requestedHandle(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    switch (view.kind) {
        .record, .history_search => return null,
        .range, .query, .images => {},
    }
    return try restoredHandle(alloc, view.handle);
}

/// The saved output a call reads more of, by a byte range or from its start,
/// with the suffix `validate` restores. Null for a search of an output or of
/// the conversation, a saved record, saved images, or arguments `decode`
/// rejects. The caller owns the returned handle.
pub fn rangeReadHandle(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .range) return null;
    return try restoredHandle(alloc, view.handle);
}

/// A search of a saved output, as a row names it: the output's handle, with
/// the suffix `validate` restores, and the text it looks for, as the row
/// repeats it. Free it with `deinit`.
pub const OutputSearch = struct {
    handle: []u8,
    quoted_query: []u8,

    pub fn deinit(self: OutputSearch, alloc: Allocator) void {
        alloc.free(self.handle);
        alloc.free(self.quoted_query);
    }
};

/// What a search of a saved output looks for. Null for any other request and
/// for arguments `decode` rejects.
pub fn outputSearch(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?OutputSearch {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .query) return null;
    const handle = try restoredHandle(alloc, view.handle);
    errdefer alloc.free(handle);
    return .{ .handle = handle, .quoted_query = try quotedQuery(alloc, view.query) };
}

/// The saved record a call opens, by ID, by a search of it, or by a later
/// page. Null for any other request and for arguments `decode` rejects. The
/// caller owns `id`.
pub fn openedRecordId(alloc: Allocator, arguments_json: []const u8) Allocator.Error!?OpenedRecordId {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    if (view.kind != .record) return null;
    return .{ .kind = recordKind(view.handle[0]), .id = try std.ascii.allocUpperString(alloc, view.handle) };
}

/// The row text for what a call reads: the output of the earlier call that
/// `source` names, the text it searches for, or the saved record it opens.
/// Returns null when the default object from `presentation` already says it.
/// `source` must be terminal-safe. The caller owns the returned text.
pub fn displayTarget(
    alloc: Allocator,
    arguments_json: []const u8,
    source: ?[]const u8,
) Allocator.Error!?[]u8 {
    var parsed = (try parseArguments(arguments_json)) orelse return null;
    defer parsed.deinit();
    const view = (try requestView(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    switch (view.kind) {
        .range => {
            const name = source orelse return null;
            return try fmt_rt.allocPrint(alloc, "more output from {s}", .{name});
        },
        .query => {
            const query = try quotedQuery(alloc, view.query);
            defer alloc.free(query);
            return try fmt_rt.allocPrint(alloc, "{s} output for {s}", .{ source orelse savedOutputNoun(view.handle), query });
        },
        .record => {
            const name = try recordName(alloc, view.handle);
            defer alloc.free(name);
            return try fmt_rt.allocPrint(alloc, "earlier {s}", .{name});
        },
        .images, .history_search => return null,
    }
}

/// The argument that names a saved call of each tool a reopened record's row
/// can name, and what the call did (D105).
const NamingArgument = struct { tool: []const u8, kind: types.OpenedRecord.Kind, field: []const u8 };

const naming_arguments = [_]NamingArgument{
    .{ .tool = "read_file", .kind = .read, .field = "path" },
    .{ .tool = "grep_files", .kind = .search, .field = "pattern" },
    .{ .tool = "glob_files", .kind = .search, .field = "pattern" },
    .{ .tool = "shell", .kind = .run, .field = "command" },
    .{ .tool = "web_fetch", .kind = .fetch, .field = "url" },
    .{ .tool = "edit_file", .kind = .edit, .field = "path" },
    .{ .tool = "write_file", .kind = .write, .field = "path" },
};

/// What the saved call at the start of a record did, by the one argument
/// that names it: the path a read, edit, or write named, the pattern or query
/// a search looked for, the command a run ran, the URL a fetch read, or the
/// MCP tool a call used, also through `toolbox`. Null for a turn or an
/// earlier compaction, a call that names none of these or names one longer
/// than `OpenedRecord.max_target_bytes`, and a head that ends before the
/// call's arguments do. The target lives in `arena`.
pub fn openedRecord(arena: Allocator, head: []const u8) Allocator.Error!?types.OpenedRecord {
    const call = compactor.recordedToolCall(head) orelse return null;
    // The parse and the unwrapped request stay in the scratch; only the target is copied into `arena`.
    var parsed = (try parseArguments(call.arguments)) orelse return null;
    defer parsed.deinit();
    const args = (try tool_args.unwrapRequest(parsed.arena.allocator(), parsed.value.object)) orelse return null;
    const record = namedCall(call.tool, args) orelse return null;
    return .{ .kind = record.kind, .target = try arena.dupe(u8, record.target) };
}

fn namedCall(tool: []const u8, args: std.json.ObjectMap) ?types.OpenedRecord {
    if (types.isMcpToolName(tool)) return withTarget(.mcp, tool);
    if (toolbox.isCall(tool)) {
        const run = tool_args.optionalStringArg(args, "run") orelse return null;
        if (types.isMcpToolName(run)) return withTarget(.mcp, run);
        // A built-in tool the toolbox ran is named as a direct call of it.
        const inner = args.get("arguments") orelse return null;
        if (inner != .object or toolbox.isCall(run)) return null;
        return namedCall(run, inner.object);
    }
    const naming = namingArgument(tool) orelse return null;
    return withTarget(naming.kind, tool_args.optionalStringArg(args, naming.field) orelse return null);
}

/// The argument that names a saved call of `tool`. A web search, fx's own or
/// a provider's, such as AI Gateway's `exa_search`, is named by its query, as
/// the search's own row is (`tool_presentation.isWebSearchName`).
fn namingArgument(tool: []const u8) ?NamingArgument {
    if (tool_presentation.isWebSearchName(tool)) return .{ .tool = tool, .kind = .search, .field = "query" };
    for (naming_arguments) |naming| if (std.mem.eql(u8, tool, naming.tool)) return naming;
    return null;
}

fn withTarget(kind: types.OpenedRecord.Kind, raw: []const u8) ?types.OpenedRecord {
    const target = std.mem.trim(u8, raw, " \t\r\n");
    if (!types.OpenedRecord.validTarget(target)) return null;
    return .{ .kind = kind, .target = target };
}
