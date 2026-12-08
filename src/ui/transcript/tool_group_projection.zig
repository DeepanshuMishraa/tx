const std = @import("std");
const build_checkpoint = @import("../render_engine/build_checkpoint.zig");
const transcript_blocks = @import("../render_engine/transcript_blocks.zig");
const types = @import("../../core/shared/types.zig");
const display_width = @import("../../core/shared/display_width.zig");
const mem_utils = @import("../../core/shared/mem_utils.zig");
const shared_theme = @import("../../core/shared/theme.zig");
const sort_utils = @import("../../core/shared/sort_utils.zig");
const ui_render = @import("../render.zig");
const code_highlight = @import("../../core/agent/presentation/code_highlight.zig");
const code_highlight_languages = @import("../../core/agent/presentation/code_highlight_languages.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const url_reader = @import("../../core/shared/url_reader.zig");
const json_decode = @import("../../core/shared/json_decode.zig");
const json_depth = @import("../../core/shared/json_depth.zig");
const command_lex = @import("../../core/shell_command/command_lex.zig");
const tooling_presentation = @import("../../core/tooling/tool_presentation.zig");
const toolbox = @import("../../core/tooling/toolbox.zig");
const tool_result_errors = @import("../../core/tooling/tool_result_errors.zig");
const subagent_domain = @import("../../core/subagent/domain.zig");
const command_replay_store = @import("../../core/session/command_replay_store.zig");
const read_tool_result_presentation = @import("../../core/tooling/read_tool_result_presentation.zig");
const mcp_tool_names = @import("../../core/mcp/tool_names.zig");
const skill_invocation = @import("../../core/skills/skill_invocation.zig");
const session_adapter = @import("../../core/session/session_adapter.zig");

const TranscriptEntry = transcript_blocks.TranscriptEntry;
const ToolDetailRecord = transcript_blocks.ToolDetailRecord;
const cancellation_follow_up = " · What can fx do differently?";
const cancelled_label = "Cancelled";

// The small helpers marked `noinline` below are called from many places in
// the rows and headers. LLVM would copy each into every caller, and those
// copies cost more code than the calls do.

pub const Projection = struct {
    entry_actions: std.ArrayList(transcript_blocks.EntryRenderAction) = .empty,
    owned_overrides: std.ArrayList(OwnedOverride) = .empty,

    pub fn deinit(self: *Projection, alloc: std.mem.Allocator) void {
        for (self.owned_overrides.items) |owned| {
            alloc.free(owned.bytes);
            alloc.free(owned.line_provenance);
        }
        self.owned_overrides.deinit(alloc);
        self.entry_actions.deinit(alloc);
        self.* = undefined;
    }

    fn setOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        entry_index: usize,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        errdefer alloc.free(bytes);
        try self.owned_overrides.append(alloc, .{
            .entry_index = entry_index,
            .bytes = bytes,
        });
        self.entry_actions.items[entry_index] = .{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } };
    }

    fn setOwnedGroup(self: *Projection, alloc: std.mem.Allocator, index: usize, group: GroupBlock) !void {
        errdefer alloc.free(group.lines);
        try self.setOwnedOverride(alloc, index, .tool_status, group.bytes);
        self.owned_overrides.items[self.owned_overrides.items.len - 1].line_provenance = group.lines;
        self.entry_actions.items[index].override.line_provenance = group.lines;
    }

    fn appendOwnedOverride(
        self: *Projection,
        alloc: std.mem.Allocator,
        kind: transcript_blocks.TranscriptBlockKind,
        bytes: []u8,
    ) !void {
        const entry_index = self.entry_actions.items.len;
        errdefer alloc.free(bytes);
        try self.entry_actions.ensureUnusedCapacity(alloc, 1);
        try self.owned_overrides.append(alloc, .{
            .entry_index = entry_index,
            .bytes = bytes,
        });
        self.entry_actions.appendAssumeCapacity(.{ .override = .{
            .kind = kind,
            .bytes = bytes,
        } });
    }
};

const OwnedOverride = struct {
    entry_index: usize,
    bytes: []u8,
    line_provenance: []const transcript_blocks.LineProvenance = &.{},
};

pub const SummaryStyle = struct {
    marker_style: []const u8 = "",
    text_style: []const u8 = "",
    reset_style: []const u8 = "",
    /// A failed call's ✗ and the words that say it failed.
    failure_style: []const u8 = "",
    /// Colors each row's marker by its kind of call (`ui_render.toolKindStyle`).
    kind_colors: bool = false,
};

/// The marker color of `row`, or "" when the style colors no kinds.
fn rowKindStyle(row: *const StoryRow, style: SummaryStyle) []const u8 {
    if (!style.kind_colors) return "";
    const record = row.detail orelse return "";
    return ui_render.toolKindStyle(record.activity_kind, storyCallFailed(row.detail));
}

/// `glyph` in the row's kind color, then the text style again; "<glyph> " as
/// is when the row has no color.
fn kindLead(scratch: std.mem.Allocator, row: *const StoryRow, glyph: []const u8, style: SummaryStyle) ![]const u8 {
    const color = rowKindStyle(row, style);
    if (color.len == 0) return std.mem.concat(scratch, u8, &.{ glyph, " " });
    return std.mem.concat(scratch, u8, &.{ color, glyph, style.reset_style, style.text_style, " " });
}

const BuildStats = struct {
    detail_lookups: usize = 0,
};

const ProjectionMode = enum { compact, expanded };

const category_labels = [_][]const u8{
    "read",
    "list",
    "write",
    "edit",
    "open",
    "command",
    "subagent call",
    "browser",
    "MCP call",
};
const command_category_index = 5;
const subagent_category_index = 6;
const mcp_category_index = 8;

const Summary = struct {
    total: usize = 0,
    categories: [category_labels.len]usize = @splat(0),
    failed: usize = 0,
    timed_out: usize = 0,
    denied: usize = 0,
    cancelled: usize = 0,
    completion_unreported: usize = 0,
    not_executed: usize = 0,
};

const PresentationGroup = struct {
    anchor_index: usize,
    /// How many entries that break a group (`breaksPresentationGroup`) come
    /// before the group's first row.
    breaks_before: usize = 0,
    status_indices: std.ArrayList(usize) = .empty,
    summary: Summary = .{},

    fn deinit(self: *PresentationGroup, alloc: std.mem.Allocator) void {
        self.status_indices.deinit(alloc);
        self.* = undefined;
    }
};

fn categoryIndex(kind: types.ToolActivityKind) ?usize {
    return switch (kind) {
        .read => 0,
        .list => 1,
        .write => 2,
        .edit => 3,
        .open => 4,
        .command => command_category_index,
        .subagent => subagent_category_index,
        .ask => null,
        .mcp => mcp_category_index,
    };
}

noinline fn detailForEntry(
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    entry_id: u32,
    stats: ?*BuildStats,
) ?*const ToolDetailRecord {
    if (stats) |value| value.detail_lookups += 1;
    const index = detail_indices.get(entry_id) orelse return null;
    return &details[index];
}

fn toolStatusEntryId(entry: TranscriptEntry) ?u32 {
    return switch (entry) {
        .raw_bytes => |raw| if (raw.class == .tool_status) raw.id else null,
        else => null,
    };
}

fn skipSgrSequence(text: []const u8, index: *usize) bool {
    if (index.* + 2 > text.len or text[index.*] != 0x1b or text[index.* + 1] != '[') {
        return false;
    }
    var end = index.* + 2;
    while (end < text.len and (text[end] < 0x40 or text[end] > 0x7e)) : (end += 1) {}
    if (end == text.len or text[end] != 'm') return false;
    index.* = end + 1;
    return true;
}

fn rawStatusNamesAskTool(text: []const u8) bool {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const label = "● ask_user_question";
    if (!std.mem.startsWith(u8, text[index..], label)) return false;
    index += label.len;
    while (skipSgrSequence(text, &index)) {}
    return std.mem.eql(u8, text[index..], "") or
        std.mem.eql(u8, text[index..], "\n") or
        std.mem.eql(u8, text[index..], "\r\n");
}

fn statusNamesAsk(entry: TranscriptEntry, detail: ?*const ToolDetailRecord) bool {
    if (detail) |record| {
        return record.activity_kind == .ask or
            std.mem.eql(u8, record.tool_name, "ask_user_question");
    }
    return switch (entry) {
        .raw_bytes => |raw| rawStatusNamesAskTool(raw.bytes),
        else => false,
    };
}

/// A question that fx stopped before the person answered it, by a crash or
/// a closed window, as a resume shows it: "● Couldn't ask you · fx stopped",
/// where core's row says only "Failed". Null for any other question's row.
/// The caller owns the result.
fn stoppedQuestionRow(alloc: std.mem.Allocator, detail: ?*const ToolDetailRecord, entry_id: u32, cols: u16, style: SummaryStyle) !?GroupBlock {
    const record = detail orelse return null;
    if (record.outcome != .failed) return null;
    if (!record.stopped_question) {
        if (!std.mem.eql(u8, record.result orelse return null, session_adapter.unfinished_tool_output)) return null;
    }
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const row = try std.mem.concat(scratch, u8, &.{
        "● ",
        try inFailureStyle(scratch, "Couldn't ask you", style),
        style.text_style,
        " · ",
        try inFailureStyle(scratch, "fx stopped", style),
    });
    const bytes = try applySummaryStyle(alloc, try clipSummary(scratch, row, cols), style);
    errdefer alloc.free(bytes);
    const lines = try alloc.alloc(transcript_blocks.LineProvenance, 1);
    lines[0] = .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_header } };
    return .{ .bytes = bytes, .lines = lines };
}

/// Whether a row shows a subagent's report or message to main, which its
/// detail marks (src/core/subagent/reports.zig, Row).
fn isSubagentUpdateRow(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return record.subagent_report;
}

/// What a status row does to a run of rows that have no presentation group,
/// as resumed rows have none.
const RunRow = enum { joins, stays_out, ends };

/// Groups a run as live groups the same rows. Live, main's calls share
/// their presentation group until the model writes text, and a report or
/// message has none, so it neither joins nor ends their group: it keeps a
/// line of its own after it, and reports next to each other share one.
fn runRow(entry: TranscriptEntry, detail: ?*const ToolDetailRecord, updates_run: bool) RunRow {
    if (statusNamesAsk(entry, detail)) return .ends;
    if (isSubagentUpdateRow(detail) == updates_run) return .joins;
    return if (updates_run) .ends else .stays_out;
}

fn isAttachedEntry(entry: TranscriptEntry) bool {
    return switch (entry) {
        .raw_bytes => |raw| raw.class == .command_output or raw.class == .diff_block,
        else => false,
    };
}

fn isTransparentCompactEntry(entry: TranscriptEntry) bool {
    if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) return true;
    return switch (entry) {
        .assistant_turn => |assistant| assistant.segments.text.items.len == 0,
        else => false,
    };
}

fn commandProcessFailed(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return switch (presentation) {
        .exit_code => |code| code != 0,
        .signal, .timed_out, .output_capture_failed => true,
    };
}

fn commandProcessTimedOut(record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    const presentation = record.command_process_presentation orelse return false;
    return presentation == .timed_out;
}

fn observeTool(summary: *Summary, detail: ?*const ToolDetailRecord) void {
    summary.total += 1;
    const record = detail orelse return;
    if (record.activity_kind) |kind| {
        if (categoryIndex(kind)) |index| summary.categories[index] += 1;
    }
    if (record.fallback_disposition) |disposition| {
        switch (disposition) {
            .completion_unreported => summary.completion_unreported += 1,
            .not_executed => summary.not_executed += 1,
        }
        return;
    }
    const process_failed = commandProcessFailed(record);
    const process_timed_out = commandProcessTimedOut(record);
    if (record.outcome) |outcome| {
        switch (outcome) {
            .completed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else if (process_failed)
                    summary.failed += 1;
            },
            .failed => {
                if (process_timed_out)
                    summary.timed_out += 1
                else
                    summary.failed += 1;
            },
            .denied => summary.denied += 1,
            .cancelled => summary.cancelled += 1,
            .deferred => {},
        }
    }
}

noinline fn appendSegment(writer: *std.Io.Writer, count: usize, label: []const u8) !void {
    if (count == 0) return;
    try writeCount(writer, " · ", count, " ");
    try writer.writeAll(label);
}

/// Writes `before`, `count`, then `after`, such as " +2 more". Every count
/// the rows and headers write goes through this one format, since each
/// format is code of its own.
noinline fn writeCount(writer: *std.Io.Writer, before: []const u8, count: usize, after: []const u8) !void {
    try writer.print("{s}{d}{s}", .{ before, count, after });
}

/// Core's label for a shell run that returned while its command ran on
/// (`still_running_label` in src/core/agent/runtime/tool_presentation.zig).
const still_running_label = "Still running";

/// Whether a command's row reads "Still running": its call returned before
/// the command ended, so it has no exit status yet.
fn commandStillRunning(scratch: std.mem.Allocator, entry: TranscriptEntry) !bool {
    const status = try entryStatus(scratch, entry) orelse return false;
    return std.mem.startsWith(u8, status, still_running_label ++ " ");
}

/// The status phrase of a tool's status line, or null for other entries.
fn entryStatus(scratch: std.mem.Allocator, entry: TranscriptEntry) !?[]const u8 {
    return switch (entry) {
        .raw_bytes => |raw| try normalizeCanonicalStatus(scratch, raw.bytes),
        else => null,
    };
}

fn normalizeCanonicalStatus(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
    } else return null;
    index += marker.len;
    while (skipSgrSequence(text, &index)) {}
    while (index < text.len and (text[index] == ' ' or text[index] == '\t')) : (index += 1) {}

    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    var phrase = std.mem.trim(u8, owned, status_blank_bytes);
    if (std.mem.endsWith(u8, phrase, cancellation_follow_up)) {
        phrase = std.mem.trimEnd(u8, phrase[0 .. phrase.len - cancellation_follow_up.len], status_blank_bytes);
    }
    return if (phrase.len == 0) null else phrase;
}

/// What a status phrase drops from its ends. A command's display keeps them,
/// so a row matches its command without them (rowCommandDisplay).
const status_blank_bytes = " \t";

/// The cancellation notice of a cancelled call's status line `raw`, such as
/// `▪ Cancelled touch .ready && sleep 60 · What can fx do differently?`,
/// with `name` in place of what core named. A shell command's notice has no
/// name: `▪ Cancelled · What can fx do differently?`, the notice a cancelled
/// turn shows, since the row above names the command by its short form and
/// Ctrl+O by its full line. The line keeps its styles. Null when `raw`
/// doesn't read `Cancelled …` after its mark.
fn cancelledNotice(scratch: std.mem.Allocator, raw: []const u8, name: []const u8) !?[]const u8 {
    var index: usize = 0;
    while (skipSgrSequence(raw, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, raw[index..], candidate)) break candidate;
    } else return null;
    index += marker.len;
    while (true) {
        if (skipSgrSequence(raw, &index)) continue;
        if (index < raw.len and raw[index] == ' ') {
            index += 1;
            continue;
        }
        break;
    }
    if (!std.mem.startsWith(u8, raw[index..], cancelled_label)) return null;
    const kept_end = index + cancelled_label.len;
    // The name ends at the follow-up, or at the line's end on a line saved
    // without one.
    const tail_at = std.mem.findLast(u8, raw[kept_end..], cancellation_follow_up) orelse
        std.mem.trimEnd(u8, raw[kept_end..], "\r\n").len;
    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    try out.writer.writeAll(raw[0..kept_end]);
    if (name.len > 0) try out.writer.print(" {s}", .{name});
    // Core's name goes, and its style codes stay, so every style the line
    // opens still closes.
    var cursor = kept_end;
    while (cursor < kept_end + tail_at) {
        const start = cursor;
        if (skipSgrSequence(raw, &cursor)) {
            try out.writer.writeAll(raw[start..cursor]);
        } else cursor += 1;
    }
    try out.writer.writeAll(raw[kept_end + tail_at ..]);
    return try out.toOwnedSlice();
}

// `■` is the cancelled marker older sessions recorded before `▪`.
const status_markers = [_][]const u8{ "●", "▪", "■", "⊘", "↻" };

/// The state mark a tool's status line opens with, in its own color, so a
/// denied or cancelled call keeps its mark in Ctrl+O. A line without one gets
/// a plain `●`.
fn statusMarker(entry: TranscriptEntry) []const u8 {
    const text = switch (entry) {
        .raw_bytes => |raw| raw.bytes,
        else => return "●",
    };
    var index: usize = 0;
    while (skipSgrSequence(text, &index)) {}
    const marker = for (status_markers) |candidate| {
        if (std.mem.startsWith(u8, text[index..], candidate)) break candidate;
    } else return "●";
    index += marker.len;
    while (skipSgrSequence(text, &index)) {}
    return text[0..index];
}

fn normalizeStatusPhrase(
    scratch: std.mem.Allocator,
    text: []const u8,
) !?[]const u8 {
    if (try normalizeCanonicalStatus(scratch, text)) |phrase| return phrase;
    var out: std.Io.Writer.Allocating = .init(scratch);
    errdefer out.deinit();
    var index: usize = 0;
    while (index < text.len) {
        if (skipSgrSequence(text, &index)) continue;
        const byte = text[index];
        if (byte == '\n' or byte == '\r') break;
        if (byte >= 0x20) try out.writer.writeByte(byte);
        index += 1;
    }
    const owned = try out.toOwnedSlice();
    const phrase = std.mem.trim(u8, owned, " \t");
    return if (phrase.len == 0) null else phrase;
}

fn subagentStatusContinuation(
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
) ?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .subagent) return null;
    const text = switch (entry) {
        .raw_bytes => |raw| raw.bytes,
        else => return null,
    };
    const newline = findByte(text, '\n') orelse return null;
    const continuation = std.mem.trim(u8, text[newline + 1 ..], " \t\r\n");
    return if (continuation.len == 0) null else continuation;
}

fn clipSummary(
    alloc: std.mem.Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= cols) return try alloc.dupe(u8, text);
    if (cols == 0) return try alloc.dupe(u8, "");
    if (cols == 1) return try alloc.dupe(u8, "…");
    const prefix = display_width.cutPrefixIgnoringAnsi(text, cols - 1);
    // A cut inside a file link closes it, so the rest of the screen does not
    // link to the file.
    const clipped = try std.mem.concat(alloc, u8, &.{ prefix, if (transcript_blocks.linkOpenAfter(prefix)) link_close else "", "…" });
    // A cut inside a styled run can leave the final SGR open; close it so the
    // accent cannot bleed into whatever the terminal paints next.
    if (std.mem.find(u8, clipped, "\x1b") == null or std.mem.endsWith(u8, clipped, "\x1b[0m"))
        return clipped;
    defer alloc.free(clipped);
    return try std.mem.concat(alloc, u8, &.{ clipped, "\x1b[0m" });
}

const StatToken = struct {
    /// Index of the sign character.
    start: usize,
    added: bool,
};

/// Diff counts exist only on write_file/edit_file status lines; every other
/// phrase can end in a coincidental " +N" / "-N" (for example `head -80`).
noinline fn entryShowsDiffStats(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !bool {
    return try fileChangeOf(scratch, detail) != null;
}

/// The edit or write a record stands for: the tool and the arguments it ran
/// with.
const FileChange = struct { tool: []const u8, arguments: ?[]const u8 };

fn isFileChangeTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "write_file") or std.mem.eql(u8, name, "edit_file");
}

/// The edit or write a record stands for: its own call of `edit_file` or
/// `write_file`, or the one a toolbox run of it carries, whose record can keep
/// toolbox's name and the run's wrapped arguments. Null for any other call.
fn fileChangeOf(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !?FileChange {
    const record = detail orelse return null;
    if (isFileChangeTool(record.tool_name)) return .{ .tool = record.tool_name, .arguments = record.arguments_json };
    const run = (try toolbox.carriedCall(scratch, record.tool_name, record.arguments_json orelse return null)) orelse return null;
    if (!isFileChangeTool(run.name)) return null;
    return .{ .tool = run.name, .arguments = run.arguments_json };
}

/// The path an edit or write's status names after its one-word verb, such
/// as "tsec/main.zig" in "Edited tsec/main.zig +1 / -7", for a record that
/// kept no path of its own: a completed call's, or a running call's whose
/// arguments have not arrived. Null for a call that failed, was denied, or
/// was cancelled, whose status does not name the file it changed.
fn statusFilePath(record: *const ToolDetailRecord, phrase: []const u8) ?[]const u8 {
    if (record.outcome) |outcome| {
        if (outcome != .completed) return null;
    } else if (storyHasArgs(record)) return null;
    const named = std.mem.trimEnd(u8, if (diffStatsSuffixStart(phrase)) |at| phrase[0..at] else phrase, " ");
    const space = findByte(named, ' ') orelse return null;
    const path = named[space + 1 ..];
    if (std.Io.Dir.path.basename(path).len == 0) return null;
    return path;
}

/// A path without its "." parts and repeated or trailing slashes, so
/// "./src//main.zig" and "src/main.zig" are one file. ".." parts stay, since a
/// symlinked folder can make them name another file. The result is allocated
/// in `scratch` when the path changes.
fn normalizedPath(scratch: std.mem.Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, path, "/")) try out.append(scratch, '/');
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1] != '/') try out.append(scratch, '/');
        try out.appendSlice(scratch, part);
    }
    if (std.mem.eql(u8, out.items, path)) return path;
    return out.items;
}

/// The row identity of a completed edit or write, or one still running,
/// that named the file `named`. Its key is the file core says the call
/// changed (`ToolDetailRecord.resolved_path`), the same for every way of
/// naming one file, or, before the call ends, the path it named. `alias` is
/// the path it named, so a call still running joins the row of calls that
/// named the file the same way.
fn fileChangeIdentity(scratch: std.mem.Allocator, record: *const ToolDetailRecord, named: []const u8) !StoryIdentity {
    const alias = try normalizedPath(scratch, named);
    return .{ .kind = .edit, .key = record.resolved_path orelse alias, .alias = alias };
}

/// Matches a trailing " +N" or " -N" diff count in a plain status phrase, or
/// the "-M" of a row's "+N/-M".
fn trailingStatToken(text: []const u8) ?StatToken {
    var index = text.len;
    while (index > 0 and std.ascii.isDigit(text[index - 1])) : (index -= 1) {}
    if (index == text.len) return null;
    if (index < 2) return null;
    const sign = text[index - 1];
    if (sign != '+' and sign != '-') return null;
    const token: StatToken = .{ .start = index - 1, .added = sign == '+' };
    if (text[index - 2] == ' ') return token;
    // A row joins its two counts with a bare slash.
    if (sign == '-' and text[index - 2] == '/') if (trailingStatToken(text[0 .. index - 2])) |first| if (first.added) return token;
    return null;
}

/// The "+N" of a "+N / -M" or "+N/-M" pair that ends in `last`, if there is
/// one.
fn pairedAddedStat(text: []const u8, last: StatToken) ?StatToken {
    if (last.added or last.start < 2) return null;
    const before_slash = if (text[last.start - 1] == '/')
        text[0 .. last.start - 1]
    else if (text[last.start - 2] == '/')
        std.mem.trimEnd(u8, text[0 .. last.start - 2], " ")
    else
        return null;
    const first = trailingStatToken(before_slash) orelse return null;
    return if (first.added) first else null;
}

/// The index just past the digits of a stat token.
fn statEnd(text: []const u8, token: StatToken) usize {
    var end = token.start + 1;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return end;
}

/// The number of a stat token.
fn statValue(text: []const u8, token: StatToken) usize {
    return std.fmt.parseInt(usize, text[token.start + 1 .. statEnd(text, token)], 10) catch 0;
}

/// Index of the space before the trailing "+N", "-N", "+N / -M", or "+N/-M"
/// diff counts of a plain status phrase, or null when it has none.
fn diffStatsSuffixStart(text: []const u8) ?usize {
    const last = trailingStatToken(text) orelse return null;
    const first = pairedAddedStat(text, last) orelse last;
    return first.start - 1;
}

/// Clips a write_file or edit_file row like clipSummary, but keeps its
/// trailing diff counts: the phrase before them ends in "…" and the counts
/// follow it. When the counts would take more than half the row, the row
/// clips from the right like any other. Caller owns the returned slice.
fn clipKeepingDiffStats(
    alloc: std.mem.Allocator,
    text: []const u8,
    cols: u16,
) ![]u8 {
    if (display_width.visibleWidthIgnoringAnsi(text) <= cols) return try alloc.dupe(u8, text);
    const suffix_start = diffStatsSuffixStart(text) orelse return clipSummary(alloc, text, cols);
    const suffix = text[suffix_start..];
    const suffix_width = display_width.visibleWidthIgnoringAnsi(suffix);
    if (suffix_width * 2 > cols) return clipSummary(alloc, text, cols);
    const phrase = try clipSummary(alloc, text[0..suffix_start], @intCast(cols - suffix_width));
    defer alloc.free(phrase);
    return try std.mem.concat(alloc, u8, &.{ phrase, suffix });
}

/// Re-applies the diff add/remove marker accents to the trailing "+N" / "-N"
/// counts of a normalized tool status phrase. Normalization strips SGR so
/// grouped lines stay uniform; the counts keep their green/red so file edits
/// stay scannable inside collapsed and expanded groups. `ambient_style` is
/// re-applied between the two counts so the " / " separator keeps the line's
/// surrounding style, whether it is core's " / " or a row's "/". Returns
/// `text` unchanged when no diff count suffix is present. Caller owns the
/// returned slice.
fn accentTrailingDiffStats(
    alloc: std.mem.Allocator,
    text: []const u8,
    ambient_style: []const u8,
) ![]u8 {
    const added_style = ui_render.diff_added_marker_style;
    const removed_style = ui_render.diff_removed_marker_style;
    if (added_style.len == 0 and removed_style.len == 0) return try alloc.dupe(u8, text);
    const reset = "\x1b[0m";

    const last = trailingStatToken(text) orelse return try alloc.dupe(u8, text);
    if (pairedAddedStat(text, last)) |first| {
        const first_end = statEnd(text, first);
        return try std.mem.concat(alloc, u8, &.{
            text[0..first.start],
            added_style,
            text[first.start..first_end],
            reset,
            ambient_style,
            text[first_end..last.start],
            removed_style,
            text[last.start..],
            reset,
        });
    }
    const style = if (last.added) added_style else removed_style;
    if (style.len == 0) return try alloc.dupe(u8, text);
    return try std.mem.concat(alloc, u8, &.{
        text[0..last.start],
        style,
        text[last.start..],
        reset,
    });
}

fn applySummaryStyle(
    alloc: std.mem.Allocator,
    text: []const u8,
    style: SummaryStyle,
) ![]u8 {
    if (style.marker_style.len == 0 and
        style.text_style.len == 0 and
        style.reset_style.len == 0)
    {
        return try alloc.dupe(u8, text);
    }

    const marker = "●";
    if (!std.mem.startsWith(u8, text, marker)) return try alloc.dupe(u8, text);
    var content_start = marker.len;
    const has_separator = content_start < text.len and text[content_start] == ' ';
    if (has_separator) content_start += 1;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(style.marker_style);
    try out.writer.writeAll(marker);
    try out.writer.writeAll(style.reset_style);
    if (content_start < text.len) {
        if (has_separator) try out.writer.writeByte(' ');
        try out.writer.writeAll(style.text_style);
        try out.writer.writeAll(text[content_start..]);
        try out.writer.writeAll(style.reset_style);
    }
    return try out.toOwnedSlice();
}

/// Compact group header: the summary clipped to one row and styled.
fn formatGroupHeader(
    alloc: std.mem.Allocator,
    summary: Summary,
    cols: u16,
    style: SummaryStyle,
) ![]u8 {
    const plain = try formatGroupSummary(alloc, summary);
    defer alloc.free(plain);
    const clipped = try clipSummary(alloc, plain, cols);
    defer alloc.free(clipped);
    return applySummaryStyle(alloc, clipped, style);
}

/// Unstyled, unclipped "● N tool calls · ..." summary row. Caller owns it.
fn formatGroupSummary(alloc: std.mem.Allocator, summary: Summary) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writeCount(&out.writer, "● ", summary.total, if (summary.total == 1) " tool call" else " tool calls");
    var emitted: [category_labels.len]bool = @splat(false);
    for (0..category_labels.len) |_| {
        var next_index: ?usize = null;
        for (summary.categories, 0..) |count, index| {
            if (count == 0 or emitted[index]) continue;
            if (next_index == null or count > summary.categories[next_index.?]) {
                next_index = index;
            }
        }
        const index = next_index orelse break;
        emitted[index] = true;
        const count = summary.categories[index];
        const label = if (count == 1) category_labels[index] else switch (index) {
            command_category_index => "commands",
            subagent_category_index => "subagent calls",
            mcp_category_index => "MCP calls",
            else => category_labels[index],
        };
        try appendSegment(&out.writer, count, label);
    }
    try appendSegment(&out.writer, summary.completion_unreported, "unreported");
    try appendSegment(&out.writer, summary.not_executed, "not executed");
    try appendSegment(&out.writer, summary.timed_out, "timed out");
    try appendSegment(&out.writer, summary.failed, "failed");
    try appendSegment(&out.writer, summary.denied, "denied");
    try appendSegment(&out.writer, summary.cancelled, "cancelled");
    return out.toOwnedSlice();
}

// Story presentation. A group header names the main event of the group and
// how it ended. Calls that repeat one task share a row that shows their latest
// state. A failed call gets one reason line, and the turn summary leads with a
// recap of what the turn changed and ran.

/// Writes `text` terminal-safe, so a control byte or an invalid UTF-8 byte
/// shows as its visible escape.
noinline fn writeTerminalSafe(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try writer.print("{f}", .{text_utils.terminalSafe(text)});
}

/// `text` terminal-safe, in `scratch`, as `scratch.print` would make it.
fn terminalSafeText(scratch: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeTerminalSafe(&out.writer, text) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `text` terminal-safe: the text itself when it needs no escape, as most
/// does, and otherwise a copy with the escapes, in `scratch`. A web search's
/// query and sites are read on each render, so plain ones are not copied,
/// and printable ASCII, which needs no escape, skips the full check.
fn terminalSafeOrSame(scratch: std.mem.Allocator, text: []const u8) ![]const u8 {
    for (text) |byte| {
        if (byte < 0x20 or byte >= 0x7f) break;
    } else return text;
    return if (text_utils.isTerminalSafe(text)) text else try terminalSafeText(scratch, text);
}

/// `std.mem.findScalar` for bytes. Its vector loop is a few hundred bytes of
/// code, and the rows search bytes in many places.
noinline fn findByte(text: []const u8, byte: u8) ?usize {
    return std.mem.findScalar(u8, text, byte);
}

/// Keeps printable text on one line: drops escape sequences and control
/// bytes, folds whitespace runs to one space, caps the length, and writes
/// what remains terminal-safe, so a C1 control or an invalid UTF-8 byte shows
/// as its visible escape. Text cut at the cap ends with "…".
fn storySafeLine(scratch: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    var index: usize = 0;
    var pending_space = false;
    var cut = false;
    while (index < text.len) {
        const byte = text[index];
        if (byte == 0x1b) {
            index = display_width.ansiSequenceEnd(text, index);
            continue;
        }
        if (byte < 0x20 or byte == 0x7f or byte == ' ') {
            pending_space = out.written().len > 0;
            index += 1;
            continue;
        }
        if (out.written().len >= max_bytes) {
            cut = true;
            break;
        }
        if (pending_space) try out.writer.writeByte(' ');
        pending_space = false;
        try out.writer.writeByte(byte);
        index += 1;
    }
    var written = out.written();
    // Never end inside a UTF-8 sequence.
    var end = written.len;
    while (end > 0 and (written[end - 1] & 0xC0) == 0x80) end -= 1;
    if (end > 0 and written[end - 1] >= 0xC0) {
        const lead = written[end - 1];
        const need: usize = if (lead >= 0xF0) 4 else if (lead >= 0xE0) 3 else 2;
        if (written.len - (end - 1) < need) written = written[0 .. end - 1];
    }
    const safe = try terminalSafeText(scratch, written);
    return if (cut) std.mem.concat(scratch, u8, &.{ safe, "…" }) else safe;
}

/// A string or whole-number field of a JSON object; `.null_value` for JSON null,
/// `.array` for a raw JSON array slice, and `.other` for any other value.
const JsonField = union(enum) { string: []const u8, integer: i64, null_value, array: []const u8, other };

/// The value of `key` among the top-level fields of the JSON object `json`,
/// or, when it has a "request" field, among that object's fields only: a
/// call can wrap its fields in {"request": {...}}, or send that object as
/// JSON text, and core then reads nothing outside it, and nothing at all when
/// "request" is neither (`unwrapRequest` in src/core/tooling/tool_args.zig). It reads the top-level field
/// names to the end of the object, because a "request" field can come after
/// the key, and it skips each value by jumping from quote to quote. It
/// decodes only the key's own value, so a write_file call that holds a whole
/// file costs one quick scan on each render, not a parse. It does not check
/// the text after the object. error.NotObject when `json` is not an object; null when
/// it has no such key.
fn jsonObjectField(scratch: std.mem.Allocator, json: []const u8, key: []const u8) !?JsonField {
    const open = skipJsonSpace(json, 0);
    if (open >= json.len or json[open] != '{') return error.NotObject;
    return objectField(scratch, json, open + 1, key, true);
}

noinline fn jsonField(scratch: std.mem.Allocator, json: []const u8, key: []const u8) ?JsonField {
    return jsonObjectField(scratch, json, key) catch null;
}

/// Searches the fields of an object whose text starts at `start`, just after
/// its "{".
fn objectField(scratch: std.mem.Allocator, json: []const u8, start: usize, key: []const u8, top: bool) !?JsonField {
    var index = skipJsonSpace(json, start);
    var top_match: ?JsonField = null;
    while (index < json.len and json[index] != '}') {
        if (json[index] != '"') return error.SyntaxError;
        const name_end = skipJsonString(json, index) orelse return error.SyntaxError;
        const raw_name = json[index..name_end];
        const name = if (findByte(raw_name, '\\') == null)
            raw_name[1 .. raw_name.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw_name, .{});
        index = skipJsonSpace(json, name_end);
        if (index >= json.len or json[index] != ':') return error.SyntaxError;
        index = skipJsonSpace(json, index + 1);
        if (index >= json.len) return error.SyntaxError;
        if (top and std.mem.eql(u8, name, "request")) {
            if (json[index] == '{') return objectField(scratch, json, index + 1, key, false);
            if (json[index] != '"') return null;
            return switch (try fieldValue(scratch, json, index)) {
                .string => |text| try requestTextField(scratch, text, key),
                else => null,
            };
        }
        if (top_match == null and std.mem.eql(u8, name, key)) {
            top_match = try fieldValue(scratch, json, index);
            // At the top, a "request" field later in the object would take
            // its place, so the scan goes on over the other fields.
            if (!top) return top_match;
        }
        index = skipJsonSpace(json, skipJsonValue(json, index) orelse return error.SyntaxError);
        if (index < json.len and json[index] == ',') index = skipJsonSpace(json, index + 1);
    }
    return top_match;
}

/// The values of `keys` among the fields of the JSON object `json`, into
/// `values`, each as `jsonField` reads it. A web search reads its query and
/// its sites on each render, so an object with no "request" field, as most
/// are, is read in one scan; any other object is read once for each key.
fn jsonFields(scratch: std.mem.Allocator, json: []const u8, keys: []const []const u8, values: []?JsonField) void {
    plainObjectFields(scratch, json, keys, values) catch {
        for (keys, values) |key, *value| value.* = jsonField(scratch, json, key);
    };
}

/// The first value of each of `keys` among the fields of the JSON object
/// `json`, scanned as `objectField` scans the top level. An error for
/// anything `objectField` would read another way: a "request" field, a
/// value that does not decode, or text that is not an object.
fn plainObjectFields(scratch: std.mem.Allocator, json: []const u8, keys: []const []const u8, values: []?JsonField) !void {
    @memset(values, null);
    const open = skipJsonSpace(json, 0);
    if (open >= json.len or json[open] != '{') return error.NotObject;
    var index = skipJsonSpace(json, open + 1);
    while (index < json.len and json[index] != '}') {
        if (json[index] != '"') return error.SyntaxError;
        const name_end = skipJsonString(json, index) orelse return error.SyntaxError;
        const raw_name = json[index..name_end];
        const name = if (findByte(raw_name, '\\') == null)
            raw_name[1 .. raw_name.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw_name, .{});
        index = skipJsonSpace(json, name_end);
        if (index >= json.len or json[index] != ':') return error.SyntaxError;
        index = skipJsonSpace(json, index + 1);
        if (index >= json.len) return error.SyntaxError;
        if (std.mem.eql(u8, name, "request")) return error.RequestField;
        const end = skipJsonValue(json, index) orelse return error.SyntaxError;
        for (keys, values) |key, *value| {
            if (value.* == null and std.mem.eql(u8, name, key)) value.* = try rawFieldValue(scratch, json[index..end]);
        }
        index = skipJsonSpace(json, end);
        if (index < json.len and json[index] == ',') index = skipJsonSpace(json, index + 1);
    }
}

/// The value of `key` in a "request" that a model sent as JSON text, read as
/// core reads it (`normalizeCompositeObjectValue` in
/// src/core/tooling/tool_args.zig): text that nests too deep, is not valid
/// JSON, or is not one object gives no fields.
fn requestTextField(scratch: std.mem.Allocator, text: []const u8, key: []const u8) std.mem.Allocator.Error!?JsonField {
    if (json_depth.exceeds(text)) return null;
    if (!try std.json.validate(scratch, text)) return null;
    const open = skipJsonSpace(text, 0);
    if (open >= text.len or text[open] != '{') return null;
    return objectField(scratch, text, open + 1, key, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn fieldValue(scratch: std.mem.Allocator, json: []const u8, start: usize) !JsonField {
    const end = skipJsonValue(json, start) orelse return error.SyntaxError;
    return rawFieldValue(scratch, json[start..end]);
}

/// The value whose whole JSON text is `raw`.
fn rawFieldValue(scratch: std.mem.Allocator, raw: []const u8) !JsonField {
    return switch (raw[0]) {
        '"' => .{ .string = if (findByte(raw, '\\') == null)
            raw[1 .. raw.len - 1]
        else
            try json_decode.parseFromSliceLeaky([]const u8, scratch, raw, .{}) },
        '-', '0'...'9' => .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return .other },
        '[' => .{ .array = raw },
        else => if (std.mem.eql(u8, raw, "null")) .null_value else .other,
    };
}

noinline fn skipJsonSpace(json: []const u8, start: usize) usize {
    var index = start;
    while (index < json.len and std.mem.findScalar(u8, " \t\r\n", json[index]) != null) index += 1;
    return index;
}

/// Where the string that starts with the quote at `start` ends, just after
/// its closing quote. It jumps from quote to quote, so a long string costs
/// little.
fn skipJsonString(json: []const u8, start: usize) ?usize {
    var from = start + 1;
    while (std.mem.findScalarPos(u8, json, from, '"')) |quote| {
        var slashes: usize = 0;
        while (quote - slashes > start + 1 and json[quote - slashes - 1] == '\\') slashes += 1;
        if (slashes % 2 == 0) return quote + 1;
        from = quote + 1;
    }
    return null;
}

/// Where the value that starts at `start` ends.
fn skipJsonValue(json: []const u8, start: usize) ?usize {
    switch (json[start]) {
        '"' => return skipJsonString(json, start),
        '{', '[' => {
            // Bit `d` of `arrays` is 1 when the bracket open at depth `d` is `[`.
            // Kinds are checked for the outer 64 levels; deeper brackets only count depth.
            const max_checked = @bitSizeOf(u64);
            var arrays: u64 = 0;
            var depth: usize = 0;
            var index = start;
            while (index < json.len) {
                switch (json[index]) {
                    '"' => {
                        index = skipJsonString(json, index) orelse return null;
                        continue;
                    },
                    '{', '[' => {
                        if (depth < max_checked) {
                            const bit = @as(u64, 1) << @intCast(depth);
                            arrays = if (json[index] == '[') arrays | bit else arrays & ~bit;
                        }
                        depth += 1;
                    },
                    '}', ']' => {
                        depth -= 1;
                        if (depth < max_checked) {
                            const opened_array = (arrays & (@as(u64, 1) << @intCast(depth))) != 0;
                            if (opened_array != (json[index] == ']')) return null;
                        }
                        if (depth == 0) return index + 1;
                    },
                    else => {},
                }
                index += 1;
            }
            return null;
        },
        else => {
            var index = start;
            while (index < json.len and std.mem.findScalar(u8, ",}] \t\r\n", json[index]) == null) index += 1;
            return if (index > start) index else null;
        },
    }
}

noinline fn storyArgString(scratch: std.mem.Allocator, record: *const ToolDetailRecord, key: []const u8) ?[]const u8 {
    return jsonArgString(scratch, record.arguments_json, key);
}

/// A non-empty string field of a call's arguments.
fn jsonArgString(scratch: std.mem.Allocator, arguments_json: ?[]const u8, key: []const u8) ?[]const u8 {
    const json = arguments_json orelse return null;
    return switch (jsonField(scratch, json, key) orelse return null) {
        .string => |text| if (text.len > 0) text else null,
        else => null,
    };
}

const SubagentTarget = union(enum) {
    none,
    named: []const u8,
    many: []const []const u8,
    unknown,
};

/// The subagents a `subagent` call acts on (`agent` or `agents`), matching
/// `src/core/agent/runtime/parallel_execution.zig`: `agent` and `agents`
/// together count as unknown.
fn subagentTarget(scratch: std.mem.Allocator, record: *const ToolDetailRecord) SubagentTarget {
    const json = record.arguments_json orelse return .unknown;
    const agent_field = jsonObjectField(scratch, json, "agent") catch return .unknown;
    const agents_field = jsonObjectField(scratch, json, "agents") catch return .unknown;
    const has_agent = agent_field != null and agent_field.? != .null_value;
    const has_agents = agents_field != null and agents_field.? != .null_value;
    if (has_agent and has_agents) return .unknown;
    if (agents_field) |field| switch (field) {
        .null_value => {},
        .array => |raw| {
            if (json_depth.exceeds(raw)) return .unknown;
            const parsed = json_decode.parseFromSliceLeaky([]const []const u8, scratch, raw, .{}) catch return .unknown;
            if (parsed.len == 0) return .unknown;
            for (parsed) |name| if (name.len == 0) return .unknown;
            return .{ .many = parsed };
        },
        else => return .unknown,
    };
    if (agent_field) |field| switch (field) {
        .null_value => return .none,
        .string => |agent| return if (agent.len == 0) .none else .{ .named = agent },
        else => return .unknown,
    };
    return .none;
}

/// Whether a call saved its arguments as an object; old records keep none.
fn storyHasArgs(record: *const ToolDetailRecord) bool {
    const json = record.arguments_json orelse return false;
    const open = skipJsonSpace(json, 0);
    return open < json.len and json[open] == '{';
}

const DiffTotals = struct { added: usize = 0, removed: usize = 0 };

fn diffTotalsOfPhrase(phrase: []const u8) DiffTotals {
    var totals: DiffTotals = .{};
    const last = trailingStatToken(phrase) orelse return totals;
    const last_value = statValue(phrase, last);
    if (last.added) totals.added = last_value else totals.removed = last_value;
    if (pairedAddedStat(phrase, last)) |first| totals.added = statValue(phrase, first);
    return totals;
}

fn storyCommandFailed(record: *const ToolDetailRecord) bool {
    if (record.outcome) |outcome| if (outcome == .failed) return true;
    return commandProcessFailed(record);
}

const StoryTally = struct {
    changed_paths: std.ArrayList([]const u8) = .empty,
    change_calls: usize = 0,
    write_calls: usize = 0,
    /// Edits and writes that have not finished.
    changes_running: usize = 0,
    diff: DiffTotals = .{},
    read_paths: std.ArrayList([]const u8) = .empty,
    /// read_file calls whose saved arguments name no path, as in old records.
    unnamed_reads: usize = 0,
    /// Searches by tool and pattern, each once, so a pattern searched in
    /// two folders counts as one.
    search_keys: std.ArrayList([]const u8) = .empty,
    /// Searches that name no pattern, as in old records, and other listings.
    unkeyed_searches: usize = 0,
    /// Reads of more of an earlier call's saved output, which read and do
    /// not search.
    output_reads: usize = 0,
    web_searches: usize = 0,
    /// Web searches that have not finished, so the header says "searching".
    web_searches_running: usize = 0,
    web_search_site: WebSearchSite = .none_yet,
    /// The sites of the web searches whose rows read them this render, so
    /// the header does not read them again (`readWebSearches`).
    search_sites: ?*const SearchSites = null,
    web_reads: usize = 0,
    commands: usize = 0,
    commands_local: usize = 0,
    commands_remote: usize = 0,
    commands_isolated: usize = 0,
    /// Sessions that later calls sent input to or stopped. Those calls are
    /// not new commands, so they count here instead.
    followed_sessions: std.ArrayList([]const u8) = .empty,
    unnamed_session_calls: usize = 0,
    commands_failed: usize = 0,
    /// Whether the latest command failed, so the result mark reports where
    /// the work ended rather than every retry on the way.
    last_command_failed: ?bool = null,
    /// Commands that have not finished, which hold back the ✓.
    commands_running: usize = 0,
    /// Commands whose call returned while they ran on, which core labels
    /// "Still running". They have no exit status, so they hold back the ✓
    /// too, while the header still says they ran.
    commands_still_running: usize = 0,
    /// Calls other than commands that failed, such as an edit that did not
    /// apply.
    other_failures: usize = 0,
    /// Those failed calls that their turn ended on, which a collapsed group's
    /// header counts, since no row shows them.
    turn_ending_failures: usize = 0,
    /// Calls held until fx reads the project instructions they reach.
    deferred: usize = 0,
    /// Rows whose latest command failed, other than the group's last
    /// command, whose result the mark already shows. A command that passed on
    /// a retry shares one row with its failures and does not count.
    earlier_command_failures: usize = 0,
    /// Whether the group's last command row failed after it ran: the one
    /// failure `earlier_command_failures` leaves out. A row still running or
    /// refused before it ran is not one, even when the command before it
    /// failed.
    last_command_row_failed: bool = false,
    /// toolbox calls that open a tool or search for one, which read no file.
    tool_opens: usize = 0,
    toolbox_searches: usize = 0,
    /// toolbox calls that open a skill.
    skill_opens: usize = 0,
    subagent_calls: usize = 0,
    subagent_names: std.ArrayList([]const u8) = .empty,
    /// What the group's subagent rows say, set from the rows once they are
    /// built, so the header names what they show.
    subagent_rows: SubagentRowTally = .{},
    /// Reports and messages from subagents, which show as subagent calls
    /// that their details mark (src/core/subagent/reports.zig, Row).
    subagent_updates: usize = 0,
    mcp_calls: usize = 0,
    opens: usize = 0,
    /// Calls that core counts as commands but that ran no shell command, such
    /// as a call to a tool fx no longer has.
    other_calls: usize = 0,

    fn addDistinct(list: *std.ArrayList([]const u8), scratch: std.mem.Allocator, value: []const u8) !void {
        for (list.items) |existing| if (std.mem.eql(u8, existing, value)) return;
        try list.append(scratch, value);
    }

    /// Adds `value` once, as the newest: a value already there moves to the
    /// end, so the list's order is the order of each value's latest call.
    fn addLatest(list: *std.ArrayList([]const u8), scratch: std.mem.Allocator, value: []const u8) !void {
        for (list.items, 0..) |existing, index| if (std.mem.eql(u8, existing, value)) {
            _ = list.orderedRemove(index);
            break;
        };
        try list.append(scratch, value);
    }

    fn observe(
        self: *StoryTally,
        scratch: std.mem.Allocator,
        entry: TranscriptEntry,
        detail: ?*const ToolDetailRecord,
    ) !void {
        const record = detail orelse return;
        if (record.fallback_disposition != null) return;
        // A denied, cancelled, or deferred call did not run, so the story
        // does not count it as work.
        if (record.outcome) |outcome| switch (outcome) {
            .denied, .cancelled => return,
            .deferred => {
                self.deferred += 1;
                return;
            },
            else => {},
        };
        const name = record.tool_name;
        const kind = record.activity_kind orelse return;
        // Another call that failed did not do its work, so the header counts
        // it only as a failure.
        if (kind != .command) if (record.outcome) |outcome| if (outcome == .failed) {
            self.other_failures += 1;
            return;
        };
        switch (kind) {
            .edit, .write => {
                self.change_calls += 1;
                if (record.outcome == null) self.changes_running += 1;
                if (kind == .write) self.write_calls += 1;
                const phrase = try entryStatus(scratch, entry) orelse "";
                // One file counts once, however its calls named it.
                if (try fileChangeOf(scratch, record)) |change| {
                    if (jsonArgString(scratch, change.arguments, "path") orelse statusFilePath(record, phrase)) |path| {
                        try addDistinct(&self.changed_paths, scratch, (try fileChangeIdentity(scratch, record, path)).key);
                    }
                }
                const totals = diffTotalsOfPhrase(phrase);
                self.diff.added += totals.added;
                self.diff.removed += totals.removed;
            },
            .command => {
                if (!isShellCommandCall(scratch, record)) {
                    if (record.outcome == .failed) self.other_failures += 1 else self.other_calls += 1;
                    return;
                }
                // A request the shell refused ran no command, so it counts
                // as another call that failed, not as a command.
                if (shellCallNeverRan(scratch, record)) {
                    self.other_failures += 1;
                    return;
                }
                const follow_up = isSessionFollowUp(scratch, record);
                if (!follow_up) {
                    self.commands += 1;
                    switch (record.command_placement orelse .local) {
                        .local => self.commands_local += 1,
                        .remote => self.commands_remote += 1,
                        .isolated => self.commands_isolated += 1,
                    }
                } else if (storyArgString(scratch, record, "session_id")) |id| {
                    try addDistinct(&self.followed_sessions, scratch, id);
                } else {
                    self.unnamed_session_calls += 1;
                }
                if (record.outcome == null and record.command_process_presentation == null) {
                    if (!follow_up) self.commands_running += 1;
                    return;
                }
                if (!follow_up and try commandStillRunning(scratch, entry)) {
                    self.commands_still_running += 1;
                    return;
                }
                const failed = storyCommandFailed(record);
                if (failed) self.commands_failed += 1;
                self.last_command_failed = failed;
            },
            .read, .list => {
                if (std.mem.eql(u8, name, "read_file")) {
                    if (storyArgString(scratch, record, "path")) |path| try addDistinct(&self.read_paths, scratch, path) else self.unnamed_reads += 1;
                } else if (toolbox.isCall(name)) {
                    if (storyArgString(scratch, record, "open") == null) {
                        self.toolbox_searches += 1;
                    } else if (toolboxOpensSkill(scratch, record)) {
                        self.skill_opens += 1;
                    } else {
                        self.tool_opens += 1;
                    }
                } else if (tooling_presentation.isWebSearchName(name)) {
                    self.web_searches += 1;
                    if (record.outcome == null) self.web_searches_running += 1;
                    self.web_search_site = self.web_search_site.add(try self.searchSites(scratch, record));
                } else if (std.mem.eql(u8, name, "web_fetch")) {
                    self.web_reads += 1;
                } else if (try moreOutputHandle(scratch, record) != null) {
                    self.output_reads += 1;
                } else if (try storySearchKey(scratch, record)) |key| {
                    try addDistinct(&self.search_keys, scratch, key);
                } else {
                    self.unkeyed_searches += 1;
                }
            },
            .subagent => {
                self.subagent_calls += 1;
                if (record.subagent_report) {
                    self.subagent_updates += 1;
                    return;
                }
                // Old records keep no arguments, so they say nothing more.
                if (!storyHasArgs(record)) return;
                switch (subagentTarget(scratch, record)) {
                    .named => |agent| try addDistinct(&self.subagent_names, scratch, agent),
                    .many => |agents| for (agents) |agent_name| try addDistinct(&self.subagent_names, scratch, agent_name),
                    .none, .unknown => {},
                }
            },
            .mcp => self.mcp_calls += 1,
            .open => self.opens += 1,
            .ask => {},
        }
    }

    /// The sites the web search `record` kept to, as its row read them, or
    /// from its arguments when no row did.
    fn searchSites(self: *const StoryTally, scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
        if (self.search_sites) |read| if (read.at.get(record.entry_id)) |index| return read.sites[index];
        const subject = try webSearchSubject(scratch, record) orelse return null;
        return subject.site;
    }

    fn sessionsFollowed(self: StoryTally) usize {
        return self.followed_sessions.items.len + self.unnamed_session_calls;
    }

    fn reads(self: StoryTally) usize {
        return self.read_paths.items.len + self.unnamed_reads;
    }

    fn changedFiles(self: StoryTally) usize {
        return if (self.changed_paths.items.len > 0) self.changed_paths.items.len else self.change_calls;
    }

    fn uniformNonLocalPlacement(self: StoryTally) ?types.CommandPlacement {
        if (self.commands == 0) return null;
        if (self.commands_remote == self.commands) return .remote;
        if (self.commands_isolated == self.commands) return .isolated;
        return null;
    }

    fn isMixedRunner(self: StoryTally) bool {
        return self.uniformNonLocalPlacement() == null and
            (self.commands_remote > 0 or self.commands_isolated > 0);
    }

    fn mixedRunnerNote(self: StoryTally, scratch: std.mem.Allocator) ![]const u8 {
        if (!self.isMixedRunner()) return "";
        var out: std.Io.Writer.Allocating = .init(scratch);
        try out.writer.writeAll(" (");
        var wrote_any = false;
        if (self.commands_remote > 0) {
            try writeCount(&out.writer, "", self.commands_remote, " on remote");
            wrote_any = true;
        }
        if (self.commands_isolated > 0) {
            if (wrote_any) try out.writer.writeAll(", ");
            try writeCount(&out.writer, "", self.commands_isolated, " on isolated");
        }
        try out.writer.writeByte(')');
        return out.written();
    }
};

/// Whether a toolbox call opens a skill: its `kind` says so, it opens a
/// skill's location, or its result is the skill's text. Core reads an open
/// without a `kind` as a skill's when no tool or server has the name
/// (`lookupOf` in src/core/tooling/toolbox.zig).
fn toolboxOpensSkill(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (storyArgString(scratch, record, "kind")) |kind| return std.mem.eql(u8, kind, "skill");
    const target = storyArgString(scratch, record, "open") orelse return false;
    if (std.mem.startsWith(u8, target, "skill:") or std.Io.Dir.path.isAbsolute(target)) return true;
    if (record.toolbox_opened_skill) return true;
    const result = record.result orelse return false;
    return std.mem.startsWith(u8, result, skill_invocation.content_name_prefix);
}

/// What a row of main's `subagent` calls says its latest call did, which
/// its group's header names in turn.
const SubagentDeed = enum { start, message, wait, other };

/// A group's subagent rows by what they say, so its header says
/// "started a subagent" only above a row that started one.
const SubagentRowTally = struct {
    starts: usize = 0,
    messages: usize = 0,
    waits: usize = 0,
    others: usize = 0,
    /// Whether a row of each kind still runs, so the header says
    /// "starting", "messaging", or "waiting for".
    starting: bool = false,
    messaging: bool = false,
    waiting: bool = false,
    /// The subagents the wait rows name, each once.
    waited_names: std.ArrayList([]const u8) = .empty,
    /// Whether a wait row names no subagent, as "Waited for subagents".
    waited_unnamed: bool = false,

    fn note(self: *SubagentRowTally, scratch: std.mem.Allocator, rows: []const StoryRow) !void {
        for (rows) |*row| {
            const deed = try subagentRowDeed(scratch, row) orelse continue;
            const running = row.detail.?.outcome == null;
            switch (deed) {
                .start => {
                    self.starts += 1;
                    self.starting = self.starting or running;
                },
                .message => {
                    self.messages += 1;
                    self.messaging = self.messaging or running;
                },
                .wait => {
                    self.waits += 1;
                    self.waiting = self.waiting or running;
                    try self.noteWaitNames(scratch, row);
                },
                .other => self.others += 1,
            }
        }
    }

    fn noteWaitNames(self: *SubagentRowTally, scratch: std.mem.Allocator, row: *const StoryRow) !void {
        if (row.identity.kind == .subagent) return StoryTally.addDistinct(&self.waited_names, scratch, row.identity.key);
        const roster = waitRoster(try entryStatus(scratch, row.entry) orelse "") orelse {
            self.waited_unnamed = true;
            return;
        };
        var names = std.mem.splitSequence(u8, roster, ", ");
        while (names.next()) |name| try StoryTally.addDistinct(&self.waited_names, scratch, name);
    }

    /// Whether the rows only waited, so the header says so.
    fn onlyWaited(self: SubagentRowTally) bool {
        return self.waits > 0 and self.starts == 0 and self.messages == 0 and self.others == 0;
    }

    /// Whether the rows waited for one subagent, which they name.
    fn waitedForOne(self: SubagentRowTally) bool {
        return !self.waited_unnamed and self.waited_names.items.len == 1;
    }
};

/// What a row of main's `subagent` calls says its latest call did. Null for
/// a report's row, a call that did not run or failed, whose row says so, and
/// an old record that kept no arguments.
fn subagentRowDeed(scratch: std.mem.Allocator, row: *const StoryRow) !?SubagentDeed {
    const record = row.detail orelse return null;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return null;
    if (record.outcome) |outcome| if (outcome != .completed) return null;
    if (storyCallFailed(row.detail)) return null;
    // A call whose arguments still stream in reads as its row does
    // (`runningSubagentCall`).
    const action = storyArgString(scratch, record, "action") orelse if (record.outcome == null)
        (runningSubagentCall(scratch, try entryStatus(scratch, row.entry) orelse "", record) orelse return null).action
    else
        return null;
    if (std.mem.eql(u8, action, "message")) return if (row.starts) .start else .message;
    if (std.mem.eql(u8, action, "wait")) return .wait;
    // A status of every subagent says what main did while they worked, as a
    // wait does.
    if (std.mem.eql(u8, action, "status") and row.identity.kind == .subagent_wait) return .wait;
    return .other;
}

/// The verbs core puts before the subagents a wait concerns, and the word
/// it puts before those of a wait the user stopped.
const wait_leads = [_][]const u8{ "waited for ", "waiting for ", stopped_wait_lead };

/// What core's status of a wait the user stopped leads with:
/// "Cancelled lander" (`subagentAction` in
/// src/core/tooling/tool_presentation.zig). Ctrl+O keeps core's words.
const stopped_wait_lead = "Cancelled ";

/// The subagents a wait the user stopped waited for, from `lead`, its
/// status's lead, such as "lander" from "Cancelled lander". The row reads
/// "Stopped waiting for lander", never "Cancelled lander", which would say
/// the subagent was cancelled. Null for any other call.
fn stoppedWaitNames(scratch: std.mem.Allocator, record: *const ToolDetailRecord, lead: []const u8) ?[]const u8 {
    if (record.outcome != .cancelled or !isWaitAction(scratch, record)) return null;
    if (!std.mem.startsWith(u8, lead, stopped_wait_lead)) return null;
    const names = lead[stopped_wait_lead.len..];
    return if (names.len == 0) null else names;
}

/// What core puts after a wait's verb when it lists no subagents
/// (`action_words` in src/core/tooling/tool_presentation.zig).
const unnamed_wait_roster = "subagents";

/// The subagents a wait's phrase lists after its verb, such as
/// "lander, scout", or null when it lists none.
fn waitRoster(phrase: []const u8) ?[]const u8 {
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    for (wait_leads) |verb| if (std.mem.startsWith(u8, lead, verb)) {
        const roster = std.mem.trim(u8, lead[verb.len..], " ");
        if (roster.len == 0 or std.mem.eql(u8, roster, unnamed_wait_roster)) return null;
        return roster;
    };
    return null;
}

/// Whether a command call ran a shell command. Core treats a tool name it
/// does not know, such as a tool an old session used, as a command
/// (src/core/tooling/tool_dispatch.zig, unregisteredActivityKind), but such a
/// call names no command, so the story counts it as another call.
fn isShellCommandCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .command) return false;
    if (record.command_display != null) return true;
    if (std.mem.eql(u8, record.tool_name, "shell") or std.mem.eql(u8, record.tool_name, "run_command")) return true;
    return storyArgString(scratch, record, "command") != null or storyArgString(scratch, record, "session_id") != null;
}

/// A shell call that sends input to a running session or stops it, rather
/// than running a command.
fn isSessionFollowUp(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "interact") or std.mem.eql(u8, action, "stop");
}

/// The command a call's own arguments run. A session follow-up runs none:
/// it acts on its session's command, which its row reads from the session
/// (`command_display`), and a `command` it carries, such as a strict-schema
/// model's "null", is one the tool drops before it runs
/// (src/tools/shell/shell.zig elideKnownNullFields).
fn storyCommandArg(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ?[]const u8 {
    if (isSessionFollowUp(scratch, record)) return null;
    return storyArgString(scratch, record, "command");
}

/// Core's labels for a shell check, an `interact` call that sends no input:
/// one while it runs and one once it came back (sessionPresentation in
/// src/tools/shell/shell.zig).
const check_running_label = "Waiting for";
const check_returned_label = "Observed";
/// What a check row says once its turn ended with its command still running.
const check_waited_label = "Waited for";

/// Whether a shell call checks on a session's command without sending it
/// input.
fn isSessionCheck(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "interact") and storyArgString(scratch, record, "chars") == null;
}

/// Whether the turn of the call at `status_index` has ended: its summary or
/// cancellation notice, or a later turn's, follows the call.
fn turnEndedAfter(entries: []const TranscriptEntry, status_index: usize) bool {
    for (entries[status_index + 1 ..]) |entry| switch (entry) {
        .raw_bytes => |raw| if (raw.class == .turn_summary or raw.class == .turn_cancellation) return true,
        else => {},
    };
    return false;
}

/// `phrase`, the status of a row whose latest call is a check that came back,
/// with its command's state in place of the check's own `Observed`, which
/// core writes both while the command runs on and once it passed: `Ran` once
/// the check found it ended, `Waited for` once the turn ended with it still
/// running, and `Waiting for` until then, as while a check runs, so the row
/// keeps one verb while its command runs. Null for any other row, and for a
/// check whose status says how the command ended, such as `Exited 1`.
fn checkRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow, phrase: []const u8) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.outcome != .completed or !isSessionCheck(scratch, record)) return null;
    const own_label = check_returned_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, own_label)) return null;
    const label = if (record.check_found_command_ended) "Ran" else if (row.turn_ended) check_waited_label else check_running_label;
    if (record.check_found_command_ended and row.identity.kind != .commands) {
        if (row.background) |bg| {
            if (bg.command_placement) |placement| {
                if (placement.runnerPhrase()) |suffix| {
                    return try std.mem.concat(scratch, u8, &.{ label, " ", suffix, " ", phrase[own_label.len..] });
                }
            }
        }
    }
    return try std.mem.concat(scratch, u8, &.{ label, " ", phrase[own_label.len..] });
}

/// Whether `check` is a shell check still running after `latest`, the row's
/// latest call, found the command ended. While it runs its status reads
/// `Waiting for`, a verb the command is past, so the row keeps showing how
/// `latest` found the command ended until the check comes back.
fn rechecksEndedCommand(scratch: std.mem.Allocator, latest: ?*const ToolDetailRecord, check: ?*const ToolDetailRecord) bool {
    const ended = latest orelse return false;
    const record = check orelse return false;
    return ended.check_found_command_ended and record.outcome == null and isSessionCheck(scratch, record);
}

fn pluralWord(count: usize, singular: []const u8, plural_form: []const u8) []const u8 {
    return if (count == 1) singular else plural_form;
}

/// Writes " +N -M" with the same accents the rows' diff counts use, then
/// returns to the header's own style.
fn writeDiffTotals(writer: *std.Io.Writer, diff: DiffTotals, style: SummaryStyle) !void {
    if (diff.added > 0) try writeDiffCount(writer, "+", diff.added, ui_render.diff_added_marker_style, style);
    if (diff.removed > 0) try writeDiffCount(writer, "-", diff.removed, ui_render.diff_removed_marker_style, style);
}

/// " +2", or with an accent, " <accent>+2<reset><text style>".
fn writeDiffCount(writer: *std.Io.Writer, sign: []const u8, count: usize, accent: []const u8, style: SummaryStyle) !void {
    try writer.writeByte(' ');
    try writer.writeAll(accent);
    try writeCount(writer, sign, count, if (accent.len == 0) "" else "\x1b[0m");
    if (accent.len > 0) try writer.writeAll(style.text_style);
}

/// Where the group's commands ended: ✗ when the latest finished command
/// failed, and ✓ when it passed and every command finished, so a command that
/// passed on a retry still ends its group with ✓. Other calls that failed show
/// as " · N failed" instead, so the mark never blames a command for them.
fn writeResultMark(writer: *std.Io.Writer, tally: StoryTally, style: SummaryStyle) !void {
    const latest_failed = tally.last_command_failed orelse return;
    if (latest_failed) {
        try writeFailureMark(writer, style);
    } else if (tally.commands_running == 0 and tally.commands_still_running == 0) {
        try writer.writeAll(" ✓");
    }
}

/// " ✗" in the failure style, then the text style again.
fn writeFailureMark(writer: *std.Io.Writer, style: SummaryStyle) !void {
    try writer.writeByte(' ');
    try writeInFailureStyle(writer, "✗", style);
}

/// `text` in the failure style, then the text style again.
fn writeInFailureStyle(writer: *std.Io.Writer, text: []const u8, style: SummaryStyle) !void {
    if (style.failure_style.len == 0) return writer.writeAll(text);
    try writer.writeAll(style.failure_style);
    try writer.writeAll(text);
    try writer.writeAll(style.reset_style);
    try writer.writeAll(style.text_style);
}

/// `text` in the failure style, in `scratch`.
fn inFailureStyle(scratch: std.mem.Allocator, text: []const u8, style: SummaryStyle) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeInFailureStyle(&out.writer, text, style) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A story header in parts: what the group did, as verbs with no counts,
/// then how its commands ended and its calls' states. Each part is
/// terminal-safe text.
const StoryHeader = struct {
    /// "● Read files", the first part.
    lead: []u8,
    /// ", searched", ", ran commands", and ", and more" when a group did more
    /// kinds of work than the header names.
    parts: []const []const u8,
    /// " ✓" or " ✗" for the commands, or "".
    mark: []const u8,
    /// The part that names the commands, so the mark shows only while that
    /// part does; null when the lead names them.
    mark_part: ?usize,
    /// " · 1 failed", " · 2 denied", and the other states.
    states: []const u8,
    /// The states for a header whose mark does not show: a last command that
    /// failed counts in " · N failed", so the failure still shows.
    states_without_mark: []const u8,
};

/// The kinds of work a header names, in the order that breaks a tie.
const WorkKind = enum {
    edits,
    subagents,
    commands,
    sessions,
    mcp,
    web_pages,
    web_searches,
    tool_opens,
    skill_opens,
    toolbox_searches,
    reads,
    output_reads,
    searches,
    opens,
    other_calls,
};

/// The most kinds of work a header names before ", and more".
const header_max_parts = 3;

/// How much of `kind` the group did, which orders the header's parts.
fn workAmount(tally: StoryTally, kind: WorkKind) usize {
    return switch (kind) {
        .edits => tally.changedFiles(),
        .subagents => if (tally.subagent_calls == 0)
            0
        else if (tally.subagent_rows.starts + tally.subagent_rows.messages > 0)
            tally.subagent_rows.starts + tally.subagent_rows.messages
        else if (tally.subagent_updates > 0)
            tally.subagent_updates
        else if (tally.subagent_names.items.len > 0)
            tally.subagent_names.items.len
        else
            tally.subagent_calls,
        .commands => tally.commands,
        // Input to and stops of the group's own commands are part of those
        // commands, so a group with commands does not name them again.
        .sessions => if (tally.commands > 0) 0 else tally.sessionsFollowed(),
        .mcp => tally.mcp_calls,
        .web_pages => tally.web_reads,
        .web_searches => tally.web_searches,
        .tool_opens => tally.tool_opens,
        .skill_opens => tally.skill_opens,
        .toolbox_searches => tally.toolbox_searches,
        .reads => tally.reads(),
        .output_reads => tally.output_reads,
        .searches => tally.search_keys.items.len + tally.unkeyed_searches,
        .opens => tally.opens,
        .other_calls => tally.other_calls,
    };
}

/// What the group did of `kind`, such as "read files" or "ran a command":
/// "a" for one, the plural for more, and no number, except for web searches
/// (`webSearchWorkPhrase`). The text lives in `scratch`.
fn workPhrase(scratch: std.mem.Allocator, tally: StoryTally, kind: WorkKind) ![]const u8 {
    const one = workAmount(tally, kind) == 1;
    return switch (kind) {
        .edits => blk: {
            const writes_only = tally.write_calls == tally.change_calls;
            if (tally.changes_running > 0) {
                if (writes_only) break :blk if (one) "writing a file" else "writing files";
                break :blk if (one) "editing a file" else "editing files";
            }
            if (writes_only) break :blk if (one) "wrote a file" else "wrote files";
            break :blk if (one) "edited a file" else "edited files";
        },
        .subagents => subagentWorkPhrase(tally, one),
        .commands => blk: {
            const running = tally.commands_running == tally.commands;
            if (tally.uniformNonLocalPlacement()) |placement| switch (placement) {
                .remote => break :blk if (running)
                    (if (one) "running a command on remote" else "running commands on remote")
                else if (one) "ran a command on remote" else "ran commands on remote",
                .isolated => break :blk if (running)
                    (if (one) "running a command on isolated" else "running commands on isolated")
                else if (one) "ran a command on isolated" else "ran commands on isolated",
                .local => {},
            };
            break :blk if (running)
                (if (one) "running a command" else "running commands")
            else if (one) "ran a command" else "ran commands";
        },
        .sessions => if (one) "checked a shell session" else "checked shell sessions",
        .mcp => if (one) "used an MCP tool" else "used MCP tools",
        .web_pages => if (one) "read a web page" else "read web pages",
        .web_searches => try webSearchWorkPhrase(scratch, tally),
        .tool_opens => if (one) "opened a tool" else "opened tools",
        .skill_opens => if (one) "opened a skill" else "opened skills",
        .toolbox_searches => "searched the toolbox",
        .reads => if (one) "read a file" else "read files",
        .output_reads => "read more output",
        .searches => "searched",
        .opens => if (one) "opened a file" else "opened files",
        .other_calls => if (one) "used a tool" else "used tools",
    };
}

/// What the group did with subagents, as its rows say: "started" only above
/// a row that started one, "messaged" above a message to one that already
/// existed, and "waited for" above waits alone, each "-ing" while a row of
/// that kind still runs. `one` counts calls, for the other words.
fn subagentWorkPhrase(tally: StoryTally, one: bool) []const u8 {
    const rows = tally.subagent_rows;
    if (rows.starts > 0) {
        if (rows.starting) return if (rows.starts == 1) "starting a subagent" else "starting subagents";
        return if (rows.starts == 1) "started a subagent" else "started subagents";
    }
    if (rows.messages > 0) {
        if (rows.messaging) return if (rows.messages == 1) "messaging a subagent" else "messaging subagents";
        return if (rows.messages == 1) "messaged a subagent" else "messaged subagents";
    }
    if (tally.subagent_updates > 0) return if (one) "got a subagent update" else "got subagent updates";
    if (rows.onlyWaited()) {
        if (rows.waiting) return if (rows.waitedForOne()) "waiting for a subagent" else "waiting for subagents";
        return if (rows.waitedForOne()) "waited for a subagent" else "waited for subagents";
    }
    return if (one) "used a subagent" else "used subagents";
}

/// Where a web search looked when it kept to no sites.
const whole_web_label = "the web";

/// The argument a web search names what it looks for in.
const web_search_query_argument = "query";

/// The sites a group's web searches kept to: none counted yet, the same
/// sites for every search, which the header names, or the web, once a search
/// kept to none or to other sites.
const WebSearchSite = union(enum) {
    none_yet,
    shared: []const u8,
    the_web,

    /// The sites once one more search, which kept to `sites`, counts.
    fn add(self: WebSearchSite, sites: ?[]const u8) WebSearchSite {
        const named = sites orelse return .the_web;
        return switch (self) {
            .none_yet => .{ .shared = named },
            .shared => |shared| if (std.mem.eql(u8, shared, named)) self else .the_web,
            .the_web => .the_web,
        };
    }
};

/// What a group did with web searches, such as "searched github.com · 4
/// queries": "searching" while one runs, the sites every search kept to or
/// the web, and how many searches it made, when more than one. The text
/// lives in `scratch`.
fn webSearchWorkPhrase(scratch: std.mem.Allocator, tally: StoryTally) ![]const u8 {
    const verb = if (tally.web_searches_running > 0) "searching " else "searched ";
    const sites = switch (tally.web_search_site) {
        .shared => |shared| shared,
        .none_yet, .the_web => whole_web_label,
    };
    const count = if (tally.web_searches > 1) try countNote(scratch, " · ", tally.web_searches, " queries") else "";
    return std.mem.concat(scratch, u8, &.{ verb, sites, count });
}

/// A site a web search can keep to: its host, without "www.", the word a
/// query names it by, for the sites fx knows, and how a row names it.
const SearchSite = struct {
    host: []const u8,
    /// The word a query names the site by alone, such as "github", or null.
    word: ?[]const u8 = null,
    /// "GitHub", or the host, terminal-safe, for a site fx does not know.
    name: []const u8,
};

/// The sites fx names, by host. A site with a word is one a query names by
/// that word alone. npm and PyPI have none: "npm install error" asks about
/// the tool, not a search of its site.
const known_search_sites = [_]SearchSite{
    .{ .host = "github.com", .word = "github", .name = "GitHub" },
    .{ .host = "gitlab.com", .word = "gitlab", .name = "GitLab" },
    .{ .host = "stackoverflow.com", .word = "stackoverflow", .name = "Stack Overflow" },
    .{ .host = "reddit.com", .word = "reddit", .name = "Reddit" },
    .{ .host = "wikipedia.org", .word = "wikipedia", .name = "Wikipedia" },
    .{ .host = "youtube.com", .word = "youtube", .name = "YouTube" },
    .{ .host = "arxiv.org", .word = "arxiv", .name = "arXiv" },
    .{ .host = "news.ycombinator.com", .word = "hackernews", .name = "Hacker News" },
    .{ .host = "pypi.org", .name = "PyPI" },
    .{ .host = "npmjs.com", .name = "npm" },
};

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// The site at `host`, in `scratch`. Null for a host that is only "www.",
/// which names no site.
fn searchSiteAt(scratch: std.mem.Allocator, host: []const u8) !?SearchSite {
    const bare = if (startsWithIgnoreCase(host, "www.")) host["www.".len..] else host;
    if (bare.len == 0) return null;
    for (known_search_sites) |site| if (std.ascii.eqlIgnoreCase(site.host, bare)) return site;
    return .{ .host = bare, .name = try terminalSafeOrSame(scratch, bare) };
}

/// The sites the JSON list `field` of a search's site argument
/// (`tool_presentation.webSearchSiteArgument`) names, each once, in
/// `scratch`. Empty for no list, one that names no site, or one fx cannot
/// read.
fn filterSearchSites(scratch: std.mem.Allocator, field: ?JsonField) ![]const SearchSite {
    const raw = switch (field orelse return &.{}) {
        .array => |raw| raw,
        else => return &.{},
    };
    if (plainSite(raw)) |host| {
        const site = try searchSiteAt(scratch, host) orelse return &.{};
        const one = try scratch.alloc(SearchSite, 1);
        one[0] = site;
        return one;
    }
    if (json_depth.exceeds(raw)) return &.{};
    const hosts = json_decode.parseFromSliceLeaky([]const []const u8, scratch, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var sites: std.ArrayList(SearchSite) = .empty;
    next: for (hosts) |host| {
        const site = try searchSiteAt(scratch, host) orelse continue;
        for (sites.items) |named| if (std.ascii.eqlIgnoreCase(named.host, site.host)) continue :next;
        try sites.append(scratch, site);
    }
    return sites.items;
}

/// The site of the JSON list `raw` when it holds one string of printable
/// ASCII with no escapes, as most lists of sites do, which reads as it is
/// written: the same site as a decode gives, with no decode, since each
/// render reads every search's sites. Null for any other list.
fn plainSite(raw: []const u8) ?[]const u8 {
    const open = skipJsonSpace(raw, 1);
    if (open >= raw.len or raw[open] != '"') return null;
    const end = skipJsonString(raw, open) orelse return null;
    const site = raw[open + 1 .. end - 1];
    if (site.len == 0) return null;
    for (site) |byte| if (byte < 0x20 or byte >= 0x7f or byte == '\\') return null;
    const close = skipJsonSpace(raw, end);
    return if (close + 1 == raw.len and raw[close] == ']') site else null;
}

/// `word` without its quote marks, which are search syntax, in `scratch`.
fn unquotedSearchWord(scratch: std.mem.Allocator, word: []const u8) ![]const u8 {
    const marks = [_][]const u8{ "\"", "“", "”" };
    var quoted = false;
    for (marks) |mark| quoted = quoted or std.mem.find(u8, word, mark) != null;
    if (!quoted) return word;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    next: while (index < word.len) {
        for (marks) |mark| if (std.mem.startsWith(u8, word[index..], mark)) {
            index += mark.len;
            continue :next;
        };
        try out.append(scratch, word[index]);
        index += 1;
    }
    return out.items;
}

/// Whether a query word is search syntax, which a row does not show.
fn isSearchSyntax(word: []const u8) bool {
    return std.mem.eql(u8, word, "OR") or std.mem.eql(u8, word, "AND") or startsWithIgnoreCase(word, "site:");
}

/// Whether a query word names one of `sites`, by its host or its word.
fn namesSearchSite(word: []const u8, sites: []const SearchSite) bool {
    for (sites) |site| {
        if (std.ascii.eqlIgnoreCase(word, site.host)) return true;
        if (site.word) |site_word| if (std.ascii.eqlIgnoreCase(word, site_word)) return true;
    }
    return false;
}

/// The site the words of a query name, when its search names no site in a
/// filter: a `site:` word first, then a site's own word, such as "github".
fn querySearchSite(scratch: std.mem.Allocator, words: []const []const u8) !?SearchSite {
    for (words) |word| if (startsWithIgnoreCase(word, "site:")) {
        if (try searchSiteAt(scratch, std.mem.trimEnd(u8, word["site:".len..], "/"))) |site| return site;
    };
    for (words) |word| for (known_search_sites) |site| if (site.word) |site_word| {
        if (std.ascii.eqlIgnoreCase(word, site_word)) return site;
    };
    return null;
}

/// What a web search looked for, as its rows say it (R6.6).
const WebSearchSubject = struct {
    /// The words of its query, one space apart, terminal-safe, without
    /// quotes, `site:`, OR and AND, and without the site's own host or word
    /// unless the query holds nothing else. Null for a query with no words.
    words: ?[]const u8,
    /// The site it kept to, by name, such as "GitHub" or "GitHub, GitLab":
    /// the sites its filter names, else a `site:` word, else a site's own
    /// word. Null for the whole web.
    site: ?[]const u8,
};

/// The subject of a call, in `scratch`. Null for a call that is not a web
/// search or has no arguments. It reads the query and the sites in one scan.
fn webSearchSubject(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?WebSearchSubject {
    if (!tooling_presentation.isWebSearchName(record.tool_name)) return null;
    const json = record.arguments_json orelse return null;
    const site_argument = tooling_presentation.webSearchSiteArgument(record.tool_name);
    const both = [_][]const u8{ web_search_query_argument, site_argument orelse "" };
    const keys = if (site_argument != null) both[0..] else both[0..1];
    var values: [both.len]?JsonField = @splat(null);
    jsonFields(scratch, json, keys, values[0..keys.len]);
    const query: []const u8 = if (values[0]) |field| switch (field) {
        .string => |text| text,
        else => "",
    } else "";
    var query_words: std.ArrayList([]const u8) = .empty;
    var tokens = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (tokens.next()) |token| {
        const word = try unquotedSearchWord(scratch, token);
        if (word.len > 0) try query_words.append(scratch, word);
    }
    var sites = try filterSearchSites(scratch, values[1]);
    if (sites.len == 0) if (try querySearchSite(scratch, query_words.items)) |site| {
        const one = try scratch.alloc(SearchSite, 1);
        one[0] = site;
        sites = one;
    };
    var kept: std.ArrayList([]const u8) = .empty;
    var plain: std.ArrayList([]const u8) = .empty;
    for (query_words.items) |word| {
        if (isSearchSyntax(word)) continue;
        try plain.append(scratch, word);
        if (!namesSearchSite(word, sites)) try kept.append(scratch, word);
    }
    const shown = if (kept.items.len > 0) kept.items else plain.items;
    var names: std.ArrayList(u8) = .empty;
    for (sites, 0..) |site, index| {
        if (index > 0) try names.appendSlice(scratch, ", ");
        try names.appendSlice(scratch, site.name);
    }
    return .{
        .words = if (shown.len == 0) null else try terminalSafeOrSame(scratch, try std.mem.join(scratch, " ", shown)),
        .site = if (names.items.len == 0) null else names.items,
    };
}

/// A web search as its rows name it: its subject, which names words, a
/// site, or both, and whether it still runs.
const WebSearchCall = struct {
    words: ?[]const u8,
    site: ?[]const u8,
    running: bool,
};

/// The web search a call made, in `scratch`. Null for a call that is not a
/// web search, or one that failed, was denied, or names neither words nor a
/// site, whose row keeps core's words.
fn webSearchCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?WebSearchCall {
    if (!tooling_presentation.isWebSearchName(record.tool_name)) return null;
    if (storyCallFailed(record)) return null;
    const running = if (record.outcome) |outcome| switch (outcome) {
        .completed => false,
        else => return null,
    } else true;
    const subject = try webSearchSubject(scratch, record) orelse return null;
    if (subject.words == null and subject.site == null) return null;
    return .{ .words = subject.words, .site = subject.site, .running = running };
}

/// How a web search's row names it.
const WebSearchRowForm = union(enum) {
    /// A row with no header above it: "Searched GitHub for zig tls".
    lone,
    /// A row under the group's header.
    child: struct {
        /// The row says its verb, as under a header that names other work
        /// too: "Searched zig tls". Under a header that names only web
        /// searches, the row is its words alone.
        verb: bool,
        /// The header names the site every search kept to, so the row does
        /// not; otherwise the row names its own: "zig tls · GitHub".
        sites_in_header: bool,
    },
};

/// A web search row's phrase, its site, which stays when the row is cut,
/// and where the search's words start in the phrase, which a cut keeps one
/// of (`clipAtWordEnd`).
const WebSearchRowText = struct { phrase: []const u8, sites: []const u8, words_start: usize };

/// The text of a row for the web search `call` in `form`, in `scratch`.
fn webSearchRowText(scratch: std.mem.Allocator, call: WebSearchCall, form: WebSearchRowForm) !WebSearchRowText {
    const verb = if (call.running) "Searching " else "Searched ";
    switch (form) {
        .lone => {
            const site = call.site orelse whole_web_label;
            // A search that names only its site, such as `site:github.com`,
            // reads by the site.
            const words = call.words orelse return .{ .phrase = try std.mem.concat(scratch, u8, &.{ verb, site }), .sites = "", .words_start = verb.len };
            const head = try std.mem.concat(scratch, u8, &.{ verb, site, " for " });
            return .{ .phrase = try std.mem.concat(scratch, u8, &.{ head, words }), .sites = "", .words_start = head.len };
        },
        .child => |child| {
            const head = if (child.verb) verb else "";
            const words = call.words orelse return .{ .phrase = try std.mem.concat(scratch, u8, &.{ head, call.site orelse whole_web_label }), .sites = "", .words_start = head.len };
            const named_site = if (child.sites_in_header) null else call.site;
            return .{
                .phrase = try std.mem.concat(scratch, u8, &.{ head, words }),
                .sites = if (named_site) |site| try std.mem.concat(scratch, u8, &.{ " · ", site }) else "",
                .words_start = head.len,
            };
        },
    }
}

/// The sites the web searches of a group's rows kept to, as each row read
/// them this render (`readWebSearches`), so the header reads no call twice.
const SearchSites = struct {
    /// Where each call's site is in `sites`, by the call's entry id.
    at: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    sites: []?[]const u8 = &.{},
};

/// Reads the web search of each row's call, once for the render, which the
/// row's words use, and keeps its site in `read` for the group's header.
fn readWebSearches(scratch: std.mem.Allocator, rows: []StoryRow, read: *SearchSites) !void {
    read.sites = try scratch.alloc(?[]const u8, rows.len);
    try read.at.ensureTotalCapacity(scratch, @intCast(rows.len));
    for (rows, 0..) |*row, index| {
        const record = row.detail orelse continue;
        row.web_search = try webSearchCall(scratch, record);
        if (row.web_search) |call| {
            read.sites[index] = call.site;
            try read.at.put(scratch, record.entry_id, index);
        }
    }
}

/// How the web searches among a group's `rows` name themselves under its
/// header: with no verb when the group holds only web searches, and with no
/// site when `sites_in_header`, the header as drawn names the site every
/// search kept to (`headerNamesSearchSite`).
fn webSearchChildForm(rows: []const StoryRow, sites_in_header: bool) WebSearchRowForm {
    const only_searches = for (rows) |*row| {
        // A row with a search's words is a web search's.
        if (row.web_search != null) continue;
        const record = row.detail orelse break false;
        if (!tooling_presentation.isWebSearchName(record.tool_name)) break false;
    } else true;
    return .{ .child = .{ .verb = !only_searches, .sites_in_header = sites_in_header } };
}

/// Whether a group's drawn `header` names the site every web search kept to,
/// whole, as "searched GitHub": only then do its search rows leave the site
/// out. A header that folds the searches into ", and more", or that a
/// narrow row cuts before the site, does not.
fn headerNamesSearchSite(scratch: std.mem.Allocator, header: []const u8, tally: StoryTally) !bool {
    const site = switch (tally.web_search_site) {
        .shared => |shared| shared,
        .none_yet, .the_web => return false,
    };
    var plain: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < header.len) {
        if (header[index] == 0x1b and index + 1 < header.len and header[index + 1] == '[') {
            index += 2;
            while (index < header.len and !(header[index] >= 0x40 and header[index] <= 0x7e)) index += 1;
            index += 1;
            continue;
        }
        try plain.append(scratch, header[index]);
        index += 1;
    }
    for ([_][]const u8{ "earched ", "earching " }) |verb| {
        const phrase = try std.mem.concat(scratch, u8, &.{ verb, site });
        var from: usize = 0;
        while (std.mem.find(u8, plain.items[from..], phrase)) |at| {
            const end = from + at + phrase.len;
            if (end == plain.items.len or plain.items[end] == ' ' or plain.items[end] == ',') return true;
            from = end;
        }
    }
    return false;
}

/// Where the outermost parenthesis that `text` leaves open, from `from` on,
/// opens, however many closed ones it holds; null when every one closes.
fn firstUnclosedParen(text: []const u8, from: usize) ?usize {
    var depth: usize = 0;
    var outer: ?usize = null;
    for (text[from..], from..) |byte, at| switch (byte) {
        '(' => {
            if (depth == 0) outer = at;
            depth += 1;
        },
        ')' => if (depth > 0) {
            depth -= 1;
        },
        else => {},
    };
    return if (depth > 0) outer else null;
}

/// Words a cut row never ends on, since what they lead to is cut away.
const cut_end_words = [_][]const u8{ "a", "an", "the", "and", "or", "for", "of", "to", "in", "on", "with", "by", "from", "at", "as", "vs", "via", "behind" };

fn isCutEndWord(word: []const u8) bool {
    for (cut_end_words) |small| if (std.ascii.eqlIgnoreCase(word, small)) return true;
    return false;
}

/// `lead`, `body` and `tail` in `cols`, with the body cut at a word end:
/// never inside a word, on a small word, on punctuation, or inside an open
/// parenthesis, and always keeping one of the words that start at
/// `words_start` in the body. A first word too long for the row is cut where
/// the row ends. The tail stays whole, as `clipKeepingTail` keeps it.
fn clipAtWordEnd(scratch: std.mem.Allocator, lead: []const u8, body: []const u8, words_start: usize, tail: []const u8, cols: u16, restyle: []const u8) ![]const u8 {
    const whole = try std.mem.concat(scratch, u8, &.{ lead, body, tail });
    if (display_width.visibleWidthIgnoringAnsi(whole) <= cols) return whole;
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    const lead_width = display_width.visibleWidthIgnoringAnsi(lead);
    const column_cut = clipKeepingTail(scratch, try std.mem.concat(scratch, u8, &.{ lead, body }), tail, cols, restyle);
    if (tail_width * 2 > cols or cols <= tail_width + lead_width + 1) return column_cut;
    const body_cols = cols - tail_width - lead_width - 1;
    var cut = display_width.prefixByWidthIgnoringAnsi(body, body_cols);
    if (cut.len <= words_start) return column_cut;
    if (cut.len < body.len and body[cut.len] != ' ') {
        const space = std.mem.findScalarLast(u8, cut, ' ') orelse return column_cut;
        if (space < words_start) return column_cut;
        cut = cut[0..space];
    }
    // A trim can reach back past the words' start: past a dash right after
    // it, or past the space before it once the parenthesis step cut back to
    // a parenthesis that opens every word. Then no word is left to keep, and
    // the row cuts where it ends.
    while (true) {
        const before = cut.len;
        cut = std.mem.trimEnd(u8, cut, " ,;:-");
        if (cut.len <= words_start) return column_cut;
        if (firstUnclosedParen(cut, words_start)) |open| cut = cut[0..open];
        if (std.mem.findScalarLast(u8, cut, ' ')) |space| {
            if (space >= words_start and isCutEndWord(cut[space + 1 ..])) cut = cut[0..space];
        }
        if (cut.len == before) break;
    }
    return std.mem.concat(scratch, u8, &.{ lead, cut, "…", tail });
}

/// "● Edited a file, ran commands ✓": what the group did, like a short
/// sentence, with no counts; its rows show how much. Edits come first, since
/// they are the change the group made, then the kind of work with the most
/// calls, and a tie goes to the kind earlier in WorkKind. Up to three kinds
/// show, then ", and more". The result mark says how the commands ended.
/// With `collapsed`, for a group whose rows are collapsed, the edits keep the
/// lines they added and removed, and a failure the turn ended on counts,
/// since no row shows them. Returns null when
/// the group has nothing the story can name, so the caller keeps the count
/// summary. The parts live in `scratch`.
fn formatStoryHeader(scratch: std.mem.Allocator, tally: StoryTally, summary: Summary, style: SummaryStyle, collapsed: bool) !?StoryHeader {
    var kinds: std.ArrayList(WorkKind) = .empty;
    for (std.enums.values(WorkKind)) |kind| {
        const amount = workAmount(tally, kind);
        if (amount == 0) continue;
        // Edits stay first; the rest go before the first kind with less work,
        // so equal amounts keep WorkKind's order.
        var at = kinds.items.len;
        if (kind != .edits) {
            while (at > 0 and kinds.items[at - 1] != .edits and workAmount(tally, kinds.items[at - 1]) < amount) at -= 1;
        }
        try kinds.insert(scratch, at, kind);
    }

    var lead: std.Io.Writer.Allocating = .init(scratch);
    try lead.writer.writeAll("● ");
    var parts: std.ArrayList([]const u8) = .empty;
    var lead_says_failed = false;
    // The mark says how the commands ended, so it shows only beside them:
    // not when ", and more" folds them in.
    var mark_shown = true;
    var mark_part: ?usize = null;
    if (kinds.items.len > 0) {
        const first = try workPhrase(scratch, tally, kinds.items[0]);
        try lead.writer.writeByte(std.ascii.toUpper(first[0]));
        try lead.writer.writeAll(first[1..]);
        if (collapsed and kinds.items[0] == .edits) try writeDiffTotals(&lead.writer, tally.diff, style);
        const named = @min(kinds.items.len, header_max_parts);
        for (kinds.items[1..named]) |kind| {
            if (kind == .commands) mark_part = parts.items.len;
            try parts.append(scratch, try std.mem.concat(scratch, u8, &.{ ", ", try workPhrase(scratch, tally, kind) }));
        }
        if (kinds.items.len > named) try parts.append(scratch, ", and more");
        for (kinds.items[named..]) |kind| if (kind == .commands) {
            mark_shown = false;
        };
    } else if (tally.other_failures > 0) {
        try writeCount(&lead.writer, "", tally.other_failures, pluralWord(tally.other_failures, " call failed", " calls failed"));
        lead_says_failed = true;
    } else if (tally.deferred > 0) {
        try lead.writer.writeAll(std.mem.trimEnd(u8, types.context_deferred_tool_status_label, ":"));
    } else {
        return null;
    }

    const runner_note = try tally.mixedRunnerNote(scratch);
    var mark: std.Io.Writer.Allocating = .init(scratch);
    if (mark_shown) {
        if (runner_note.len > 0) try mark.writer.writeAll(runner_note);
        try writeResultMark(&mark.writer, tally, style);
    }
    // A failed call that is not a command was most often the model's own
    // mistake, which it works past, so the header does not count it; its
    // row still says it failed. A collapsed group shows no rows, so its
    // header counts the failures its turn ended on.
    const turn_ending: usize = if (collapsed) tally.turn_ending_failures else 0;
    const failed = if (lead_says_failed) 0 else tally.earlier_command_failures + turn_ending;
    const last_failed: usize = if (tally.last_command_row_failed) 1 else 0;
    // A count that shows counts the last command's failure too, so it
    // matches the failed rows; a last failure alone shows only as the mark.
    const states = try formatHeaderStates(scratch, if (failed > 0) failed + last_failed else 0, summary);
    const states_without_mark = try formatHeaderStates(scratch, failed + last_failed, summary);
    return .{
        .lead = lead.written(),
        .parts = parts.items,
        .mark = mark.written(),
        .mark_part = mark_part,
        .states = if (mark_shown) states else states_without_mark,
        .states_without_mark = states_without_mark,
    };
}

/// " · 1 failed · 2 denied" and the other states a header ends with.
fn formatHeaderStates(scratch: std.mem.Allocator, failed: usize, summary: Summary) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    try appendSegment(&out.writer, failed, "failed");
    try appendSegment(&out.writer, summary.completion_unreported, "unreported");
    try appendSegment(&out.writer, summary.not_executed, "not executed");
    try appendSegment(&out.writer, summary.timed_out, "timed out");
    try appendSegment(&out.writer, summary.denied, "denied");
    try appendSegment(&out.writer, summary.cancelled, "cancelled");
    return out.written();
}

/// Fits a story header to `cols`. Parts that do not fit drop from the end,
/// and " …" says the header goes on, so the first part and the states,
/// failures first, always show; the mark shows while the part that names the
/// commands does. When the first part and states alone are too wide, the
/// first part clips and the states stay; when they would take more than half
/// the row, the header clips from the right like any other summary. The text
/// lives in `scratch`.
fn clipStoryHeader(scratch: std.mem.Allocator, header: StoryHeader, cols: u16) ![]const u8 {
    var kept = header.parts.len;
    while (true) {
        const mark_shows = if (header.mark_part) |part| part < kept else true;
        const line = try std.mem.concat(scratch, u8, &.{
            header.lead,
            try std.mem.concat(scratch, u8, header.parts[0..kept]),
            if (kept < header.parts.len) " …" else "",
            if (mark_shows) header.mark else "",
            if (mark_shows) header.states else header.states_without_mark,
        });
        if (display_width.visibleWidthIgnoringAnsi(line) <= cols) return line;
        if (kept == 0) break;
        kept -= 1;
    }
    const tail = if (header.mark_part == null)
        try std.mem.concat(scratch, u8, &.{ header.mark, header.states })
    else
        header.states_without_mark;
    return clipKeepingTail(scratch, header.lead, tail, cols, "");
}

/// Clips `body` so `tail` still fits after it in `cols`, the way a row keeps
/// its diff counts: a merge note such as " ×3 · passed on the 3rd run" or a
/// result mark stays when a long command clips. When the tail would take more
/// than half the row, the whole line clips from the right like any other.
/// A clip inside a highlight ends in a reset, so `restyle`, the row's own
/// style, comes back before the tail. The text lives in `scratch`.
fn clipKeepingTail(scratch: std.mem.Allocator, body: []const u8, tail: []const u8, cols: u16, restyle: []const u8) ![]const u8 {
    const whole = try std.mem.concat(scratch, u8, &.{ body, tail });
    if (display_width.visibleWidthIgnoringAnsi(whole) <= cols) return whole;
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    if (tail_width * 2 > cols) return try clipSummary(scratch, whole, cols);
    const clipped = try clipSummary(scratch, body, cols - @as(u16, @intCast(tail_width)));
    const reset = std.mem.endsWith(u8, clipped, "\x1b[0m") and !std.mem.endsWith(u8, body, "\x1b[0m");
    return try std.mem.concat(scratch, u8, &.{ clipped, if (reset) restyle else "", tail });
}

/// How a call joins the row of an earlier call that does the same task.
const StoryRowKind = enum {
    /// Its own row.
    single,
    /// The same command again, one call after the other.
    command,
    /// The same shell session: its run, input, and stop.
    session,
    /// Every read of a file in the group, wherever it is: one row that names
    /// each file once.
    read,
    /// Every read of more of an earlier call's saved output in the group,
    /// wherever it is: one row that names each source once, by its short
    /// name.
    more_output,
    /// Every search of one earlier call's saved output in the group,
    /// wherever it is: one row that names the source by its short name and
    /// each search once.
    output_search,
    /// Every fetch of a web page on one host in the group, wherever it is:
    /// one row that names each page once, then the host.
    fetch,
    /// The same subagent: its messages, status, and close.
    subagent,
    /// A subagent wait or status that names no agent, keyed by its action.
    subagent_wait,
    /// Every search with the same tool in the group, wherever it is: one row
    /// that names each pattern once, and a single pattern's folders.
    search,
    /// Every edit or write of the same file in the group, wherever it is: one
    /// row that adds up their counts.
    edit,
    /// Different commands, one after the other, that share a label such as
    /// "Ran" and did not fail: one row that names their steps.
    commands,
    /// Every call of the same MCP tool in the group, wherever it is: one row
    /// that counts them.
    mcp,
    /// Reads of records compaction saved, one right after the other: one row
    /// that counts them (`reopenedRowPhrase`).
    reopened,
};

const StoryIdentity = struct {
    kind: StoryRowKind = .single,
    /// What the calls that share a row have in common. A `.single` row has
    /// none, so its key is empty, except for a cancelled read of saved
    /// output, whose key is what it read (`savedOutputIdentity`).
    key: []const u8 = "",
    /// For an `.edit` row, the path its call named (`fileChangeIdentity`).
    alias: []const u8 = "",
};

const StoryRow = struct {
    entry: TranscriptEntry,
    entry_id: u32,
    detail: ?*const ToolDetailRecord,
    identity: StoryIdentity,
    /// How many calls share the row.
    count: usize = 1,
    /// How many of the calls that share the row failed.
    failures: usize = 0,
    /// The folders a search row looked in, each once, in the order of its
    /// calls; "" for a search that named none.
    search_paths: std.ArrayList([]const u8) = .empty,
    /// The calls of a `.commands` row, in order.
    combined: std.ArrayList(*const ToolDetailRecord) = .empty,
    /// The notice lines of the row's calls, in call order, each once. They stay under the row when a
    /// later call takes over its status, such as a poll of a background run (`addCallNotices`).
    notices: std.ArrayList([]const u8) = .empty,
    /// The files a `.read` row read, or the patterns a `.search` row looked
    /// for, each once, in the order of their first call.
    names: std.ArrayList([]const u8) = .empty,
    /// The counts of an `.edit` row's calls, added up.
    diff: DiffTotals = .{},
    /// How many of an `.edit` row's calls were writes.
    writes: usize = 0,
    /// The paths an `.edit` row's calls named the file by, each once.
    named_paths: std.ArrayList([]const u8) = .empty,
    /// The file an `.edit` row's latest completed call changed, as core
    /// resolved it, which the row's name links to.
    resolved_path: ?[]const u8 = null,
    /// The file each name of a `.read` row was read from, as core resolved
    /// it for the latest completed call that named it, which the name links
    /// to.
    read_links: std.ArrayList(NameLink) = .empty,
    /// Which try the row's latest call was, when the model repeated a call
    /// that failed and this one completed; 0 otherwise.
    tries: usize = 0,
    /// Where the row's latest call is in the transcript's entries.
    status_index: usize = 0,
    /// Whether the row's latest call failed as the last call of a turn that
    /// has ended, so the turn ended on it.
    ends_turn: bool = false,
    /// The shell session a `.commands` row's run started, once a later call
    /// to the session joined the row; "" otherwise.
    session: []const u8 = "",
    /// The row's latest call that returned while its command ran on, which
    /// the first later call to its session joins; null when none did.
    background: ?*const ToolDetailRecord = null,
    /// The server of an MCP row's tool, from the first of its calls' results
    /// that names it; "" while none does.
    mcp_server: []const u8 = "",
    /// An MCP row's server and tool as core named them for the first of its
    /// calls it could (`ToolDetailRecord.mcp_server`); null while it named
    /// none. It wins over `mcp_server` and the alias, which can only guess.
    mcp_tool: ?types.McpToolName = null,
    /// The command the run that started the row's session sent, when the
    /// row's latest call is a later call to that session (sessionLaunchCommand).
    launch_command: ?[]const u8 = null,
    /// Whether the turn of the row's latest call ended, when that call is a
    /// shell check (checkRowPhrase).
    turn_ended: bool = false,
    /// Whether the row's latest call is a message that makes its subagent
    /// (`messageStarts`).
    starts: bool = false,
    /// The messages the group's waits took that this row counts
    /// (`countWaitMessages`).
    received_messages: usize = 0,
    /// How many calls later rows that said the same stood for, which
    /// joinRepeatedRows folded into this one.
    joined_calls: usize = 0,
    /// The web search the row's call made, read once for each render
    /// (`readWebSearches`), or null for a call whose row keeps core's words.
    web_search: ?WebSearchCall = null,
    /// How the row names a web search, once the group's header is known
    /// (`webSearchChildForm`).
    web_search_form: WebSearchRowForm = .lone,
};

/// The name a call adds to a `.read`, `.search`, `.more_output`,
/// `.output_search`, or `.fetch` row: the file's path, the pattern after the
/// search key's tool name, the output's source, the search after the source,
/// or the page's URL after its host.
fn storyRowName(identity: StoryIdentity) ?[]const u8 {
    return switch (identity.kind) {
        .read, .more_output => identity.key,
        .search, .fetch => if (findByte(identity.key, 0)) |at| identity.key[at + 1 ..] else identity.key,
        .output_search => outputSearchQuery(identity.key),
        else => null,
    };
}

/// A name a `.read` row lists, and the file core resolved it to.
const NameLink = struct { name: []const u8, path: []const u8 };

/// The file core resolved a completed call's path to
/// (`ToolDetailRecord.resolved_path`). Null for a call that has not
/// completed, whose path core has not resolved to a file.
fn completedResolvedPath(detail: ?*const ToolDetailRecord) ?[]const u8 {
    const record = detail orelse return null;
    if (record.outcome != .completed) return null;
    return record.resolved_path;
}

/// Sets the file `name` was read from, as the newest call that read it says.
fn setReadLink(links: *std.ArrayList(NameLink), scratch: std.mem.Allocator, name: []const u8, path: []const u8) !void {
    for (links.items) |*link| if (std.mem.eql(u8, link.name, name)) {
        link.path = path;
        return;
    };
    try links.append(scratch, .{ .name = name, .path = path });
}

/// The file core read for `name` in a `.read` row, or null.
fn readLink(row: *const StoryRow, name: []const u8) ?[]const u8 {
    for (row.read_links.items) |link| if (std.mem.eql(u8, link.name, name)) return link.path;
    return null;
}

/// The search tool of a `.search` row's key, which rows for the same tool
/// share.
fn storySearchTool(key: []const u8) []const u8 {
    return if (findByte(key, 0)) |at| key[0..at] else key;
}

/// Whether a row names several files, patterns, sources, searches, or pages,
/// so its text lists them.
fn rowListsNames(row: *const StoryRow) bool {
    return switch (row.identity.kind) {
        .read, .search, .more_output, .output_search, .fetch => row.names.items.len > 1,
        else => false,
    };
}

/// The label a command row's phrase puts before its command, such as "Ran "
/// or "Running ". Null when the phrase does not end with the command.
fn commandRowLabel(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const command = rowCommandDisplay(record) orelse return null;
    const status = try entryStatus(scratch, entry) orelse return null;
    const phrase = try reprojectTruncatedCommandPhrase(scratch, status, record) orelse status;
    return commandPhraseLabel(phrase, command);
}

/// A command record's display as its row's status line shows it: without
/// the blanks after it, which the status line drops, as for a command the
/// model sent with a space after it. Null when the record has none.
fn rowCommandDisplay(record: *const ToolDetailRecord) ?[]const u8 {
    const display = std.mem.trimEnd(u8, record.command_display orelse return null, status_blank_bytes);
    return if (display.len == 0) null else display;
}

/// The label `phrase` puts before `command`, from rowCommandDisplay, such as
/// "Ran " or "Exited 1 ". Null when the phrase does not end with the command.
fn commandPhraseLabel(phrase: []const u8, command: []const u8) ?[]const u8 {
    // A phrase reprojectTruncatedCommandPhrase rebuilt ends with the whole
    // display, blanks included.
    const body = std.mem.trimEnd(u8, phrase, status_blank_bytes);
    if (body.len <= command.len or !std.mem.endsWith(u8, body, command)) return null;
    const label = body[0 .. body.len - command.len];
    return if (label[label.len - 1] == ' ') label else null;
}

/// Strips `"on remote "` or `"on isolated "` from the end of a command row label.
fn baseCommandLabel(label: []const u8) []const u8 {
    for ([_][]const u8{ "on remote ", "on isolated " }) |suffix| {
        if (label.len > suffix.len and std.mem.endsWith(u8, label, suffix) and label[label.len - suffix.len - 1] == ' ') {
            return label[0 .. label.len - suffix.len];
        }
    }
    return label;
}

/// Non-local placement shared by every shell run in `combined`, or null when
/// any run was local/unplaced or the runs used different runners.
fn uniformCombinedPlacement(scratch: std.mem.Allocator, combined: []const *const ToolDetailRecord) ?types.CommandPlacement {
    var seen: ?types.CommandPlacement = null;
    for (combined) |record| {
        if (isSessionFollowUp(scratch, record)) continue;
        const placement = record.command_placement orelse .local;
        if (placement == .local) return null;
        if (seen) |first| {
            if (first != placement) return null;
        } else {
            seen = placement;
        }
    }
    return seen;
}

/// Label for a `.commands` row: preserves `"on remote "` / `"on isolated "`
/// when every shell run in the row used that runner, and falls back to the base
/// verb (`"Ran "`, `"Running "`, `"Still running "`) when mixed or local.
fn combinedCommandRowLabel(scratch: std.mem.Allocator, label: []const u8, combined: []const *const ToolDetailRecord) ![]const u8 {
    const base = baseCommandLabel(label);
    if (ranFamily(base)) {
        if (uniformCombinedPlacement(scratch, combined)) |placement| {
            if (placement.runnerPhrase()) |suffix| {
                return std.mem.concat(scratch, u8, &.{ base, suffix, " " });
            }
        }
    }
    return base;
}

/// Whether a command call joins the row before it as one more step: both
/// share a base label, neither failed, and the row is not a repeat of one command,
/// so a failure, its reason line, and "×3" stay on rows of their own.
fn joinsCommandRow(scratch: std.mem.Allocator, last: *const StoryRow, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !bool {
    if (detail == null or storyCallFailed(detail)) return false;
    switch (last.identity.kind) {
        .commands => {},
        .command => if (last.count != 1 or last.failures != 0 or storyCallFailed(last.detail)) return false,
        else => return false,
    }
    const label = try commandRowLabel(scratch, entry, detail) orelse return false;
    const last_label = try commandRowLabel(scratch, last.entry, last.detail) orelse return false;
    const base_label = baseCommandLabel(label);
    const base_last = baseCommandLabel(last_label);
    // Commands that ran or still run share a row, so a call still running
    // does not show on a row of its own first and then fold into this one
    // when it ends. One that ran does not join a row whose latest command
    // returned while it ran on: the row's label and mark come from its latest
    // call, so the row would say that command ran.
    if (std.mem.eql(u8, base_label, base_last)) return true;
    if (!ranFamily(base_label) or !ranFamily(base_last)) return false;
    return !(std.mem.eql(u8, base_label, "Ran ") and std.mem.eql(u8, base_last, still_running_label ++ " "));
}

/// Whether `label` is what a command's row says while it runs, after its
/// call returned while it ran on, or once it ran. Under joinsCommandRow, two
/// calls with such labels that do not share a row never come to share one
/// as their labels change, so no call shows on a row of its own and then
/// folds into another.
fn ranFamily(label: []const u8) bool {
    return std.mem.eql(u8, label, "Ran ") or std.mem.eql(u8, label, "Running ") or
        std.mem.eql(u8, label, still_running_label ++ " ");
}

/// Whether `a` and `b` name the same file, where one may be the other's end
/// after a "/", such as "src/main.zig" and "/w/src/main.zig".
fn sameFilePath(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    const long, const short = if (a.len > b.len) .{ a, b } else .{ b, a };
    return short.len > 0 and std.mem.endsWith(u8, long, short) and long[long.len - short.len - 1] == '/';
}

/// Whether a call of this tool joins a row by one of its arguments, such as
/// a read by its path or a subagent call by its agent or its wait, so a call
/// whose row is its own was still waiting for that argument.
fn joinsByArgument(record: *const ToolDetailRecord) bool {
    const names = [_][]const u8{ "read_file", "grep_files", "glob_files", "edit_file", "write_file", "subagent" };
    for (names) |name| if (std.mem.eql(u8, record.tool_name, name)) return true;
    return false;
}

/// Whether a streaming call's row would say nothing yet: its arguments
/// still stream in, and its status is a bare verb, such as "Reading" or
/// "Searching", with no target after it. A call that has started keeps its
/// row, whatever its status says.
fn saysNothingYet(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !bool {
    if (!record.streaming or record.outcome != null or storyHasArgs(record)) return false;
    const phrase = std.mem.trim(u8, try entryStatus(scratch, entry) orelse return false, " ");
    return phrase.len > 0 and std.mem.findScalar(u8, phrase, ' ') == null;
}

/// Whether a started call has not said what it does yet: its status is still
/// the bare tool name, such as "edit_file" or "shell", that the transcript
/// writes when a call starts (lifecycleStartLine in
/// src/ui/transcript/runtime.zig), until core's first status line arrives.
fn awaitsStatus(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !bool {
    if (record.outcome != null) return false;
    const phrase = try entryStatus(scratch, entry) orelse return false;
    return std.mem.eql(u8, phrase, record.tool_name);
}

/// The row a running call that does not have the arguments its row depends
/// on yet will most likely join, so it waits there instead of showing on a
/// row of its own that folds away when they arrive: the read row for a read,
/// the row of searches with its tool for a search, the row of its file for
/// an edit or write whose status names it, the latest row of its own tool
/// for a read, search, edit, or write that names nothing yet or a subagent
/// call whose status is a bare verb, the row of its agent for a subagent
/// call whose agent has streamed in, and the row right before it for a
/// command that follows commands. When it ends up on another row, that row
/// is new, so the group only grows. Null when it likely gets its own row.
fn pendingCallRow(scratch: std.mem.Allocator, rows: []StoryRow, entry: TranscriptEntry, record: *const ToolDetailRecord) !?*StoryRow {
    const name = record.tool_name;
    if (std.mem.eql(u8, name, "read_file")) {
        for (rows) |*row| if (row.identity.kind == .read) return row;
    } else if (std.mem.eql(u8, name, "grep_files") or std.mem.eql(u8, name, "glob_files")) {
        for (rows) |*row| if (row.identity.kind == .search and std.mem.eql(u8, storySearchTool(row.identity.key), name)) return row;
    } else if (std.mem.eql(u8, name, "subagent")) {
        // A call whose agent has streamed in, while its message still does,
        // waits in that agent's row. The first call to an agent shows on its
        // own row at the end, so the group only grows.
        if (tooling_presentation.subagentStreamedAgent(record.arguments_json orelse "")) |agent| {
            for (rows) |*row| if (row.identity.kind == .subagent and std.mem.eql(u8, row.identity.key, agent)) return row;
            return null;
        }
        // Otherwise only a bare verb, such as "Managing", says the call's
        // action or agent has not arrived. A status that says more, such as
        // "Subagent working · inspect auth", is its own row's.
        const phrase = std.mem.trim(u8, try entryStatus(scratch, entry) orelse "", " ");
        if (std.mem.findScalar(u8, phrase, ' ') != null) return null;
    } else if (std.mem.eql(u8, name, "edit_file") or std.mem.eql(u8, name, "write_file")) {
        // A status that already names its file, such as "Editing main.zig",
        // waits only in that file's row, so it shows which file it changes.
        const phrase = try entryStatus(scratch, entry) orelse "";
        if (std.mem.findScalar(u8, phrase, ' ')) |space| {
            const target = phrase[space + 1 ..];
            for (rows) |*row| if (row.identity.kind == .edit and sameFilePath(row.identity.key, target)) return row;
            return null;
        }
    }
    if (joinsByArgument(record)) {
        var index = rows.len;
        while (index > 0) {
            index -= 1;
            const row = &rows[index];
            const row_record = row.detail orelse continue;
            // A subagent call joins its agent's row even after a failed
            // call there, such as a retry, so it waits there too.
            if (std.mem.eql(u8, row_record.tool_name, name) and (!storyCallFailed(row.detail) or std.mem.eql(u8, name, "subagent"))) return row;
        }
        return null;
    }
    if (rows.len == 0) return null;
    const last = &rows[rows.len - 1];
    const last_record = last.detail orelse return null;
    if (!std.mem.eql(u8, last_record.tool_name, name) or storyCallFailed(last.detail)) return null;
    return switch (last.identity.kind) {
        .command, .commands => last,
        else => null,
    };
}

/// The steps of a `.commands` row's calls, each once where it last ran, in
/// that order. The newest few show and the older ones are counted before
/// them, so the last step is the newest call's, which may still run.
fn combinedCommandSteps(scratch: std.mem.Allocator, records: []const *const ToolDetailRecord) !ShortCommand {
    var ran: std.ArrayList([]const u8) = .empty;
    for (records) |record| {
        const source = storyCommandArg(scratch, record) orelse record.command_display orelse continue;
        const before = ran.items.len;
        var raw_steps: usize = 0;
        if (!try collectShortSteps(scratch, source, &ran, &raw_steps, 0) or ran.items.len == before) {
            ran.shrinkRetainingCapacity(before);
            try ran.append(scratch, unnamedCommandName((try shortText(scratch, source)).text));
        }
    }
    // Each step once, where it last ran: a walk back keeps the first of each
    // it meets.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var all: std.ArrayList([]const u8) = .empty;
    var index = ran.items.len;
    while (index > 0) {
        index -= 1;
        if ((try seen.getOrPut(scratch, ran.items[index])).found_existing) continue;
        try all.append(scratch, ran.items[index]);
    }
    std.mem.reverse([]const u8, all.items);
    const kept = @min(all.items.len, short_command_max_steps);
    return .{ .steps = all.items[all.items.len - kept ..], .more = 0, .earlier = all.items.len - kept };
}

const link_close = transcript_blocks.link_close;

/// Writes `path` as the path of a file URL: every byte outside the unreserved
/// set and "/" is percent-encoded, so the link carries no control bytes.
fn writeFileUrlPath(writer: *std.Io.Writer, path: []const u8) !void {
    for (path) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~') {
            try writer.writeByte(byte);
        } else {
            const hex = "0123456789ABCDEF";
            try writer.writeAll(&[_]u8{ '%', hex[byte >> 4], hex[byte & 0xf] });
        }
    }
}

fn storyArgInt(scratch: std.mem.Allocator, record: *const ToolDetailRecord, key: []const u8) ?i64 {
    const json = record.arguments_json orelse return null;
    return switch (jsonField(scratch, json, key) orelse return null) {
        .integer => |value| value,
        else => null,
    };
}

fn withoutSuffix(text: []const u8, suffix: []const u8) ?[]const u8 {
    if (text.len <= suffix.len or !std.mem.endsWith(u8, text, suffix)) return null;
    return text[0 .. text.len - suffix.len];
}

fn withoutPrefix(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (text.len <= prefix.len or !std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

/// One way core words a subagent row, and the story's words for it. A lead
/// that starts with `match`, for a `match` that ends with a space, or ends
/// with it, for one that starts with a space, reads as `reads` with the rest
/// of the lead, which names the subagent, in place of its "*". A table, so
/// every wording shares one piece of code.
const SubagentRewording = struct { match: []const u8, reads: []const u8 };

/// How core words a message's row once the message reached its subagent.
const sent_lead = "sent to ";

/// The rows of a message to a subagent, in the order they are tried.
const message_rewordings = [_]SubagentRewording{
    .{ .match = sent_lead, .reads = "Messaged *" },
    .{ .match = " busy; message not sent", .reads = "Couldn't message * (busy)" },
    .{ .match = " failed", .reads = "Couldn't message *" },
    .{ .match = " interrupted", .reads = "Cancelled message to *" },
    .{ .match = " feedback not applied", .reads = "Feedback to * not applied" },
    .{ .match = " feedback queued", .reads = "Sent feedback to *" },
    .{ .match = " feedback applied", .reads = "Sent feedback to *" },
};

/// The rows of a report or a message a subagent sent to main.
const report_rewordings = [_]SubagentRewording{
    .{ .match = "from ", .reads = "Message from *" },
    .{ .match = "report from ", .reads = "Report from *" },
    .{ .match = " completed", .reads = "* finished" },
    .{ .match = " cancelled", .reads = "* was cancelled" },
    .{ .match = " interrupted", .reads = "* was interrupted" },
    .{ .match = " lost", .reads = "* was lost" },
};

/// The first rewording in `rewordings` that fits `lead`, or null. A start
/// may leave no name; an end must leave one.
fn rewordSubagentLead(lead: []const u8, rewordings: []const SubagentRewording) ?SubagentRowParts {
    for (rewordings) |rewording| {
        const match = rewording.match;
        const name = if (match[match.len - 1] == ' ')
            (if (std.mem.startsWith(u8, lead, match)) lead[match.len..] else null)
        else
            withoutSuffix(lead, match);
        if (name) |agent| {
            const star = findByte(rewording.reads, '*').?;
            return .{ .before = rewording.reads[0..star], .names = agent, .after = rewording.reads[star + 1 ..] };
        }
    }
    return null;
}

/// A subagent row's phrase in three parts: what comes before the agent
/// names, the names, one or several joined with ", ", and what follows them.
/// The parts together are the phrase; only `names` takes agent colors.
const SubagentRowParts = struct {
    before: []const u8,
    names: []const u8 = "",
    after: []const u8 = "",

    fn plain(self: SubagentRowParts, scratch: std.mem.Allocator) ![]const u8 {
        if (self.names.len == 0 and self.after.len == 0) return self.before;
        return std.mem.concat(scratch, u8, &.{ self.before, self.names, self.after });
    }

    /// The phrase with each agent name in its theme color, then `restyle`,
    /// the style around the phrase, so the text after a name keeps its
    /// color. A theme with no agent colors leaves the phrase as `plain`
    /// writes it, byte for byte.
    fn styled(self: SubagentRowParts, scratch: std.mem.Allocator, restyle: []const u8) ![]const u8 {
        const theme = shared_theme.current();
        var any = false;
        var check = std.mem.splitSequence(u8, self.names, ", ");
        while (check.next()) |name| if (agentNameStyle(theme, name).len > 0) {
            any = true;
            break;
        };
        if (!any) return self.plain(scratch);
        var out: std.Io.Writer.Allocating = .init(scratch);
        writeStyledAgentNames(&out.writer, theme, self, restyle) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};

/// The color of the agent called `name`, or "" for text that is not an
/// agent's name, such as "subagents", a cut name ("buil..."), or "a
/// subagent", and for a theme that sets no agent colors.
fn agentNameStyle(theme: shared_theme.Theme, name: []const u8) []const u8 {
    if (!subagent_domain.validAgentName(name)) return "";
    return shared_theme.agentStyle(theme, name);
}

fn writeStyledAgentNames(writer: *std.Io.Writer, theme: shared_theme.Theme, parts: SubagentRowParts, restyle: []const u8) std.Io.Writer.Error!void {
    try writer.writeAll(parts.before);
    var names = std.mem.splitSequence(u8, parts.names, ", ");
    var first = true;
    while (names.next()) |name| {
        if (!first) try writer.writeAll(", ");
        first = false;
        const open = agentNameStyle(theme, name);
        if (open.len == 0) {
            try writer.writeAll(name);
            continue;
        }
        try writer.writeAll(open);
        try writer.writeAll(name);
        try writer.writeAll(shared_theme.closingFor(open));
        try writer.writeAll(restyle);
    }
    try writer.writeAll(parts.after);
}

/// `lead` split around `agent`, the name the call's arguments give, where
/// the lead starts or ends with it or is it, as in "reviewer working" or
/// "Denied reviewer"; otherwise the whole lead names no agent.
fn namedLeadParts(lead: []const u8, agent: ?[]const u8) SubagentRowParts {
    const name = agent orelse return .{ .before = lead };
    if (std.mem.eql(u8, lead, name)) return .{ .before = "", .names = lead };
    if (lead.len > name.len and std.mem.startsWith(u8, lead, name) and lead[name.len] == ' ')
        return .{ .before = "", .names = lead[0..name.len], .after = lead[name.len..] };
    if (lead.len > name.len and std.mem.endsWith(u8, lead, name) and lead[lead.len - name.len - 1] == ' ')
        return .{ .before = lead[0 .. lead.len - name.len], .names = lead[lead.len - name.len ..] };
    return .{ .before = lead };
}

/// subagentRowPhrase's phrase, in parts, so the row can color the agent
/// names in it. Core's text, which sessions save and `fx ask` and ACP
/// print, stays plain; only this row adds color.
fn subagentRowPhraseParts(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, started: bool) !?SubagentRowParts {
    if (!std.mem.eql(u8, record.tool_name, "subagent")) return null;
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    if (lead.len == 0) return null;
    const action = storyArgString(scratch, record, "action");
    const agent = storyArgString(scratch, record, "agent");
    if (action) |name| if (std.mem.eql(u8, name, "message")) {
        if (started and std.mem.startsWith(u8, lead, sent_lead)) return .{ .before = "Started ", .names = lead[sent_lead.len..] };
        if (rewordSubagentLead(lead, &message_rewordings)) |ended| return ended;
        // Core says "Managing reviewer" while the message streams and
        // "reviewer working" while it runs.
        if (record.outcome == null) return try runningSubagentParts(scratch, phrase, record, started) orelse namedLeadParts(lead, agent);
        return namedLeadParts(lead, agent);
    };
    // A call whose arguments still stream in, once it names its agent.
    if (action == null and record.outcome == null and !record.subagent_report) {
        if (try runningSubagentParts(scratch, phrase, record, started)) |running| return running;
    }
    // A report or a message a subagent sent to main, which carries no
    // arguments. Its other rows start with the subagent's name, as
    // "reviewer failed" does.
    if (action == null) return rewordSubagentLead(lead, &report_rewordings) orelse
        namedLeadParts(lead, lead[0 .. findByte(lead, ' ') orelse lead.len]);
    if (stoppedWaitNames(scratch, record, lead)) |names| return .{ .before = "Stopped waiting for ", .names = names };
    // A wait, status, stop, or close leads with its verb, which takes a
    // capital like "Ran" and "Read".
    const verbs = [_][]const u8{ "waited ", "waiting ", "checked ", "checking ", "stopped ", "stopping ", "closed ", "closing ", "couldn't " };
    for (verbs) |verb| if (std.mem.startsWith(u8, lead, verb)) {
        const capital = try scratch.dupe(u8, lead);
        capital[0] = std.ascii.toUpper(capital[0]);
        // What follows the verb names the agent, or the agents a wait or
        // status lists: "for reviewer, tester", "couldn't stop reviewer".
        var target = capital[verb.len..];
        for ([_][]const u8{ "wait for ", "check ", "stop ", "close ", "for " }) |word| {
            if (std.mem.startsWith(u8, target, word)) {
                target = target[word.len..];
                break;
            }
        }
        // A call that concerns every subagent says "subagents" when its host
        // listed none.
        const unlisted = std.mem.eql(u8, target, "subagents") and
            !(agent != null and std.mem.eql(u8, agent.?, "subagents"));
        if (unlisted) return .{ .before = capital };
        return .{ .before = capital[0 .. capital.len - target.len], .names = target };
    };
    // Core's status while the call streams, "Managing reviewer". A call that
    // names no agent, such as a status check of every subagent, keeps core's
    // bare "Managing" from its stream's end until it runs, so it reads as core
    // words it once it runs.
    if (record.outcome == null) {
        if (try runningSubagentParts(scratch, phrase, record, started)) |running| return running;
        if (std.mem.findScalar(u8, lead, ' ') == null) if (try activeSubagentLead(scratch, record)) |active| return .{ .before = active };
    }
    return namedLeadParts(lead, agent);
}

/// Core's words for a `subagent` call while it runs, such as "Checking
/// subagents", with a capital. Null until its arguments parse and name an
/// action core words that way.
fn activeSubagentLead(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const call: types.ToolCall = .{ .id = "", .name = record.tool_name, .arguments_json = record.arguments_json orelse return null };
    const action = try tooling_presentation.subagentAction(scratch, call, .active) orelse return null;
    if (action.label.len == 0) return null;
    action.label[0] = std.ascii.toUpper(action.label[0]);
    return action.label;
}

/// The verb a `subagent` call that names an agent reads with while its
/// arguments stream in, by its action, as core words the call once it runs
/// (`action_words` in src/core/tooling/tool_presentation.zig). A message's
/// verb depends on whether it starts its subagent, so it is not here.
const streaming_subagent_verbs = [_]struct { action: []const u8, verb: []const u8 }{
    .{ .action = "wait", .verb = "Waiting for " },
    .{ .action = "status", .verb = "Checking " },
    .{ .action = "stop", .verb = "Stopping " },
    .{ .action = "close", .verb = "Closing " },
};

/// What a `subagent` call that has not ended does, and to which agent.
const RunningSubagentCall = struct { action: []const u8, agent: []const u8 };

/// What a `subagent` call that has not ended does, from its arguments, also
/// while they still stream in, or, while its record holds none, the agent
/// its status names (`streamingStatusAgent`). A call that names no action
/// yet reads as a message, which it most likely is. Null until it names its
/// agent.
fn runningSubagentCall(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) ?RunningSubagentCall {
    const agent = if (record.arguments_json) |json|
        storyArgString(scratch, record, "agent") orelse tooling_presentation.subagentStreamedAgent(json) orelse return null
    else
        streamingStatusAgent(phrase) orelse return null;
    const action = storyArgString(scratch, record, "action") orelse
        tooling_presentation.subagentStreamedAction(record.arguments_json orelse "") orelse "message";
    return .{ .action = action, .agent = agent };
}

/// The row of a `subagent` call that has not ended: "Starting scout" or
/// "Messaging scout" for a message, and "Waiting for scout" and the like
/// for the others. Null until the call names its agent.
fn runningSubagentParts(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, started: bool) !?SubagentRowParts {
    const call = runningSubagentCall(scratch, phrase, record) orelse return null;
    const verb = if (std.mem.eql(u8, call.action, "message"))
        (if (started) "Starting " else "Messaging ")
    else for (streaming_subagent_verbs) |entry| {
        if (std.mem.eql(u8, entry.action, call.action)) break entry.verb;
    } else return null;
    return .{ .before = verb, .names = try terminalSafeText(scratch, call.agent) };
}

/// The agent a streaming `subagent` call's status names, as core writes it
/// once the agent has streamed in, "Managing reviewer": the one word after
/// the verb. Null for any other status, such as "Subagent working · inspect
/// auth".
fn streamingStatusAgent(phrase: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, phrase, " \t\r\n");
    const space = std.mem.findScalar(u8, trimmed, ' ') orelse return null;
    const name = trimmed[space + 1 ..];
    if (name.len == 0 or std.mem.findAny(u8, name, " \t") != null) return null;
    return name;
}

/// What a message's saved result says when it made its subagent, in a
/// session saved before its host marked that (D101). The result says it only
/// when other subagents were idle or the user had closed one of that name
/// (`writeStarted` in src/core/subagent/tool_host.zig).
const new_subagent_result_marker = "starts with no history";

/// Whether a `subagent` call is a message that makes its subagent. An ended
/// call knows: its host said so (D101), or its saved result did. A call that
/// still runs or streams starts one when no earlier call in the transcript
/// left a subagent of that name open. That guess misses a subagent the
/// transcript no longer holds, after a compaction, or one the user closed in
/// the agent list; the call's end corrects it.
fn messageStarts(scratch: std.mem.Allocator, details: []const ToolDetailRecord, entry: TranscriptEntry, detail: ?*const ToolDetailRecord) !bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    if (record.subagent_started) return true;
    if (record.outcome != null) {
        const result = record.result orelse return false;
        return record.outcome == .completed and std.mem.find(u8, result, new_subagent_result_marker) != null;
    }
    const call = runningSubagentCall(scratch, try entryStatus(scratch, entry) orelse "", record) orelse return false;
    if (!std.mem.eql(u8, call.action, "message")) return false;
    return !subagentOpenBefore(scratch, details, record.entry_id, call.agent);
}

/// Whether the transcript shows a subagent named `agent` open before the
/// call at entry `before`: the latest earlier call of main's that ran and
/// names it is a message, not a close.
fn subagentOpenBefore(scratch: std.mem.Allocator, details: []const ToolDetailRecord, before: u32, agent: []const u8) bool {
    var latest_entry_id: ?u32 = null;
    var open = false;
    for (details) |*earlier| {
        if (earlier.entry_id >= before or earlier.outcome != .completed) continue;
        if (!std.mem.eql(u8, earlier.tool_name, "subagent") or earlier.subagent_report) continue;
        // Most calls name another agent; a quick look skips them unparsed.
        const json = earlier.arguments_json orelse continue;
        if (std.mem.find(u8, json, agent) == null) continue;
        const action = storyArgString(scratch, earlier, "action") orelse continue;
        const leaves_open = if (std.mem.eql(u8, action, "message"))
            true
        else if (std.mem.eql(u8, action, "close"))
            false
        else
            continue;
        const matches = switch (subagentTarget(scratch, earlier)) {
            .named => |named| std.mem.eql(u8, named, agent),
            .many => |agents| !leaves_open and blk: {
                for (agents) |name| if (std.mem.eql(u8, name, agent)) break :blk true;
                break :blk false;
            },
            .none, .unknown => false,
        };
        if (!matches) continue;
        if (latest_entry_id) |latest| if (earlier.entry_id < latest) continue;
        latest_entry_id = earlier.entry_id;
        open = leaves_open;
    }
    return open;
}

/// The saved output a `read_tool_result` call reads more of, by a byte
/// range or from its start, as core reads the request, or null for any other
/// call or request: a search of an output or of the conversation, a saved
/// record, or saved images. The handle lives in `scratch`.
fn moreOutputHandle(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return null;
    return try read_tool_result_presentation.rangeReadHandle(scratch, record.arguments_json orelse return null);
}

/// The tool detail that saved each output, by its handle: a stored result, a
/// command's saved output, or its log. Built once per projection, so a row
/// that reads more of an output finds the call that saved it at once. The
/// keys are slices of the details.
const OutputSources = std.StringHashMapUnmanaged(usize);

fn collectOutputSources(alloc: std.mem.Allocator, details: []const ToolDetailRecord, checkpoint: ?*build_checkpoint.BuildCheckpoint) !OutputSources {
    var sources: OutputSources = .empty;
    errdefer sources.deinit(alloc);
    for (details, 0..) |record, index| {
        try build_checkpoint.tick(checkpoint);
        if (record.result_handle) |handle| try sources.put(alloc, handle, index);
        if (record.command_artifact_handle) |handle| try sources.put(alloc, handle, index);
        if (record.command_output_replay) |replay| switch (replay) {
            .available => |descriptor| try sources.put(alloc, descriptor.handle, index),
            .unavailable => {},
        };
    }
    return sources;
}

const more_output_marker = "more output from ";

/// The earlier call that a read of more output names, as core's phrase says
/// it: the text after "more output from ". Null when the phrase names none.
fn moreOutputSource(phrase: []const u8) ?[]const u8 {
    const at = std.mem.find(u8, phrase, more_output_marker) orelse return null;
    const source = std.mem.trim(u8, phrase[at + more_output_marker.len ..], " ");
    return if (source.len == 0) null else source;
}

/// The parts of a fetch's URL as `url_reader` reads them, so a row names
/// the host the fetch reads and no other. Null when it cannot read the URL.
fn readUrl(url: []const u8) ?url_reader.Url {
    return switch (url_reader.read(url)) {
        .url => |parts| parts,
        .unreadable => null,
    };
}

/// A web page's host, such as "example.com" for "https://example.com/a".
fn urlHost(url: []const u8) ?[]const u8 {
    return (readUrl(url) orelse return null).host_and_port;
}

/// A file's name, without the folders before it.
fn pathFileName(path: []const u8) ?[]const u8 {
    const name = std.Io.Dir.path.basenamePosix(std.mem.trimEnd(u8, path, "/"));
    return if (name.len > 0) name else null;
}

/// A saved output's source in full and by its short name, from the call that
/// saved it: a command and its short form, a file's path and its name, or a
/// web page and its host. Null when the call names none of these.
const OutputSourceName = struct { full: []const u8, short: []const u8 };

fn outputSourceName(scratch: std.mem.Allocator, source: *const ToolDetailRecord) !?OutputSourceName {
    if (isShellCommandCall(scratch, source)) {
        const command = storyCommandArg(scratch, source) orelse source.command_display orelse return null;
        const trimmed = std.mem.trim(u8, command, " \t\r\n");
        return .{ .full = trimmed, .short = try shortCommand(scratch, command) orelse trimmed };
    }
    if (storyArgString(scratch, source, "path")) |path| return .{ .full = path, .short = pathFileName(path) orelse return null };
    if (storyArgString(scratch, source, "url")) |url| return .{ .full = url, .short = urlHost(url) orelse return null };
    return null;
}

/// The source core's phrase names, in full and by its short name, when no
/// call in the transcript saved the output. Null when core cut the source
/// short, since the end it cut off is what tells sources apart.
fn phraseSourceName(scratch: std.mem.Allocator, source: []const u8, handle: []const u8) !?OutputSourceName {
    if (std.mem.endsWith(u8, source, "...") or std.mem.endsWith(u8, source, "\u{2026}")) return null;
    if (command_replay_store.isReplayHandle(handle)) return .{ .full = source, .short = try shortCommand(scratch, source) orelse source };
    if (urlHost(source)) |host| return .{ .full = source, .short = host };
    return .{ .full = source, .short = pathFileName(source) orelse source };
}

/// The source of the saved output `handle` names: the call in the transcript
/// that saved it, else `phrase_source`, the source core's row names. Null
/// when neither names one.
fn savedOutputName(
    scratch: std.mem.Allocator,
    handle: []const u8,
    phrase_source: ?[]const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !?OutputSourceName {
    if (output_sources.get(handle)) |index| if (try outputSourceName(scratch, &details[index])) |name| return name;
    return try phraseSourceName(scratch, phrase_source orelse return null, handle);
}

const searched_output_marker = " output for ";

/// The source core's row of a search of saved output names, as in "Searched
/// zig build test output for "FAIL"": the text between its verb and
/// `quoted_query`. Null when the row names none, as while the call streams
/// in, or names only `noun`, as for an output no call names.
fn searchedOutputSource(phrase: []const u8, noun: []const u8, quoted_query: []const u8) ?[]const u8 {
    const before_query = withoutSuffix(phrase, quoted_query) orelse return null;
    const lead = withoutSuffix(before_query, searched_output_marker) orelse return null;
    const space = findByte(lead, ' ') orelse return null;
    const source = lead[space + 1 ..];
    if (source.len == 0 or std.mem.eql(u8, source, noun)) return null;
    return source;
}

/// A read of an earlier call's saved output joins the group's row for what
/// it does with that output: reads of more of it share the row of such
/// reads, which names each source once, and searches of it share the row of
/// its source, which names each search once. A source goes by its short
/// name. Each key starts with the source in full and a 0 byte, so two files
/// of the same name in two folders stay apart. A call still streaming in
/// joins its row once its arguments are whole. A read that failed, was
/// denied, or was cancelled keeps its own row, as a file read does, and a
/// cancelled one's key is what it read, as the row it would have joined
/// names it.
fn savedOutputIdentity(
    scratch: std.mem.Allocator,
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
    inner: StoryIdentity,
) !StoryIdentity {
    const record = detail orelse return inner;
    if (storyCallFailed(detail)) return inner;
    const cancelled = record.outcome == .cancelled;
    if (record.outcome) |outcome| if (outcome != .completed and !cancelled) return inner;
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return inner;
    const arguments_json = record.arguments_json orelse return inner;
    const shared = try sharedSavedOutputIdentity(scratch, try entryStatus(scratch, entry) orelse "", arguments_json, details, output_sources) orelse return inner;
    if (cancelled) return .{ .key = try savedOutputRowTarget(scratch, shared) };
    return shared;
}

/// The row a read of saved output shares with the group's other reads of
/// it, from core's row `phrase` and the call's arguments. Null for a read of
/// anything else, such as a record.
fn sharedSavedOutputIdentity(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    arguments_json: []const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !?StoryIdentity {
    if (try read_tool_result_presentation.rangeReadHandle(scratch, arguments_json)) |handle| {
        const name = try savedOutputName(scratch, handle, moreOutputSource(phrase), details, output_sources) orelse return null;
        return .{ .kind = .more_output, .key = try std.mem.concat(scratch, u8, &.{ name.full, "\x00", name.short }) };
    }
    const search = try read_tool_result_presentation.outputSearch(scratch, arguments_json) orelse return null;
    const noun = read_tool_result_presentation.savedOutputNoun(search.handle);
    const output = try searchedOutputName(scratch, search.handle, searchedOutputSource(phrase, noun, search.quoted_query), details, output_sources);
    return .{ .kind = .output_search, .key = try std.mem.concat(scratch, u8, &.{ output.full, "\x00", output.short, "\x00", try rowQuotedQuery(scratch, search.quoted_query) }) };
}

/// A web search's saved results, since the search tool's name is fx's own.
const web_results_label = "web results";

const output_search_marker = " for ";

/// The output a row of searches looks in, in full and as the row names it,
/// such as "github.com output" or "web results". An output no call names
/// goes by its handle in full, so two such outputs stay apart.
fn searchedOutputName(
    scratch: std.mem.Allocator,
    handle: []const u8,
    phrase_source: ?[]const u8,
    details: []const ToolDetailRecord,
    output_sources: *const OutputSources,
) !OutputSourceName {
    if (output_sources.get(handle)) |index| {
        const tool = details[index].tool_name;
        if (tooling_presentation.isWebSearchName(tool)) return .{ .full = handle, .short = web_results_label };
    }
    const name = try savedOutputName(scratch, handle, phrase_source, details, output_sources) orelse
        OutputSourceName{ .full = handle, .short = read_tool_result_presentation.savedOutputNoun(handle) };
    return .{ .full = name.full, .short = try std.mem.concat(scratch, u8, &.{ name.short, " output" }) };
}

/// Core quotes a search in straight quotes (`quotedQuery` in
/// src/core/tooling/read_tool_result_presentation.zig). One that holds a
/// straight quote goes in curly quotes, so its own quotes stay apart from
/// the row's.
fn rowQuotedQuery(scratch: std.mem.Allocator, quoted_query: []const u8) ![]const u8 {
    if (quoted_query.len < 2) return quoted_query;
    const query = quoted_query[1 .. quoted_query.len - 1];
    if (findByte(query, '"') == null) return quoted_query;
    return std.mem.concat(scratch, u8, &.{ "\u{201C}", query, "\u{201D}" });
}

/// What a `.more_output` row shows for a source, or a `.output_search` row
/// for its output, after the first 0 byte in its key.
fn moreOutputShortName(key: []const u8) []const u8 {
    const source = outputSearchSource(key);
    return if (findByte(source, 0)) |at| source[at + 1 ..] else source;
}

/// The part of a `.output_search` key that searches of one output share:
/// the output's source in full, a 0 byte, and the row's name for the output
/// (`searchedOutputName`). The whole key for any other key.
fn outputSearchSource(key: []const u8) []const u8 {
    const first = findByte(key, 0) orelse return key;
    const second = std.mem.findScalarPos(u8, key, first + 1, 0) orelse return key;
    return key[0..second];
}

/// The search a `.output_search` key names, after its source.
fn outputSearchQuery(key: []const u8) []const u8 {
    const source = outputSearchSource(key);
    return if (source.len < key.len) key[source.len + 1 ..] else "";
}

const SavedReadWords = struct { verb: []const u8, target: []const u8 };

/// The words core names a read of saved output with, from its arguments: its
/// verb for whether it still runs, such as "Searching", "Searched", or
/// "Cancelled", and what it reads when no call names the output, such as
/// "more output". Null for a call that failed or was denied, whose row core
/// words, and for arguments that name no request.
fn savedReadWords(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?SavedReadWords {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result") or storyCallFailed(record)) return null;
    const State = enum { running, done, cancelled };
    const state: State = if (record.outcome) |outcome| switch (outcome) {
        .completed => .done,
        .cancelled => .cancelled,
        else => return null,
    } else .running;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch, record.arguments_json orelse return null, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object) return null;
    const words = read_tool_result_presentation.presentation(parsed.object) orelse return null;
    const verb = switch (state) {
        .running => words.action_label,
        .done => words.completed_action_label,
        .cancelled => cancelled_label,
    };
    return .{ .verb = verb, .target = words.label_arg_default };
}

/// The verb a row of reads of saved output leads with: its newest call's,
/// as that call's own row would say it, else `fallback`.
fn savedReadVerb(scratch: std.mem.Allocator, row: *const StoryRow, fallback: []const u8) ![]const u8 {
    const record = row.detail orelse return fallback;
    const words = try savedReadWords(scratch, record) orelse return fallback;
    return words.verb;
}

/// "Searched github.com output for ": what a row of searches of one saved
/// output says before the searches.
fn outputSearchHead(scratch: std.mem.Allocator, verb: []const u8, key: []const u8) ![]const u8 {
    return std.mem.concat(scratch, u8, &.{ verb, " ", try terminalSafeText(scratch, moreOutputShortName(key)), output_search_marker });
}

/// What a row of reads of saved output names after its verb, such as
/// "github.com output for "npx"" or "more output from SKILL.md".
fn savedOutputRowTarget(scratch: std.mem.Allocator, identity: StoryIdentity) ![]const u8 {
    const source = try terminalSafeText(scratch, moreOutputShortName(identity.key));
    return switch (identity.kind) {
        .output_search => std.mem.concat(scratch, u8, &.{ source, output_search_marker, outputSearchQuery(identity.key) }),
        else => std.mem.concat(scratch, u8, &.{ more_output_marker, source }),
    };
}

/// A read of saved output in its finished row's words from the moment its
/// arguments arrive: its verb for whether it still runs, then what it reads,
/// with the source by its short name, such as "Searching github.com output
/// for "npx"", "Read more output from SKILL.md", or "Cancelled github.com
/// output for "npx"". Core's row names the call's handle while the call
/// streams in. A reopened record's row says what its saved call did
/// (`reopenedRowPhrase`). Null for any other row.
fn savedReadRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (try reopenedRowPhrase(scratch, row)) |phrase| return phrase;
    const words = try savedReadWords(scratch, record) orelse return null;
    const target = switch (row.identity.kind) {
        .more_output, .output_search => try savedOutputRowTarget(scratch, row.identity),
        .single => if (row.identity.key.len > 0) row.identity.key else words.target,
        else => return null,
    };
    return try std.mem.concat(scratch, u8, &.{ words.verb, " ", target });
}

/// A call that reopens a record compaction saved, by its ID, a search of it,
/// or a later page, and the record's ID, such as "T51".
const ReopenedCall = struct { phrase: []const u8, id: []const u8 };

/// A reopened record as its row names it while no saved call does.
fn reopenedRecordNoun(kind: read_tool_result_presentation.OpenedRecordId.Kind) []const u8 {
    return switch (kind) {
        .tool_call => "an earlier tool call",
        .turn => "an earlier turn",
        .compaction => "an earlier summary",
    };
}

/// What a saved call did, from the record a later call reopened (D105), in
/// the short forms its own row uses: "read of client.rs", "search for
/// "ws.ping"", or "run of git log". Null when the target names nothing a row
/// can show, such as a path with no file name. Terminal-safe.
fn reopenedCallWords(scratch: std.mem.Allocator, saved: types.OpenedRecord) !?[]const u8 {
    const target = saved.target;
    return switch (saved.kind) {
        .read => try reopenedFileWords(scratch, "read of ", target),
        .edit => try reopenedFileWords(scratch, "edit of ", target),
        .write => try reopenedFileWords(scratch, "write of ", target),
        .search => try std.mem.concat(scratch, u8, &.{
            "search for ",
            try rowQuotedQuery(scratch, try std.mem.concat(scratch, u8, &.{ "\"", try terminalSafeText(scratch, target), "\"" })),
        }),
        .run => try std.mem.concat(scratch, u8, &.{ "run of ", try shortCommand(scratch, target) orelse try terminalSafeText(scratch, target) }),
        .fetch => try std.mem.concat(scratch, u8, &.{ "fetch of ", try fetchTargetText(scratch, target) }),
        .mcp => try std.mem.concat(scratch, u8, &.{ "use of ", try mcpToolWords(scratch, target, "") orelse unnamed_mcp_tool }),
    };
}

/// "read of client.rs": what a saved call did to a file, by the file's name.
/// Null for a path with no file name.
fn reopenedFileWords(scratch: std.mem.Allocator, action: []const u8, path: []const u8) !?[]const u8 {
    const name = pathFileName(path) orelse return null;
    return try std.mem.concat(scratch, u8, &.{ action, try terminalSafeText(scratch, name) });
}

/// A `read_tool_result` call that reopens a saved record, in its own row's
/// words: "Reopened earlier read of client.rs" when core named the saved
/// call, else "Reopened an earlier tool call", "an earlier turn", or "an
/// earlier summary"; "Reopening …" while it runs, "Couldn't reopen …" when it
/// failed, and "Cancelled reopening …". Only Ctrl+O names the record's ID.
/// Null for any other call, and for one denied or held, whose row core words.
fn reopenedCall(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?ReopenedCall {
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result")) return null;
    const opened = try read_tool_result_presentation.openedRecordId(scratch, record.arguments_json orelse return null) orelse return null;
    const noun = reopenedRecordNoun(opened.kind);
    const phrase = if (storyCallFailed(record))
        try std.mem.concat(scratch, u8, &.{ "Couldn't reopen ", noun })
    else if (record.outcome) |outcome| switch (outcome) {
        .completed => named: {
            if (opened.kind == .tool_call) if (record.opened_record) |saved| if (try reopenedCallWords(scratch, saved)) |words| {
                break :named try std.mem.concat(scratch, u8, &.{ "Reopened earlier ", words });
            };
            break :named try std.mem.concat(scratch, u8, &.{ "Reopened ", noun });
        },
        .cancelled => try std.mem.concat(scratch, u8, &.{ cancelled_label, " reopening ", noun }),
        else => return null,
    } else try std.mem.concat(scratch, u8, &.{ "Reopening ", noun });
    return .{ .phrase = phrase, .id = opened.id };
}

/// A reopened record's row: its call's words (`reopenedCall`), or for reads
/// of records next to each other, which share one row, how many there are.
/// Null for any other row.
fn reopenedRowPhrase(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (row.identity.kind == .reopened and row.count > 1) {
        if (record.outcome == null) return try countNote(scratch, "Re-reading ", row.count, " earlier results");
        return try countNote(scratch, "Re-read ", row.count, " earlier results from before compaction");
    }
    return if (try reopenedCall(scratch, record)) |call| call.phrase else null;
}

/// Reads of records compaction saved share one row with the read right
/// before them when it reads one too, so a run of them shows as one row
/// (`reopenedRowPhrase`). One that failed, was denied, or was cancelled keeps
/// its own row, so what happened to it shows.
fn reopenedRecordIdentity(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    const record = detail orelse return identity;
    if (!std.mem.eql(u8, record.tool_name, "read_tool_result") or storyCallFailed(detail)) return identity;
    if (record.outcome) |outcome| if (outcome != .completed) return identity;
    _ = try read_tool_result_presentation.openedRecordId(scratch, record.arguments_json orelse return identity) orelse return identity;
    return .{ .kind = .reopened };
}

const fetch_host_separator = " · ";

/// The verb a row's phrase opens with, such as "Fetched" or "Failed". Null
/// for a phrase with nothing after its verb, or `fx ask`'s "Failed: …".
fn phraseVerb(phrase: []const u8) ?[]const u8 {
    const space = findByte(phrase, ' ') orelse return null;
    if (space == 0 or space + 1 == phrase.len) return null;
    for (phrase[0..space]) |byte| if (!std.ascii.isAlphabetic(byte)) return null;
    return phrase[0..space];
}

/// A `web_fetch` call's `url`, or for a call without one, such as a toolbox
/// run whose arguments still stream in or one that failed before it started,
/// the URL core's row names after its verb.
fn fetchedUrl(scratch: std.mem.Allocator, entry: TranscriptEntry, record: *const ToolDetailRecord) !?[]const u8 {
    if (!std.mem.eql(u8, record.tool_name, "web_fetch")) return null;
    if (storyArgString(scratch, record, "url")) |url| return std.mem.trim(u8, url, " \t\r\n");
    const status = try entryStatus(scratch, entry) orelse return null;
    const phrase = if (splitFailedPhrase(status, record)) |split| split.row else status;
    const verb = phraseVerb(phrase) orelse return null;
    const after_verb = phrase[verb.len + 1 ..];
    return after_verb[0 .. findByte(after_verb, ' ') orelse after_verb.len];
}

/// A fetched page's name: the last part of its URL's path as
/// `url_reader.shownSegment` shows it, or the host when the path has none.
fn fetchPageName(parts: url_reader.Url) []const u8 {
    const name = pathFileName(parts.path) orelse return parts.host_and_port;
    return url_reader.shownSegment(name);
}

/// The last two parts of a fetched page's path, each as
/// `url_reader.shownSegment` shows it. Null for a path of one part or none.
fn pathLastTwoParts(scratch: std.mem.Allocator, path: []const u8) !?[]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const last_slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return null;
    const parent_slash = std.mem.findScalarLast(u8, trimmed[0..last_slash], '/') orelse return null;
    return try std.mem.concat(scratch, u8, &.{
        url_reader.shownSegment(trimmed[parent_slash + 1 .. last_slash]),
        "/",
        url_reader.shownSegment(trimmed[last_slash + 1 ..]),
    });
}

/// The names a row gives its pages, in order. Pages whose names are the same
/// add the part of the path before it, as in "v1/prompt-turn,
/// v2/prompt-turn".
fn fetchPageNames(scratch: std.mem.Allocator, urls: []const []const u8) ![]const []const u8 {
    const names = try scratch.alloc([]const u8, urls.len);
    for (urls, names) |url, *name| {
        name.* = if (readUrl(url)) |parts| fetchPageName(parts) else try url_reader.displayAlloc(scratch, url);
    }
    const shown = try scratch.dupe([]const u8, names);
    for (urls, names, shown, 0..) |url, name, *show, index| {
        const clashes = for (names, 0..) |other, other_index| {
            if (other_index != index and std.mem.eql(u8, other, name)) break true;
        } else false;
        if (!clashes) continue;
        const parts = readUrl(url) orelse continue;
        show.* = try pathLastTwoParts(scratch, parts.path) orelse name;
    }
    return shown;
}

/// What a fetch row names after its verb, terminal-safe: the page and its
/// host, the host alone for a URL with no path, or the redacted URL when the
/// row cannot name its host.
fn fetchTargetText(scratch: std.mem.Allocator, url: []const u8) ![]const u8 {
    const parts = readUrl(url) orelse return terminalSafeText(scratch, try url_reader.displayAlloc(scratch, url));
    const host = try terminalSafeText(scratch, parts.host_and_port);
    const page = fetchPageName(parts);
    if (std.mem.eql(u8, page, parts.host_and_port)) return host;
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, page), fetch_host_separator, host });
}

fn fetchKeyHost(key: []const u8) []const u8 {
    return key[0 .. findByte(key, 0) orelse key.len];
}

/// A fetch that ran or still runs joins its host's row. One that failed, was
/// denied, or was cancelled keeps its own, as a file read does, and so does
/// one whose host the row cannot name. The key is the host, a 0 byte, and
/// the URL.
fn fetchIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    const record = detail orelse return identity;
    if (storyCallFailed(detail)) return identity;
    if (record.outcome) |outcome| if (outcome != .completed) return identity;
    const url = try fetchedUrl(scratch, entry, record) orelse return identity;
    const parts = readUrl(url) orelse return identity;
    return .{ .kind = .fetch, .key = try std.mem.concat(scratch, u8, &.{ parts.host_and_port, "\x00", url }) };
}

/// A fetch row in place of core's URL. Core's live row adds the final URL,
/// size, status, time, and cache state, which a resumed row lacks, so this
/// row reads the same both ways. The verb is core's.
fn fetchRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    const url = try fetchedUrl(scratch, row.entry, record) orelse return null;
    const verb = phraseVerb(phrase) orelse return null;
    return try std.mem.concat(scratch, u8, &.{ verb, " ", try fetchTargetText(scratch, url) });
}

/// A read row by the file's name and the lines it read, such as
/// "Read orchestrator.zig L15-200", in place of the whole path. The name
/// links to the file (`writeFileName`), so Cmd+click opens it. Null when
/// the phrase does not end with the path the call read.
fn readRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow, merged: bool) !?[]const u8 {
    const record = row.detail orelse return null;
    if (!std.mem.eql(u8, record.tool_name, "read_file")) return null;
    const path = storyArgString(scratch, record, "path") orelse return try pendingPathPhrase(scratch, phrase, record);
    // Core writes the path terminal-safe, so a control byte in it shows
    // escaped.
    const shown = try terminalSafeText(scratch, path);
    const named = phrasePath(phrase, path, shown) orelse return null;
    if (std.Io.Dir.path.basename(named.path).len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(named.label);
    try writeFileName(&out.writer, named.path, .{ .resolved = readLink(row, row.identity.key) });
    if (!merged) {
        // "L15-200" for a start and a count, "L15+" for a start alone, and
        // "L1-200" for a count alone.
        const start = storyArgInt(scratch, record, "start_line") orelse 0;
        const count = storyArgInt(scratch, record, "line_count") orelse 0;
        if (start > 1 or count > 0) {
            const first = if ((start > 0 and count > 0) or start > 1) start else 1;
            try out.writer.print(" L{d}", .{first});
            // The model chooses both numbers, so their sum saturates.
            if (count > 0) try out.writer.print("-{d}", .{first +| (count - 1)}) else try out.writer.writeByte('+');
        }
    }
    return out.written();
}

/// An edit or write row by the file's name and its counts, such as
/// "Edited main.zig +10/-3", in place of the whole path. The name links to
/// the file like a read row's. A row for several changes to one file adds up
/// their counts, even when core names the file another way, such as a long
/// path cut short. Null for a row of one call whose phrase does not end with
/// the path it changed and its counts.
fn editRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const change = try fileChangeOf(scratch, row.detail) orelse return null;
    const record = row.detail.?;
    const path = jsonArgString(scratch, change.arguments, "path") orelse
        statusFilePath(record, phrase) orelse
        return try pendingPathPhrase(scratch, phrase, record);
    // Core writes the path terminal-safe, so a control byte in it shows
    // escaped.
    const shown = try terminalSafeText(scratch, path);
    const named = if (diffStatsSuffixStart(phrase)) |at| phrase[0..at] else phrase;
    const merged = row.identity.kind == .edit and row.count > 1;
    const target: PhrasePath = if (phrasePath(named, path, shown)) |found|
        found
    else if (merged)
        // The row's calls are completed or running changes, whose verb is
        // one word, such as "Edited".
        if (findByte(named, ' ')) |space| .{ .label = named[0 .. space + 1], .path = path } else return null
    else
        return null;
    const totals = if (merged) row.diff else diffTotalsOfPhrase(phrase);
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(target.label);
    // The link goes to the file the change wrote, which a symlink or "./"
    // in the path the call named does not hide.
    try writeFileName(&out.writer, target.path, .{ .resolved = row.resolved_path });
    if (totals.added > 0) try out.writer.print(" +{d}", .{totals.added});
    if (totals.removed > 0) try out.writer.print("{s}-{d}", .{ if (totals.added > 0) "/" else " ", totals.removed });
    return out.written();
}

/// A phrase's label, such as "Wrote ", and the path after it that its row
/// names the file by.
const PhrasePath = struct { label: []const u8, path: []const u8 };

/// The label and path of a phrase that ends with the file a call named:
/// `path`, which core wrote as `shown`, or the absolute path core named the
/// file by instead. Core names a file outside the project by its resolved
/// path, so a link cannot make it look like one inside, such as
/// "/private/tmp/notes.md" for a call that named "/tmp/notes.md"; the row
/// then names it that way too. Null when the phrase ends with neither.
fn phrasePath(phrase: []const u8, path: []const u8, shown: []const u8) ?PhrasePath {
    if (shown.len > 0 and phrase.len > shown.len and std.mem.endsWith(u8, phrase, shown) and phrase[phrase.len - shown.len - 1] == ' ')
        return .{ .label = phrase[0 .. phrase.len - shown.len], .path = path };
    const start = (std.mem.find(u8, phrase, " /") orelse return null) + 1;
    if (std.Io.Dir.path.basename(phrase[start..]).len == 0) return null;
    return .{ .label = phrase[0..start], .path = phrase[start..] };
}

/// A running read, edit, or write row by the file's name before the call's
/// arguments arrive, as while the model still streams them: its phrase
/// already names the path after its one-word verb, such as "Reading
/// /src/main.zig". Null once the call has arguments, which name the path
/// instead, or an outcome, whose phrase can end in counts, and when the
/// phrase names no folder to leave out. Core has not resolved the path yet,
/// so the name has no link.
fn pendingPathPhrase(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) !?[]const u8 {
    if (record.outcome != null or storyHasArgs(record)) return null;
    const space = findByte(phrase, ' ') orelse return null;
    const path = phrase[space + 1 ..];
    if (findByte(path, '/') == null or std.Io.Dir.path.basename(path).len == 0) return null;
    var out: std.Io.Writer.Allocating = .init(scratch);
    try out.writer.writeAll(phrase[0 .. space + 1]);
    try writeFileName(&out.writer, path, .{});
    return out.written();
}

/// Extensions of files that macOS runs, installs, or follows when one is
/// opened, so a Cmd+click on a link to one would act on it.
const runnable_extensions = [_][]const u8{
    ".app",     ".command", ".tool",   ".terminal", ".workflow",    ".action",
    ".pkg",     ".mpkg",    ".scpt",   ".scptd",    ".applescript", ".jar",
    ".fileloc", ".inetloc", ".webloc", ".prefpane", ".saver",       ".kext",
};

/// Whether a link may open `name`. A file with no extension can be a
/// program, which opens in Terminal and runs, and the transcript cannot tell
/// which files are programs, so only a file whose extension is not a
/// runnable kind gets a link.
fn linkOpensSafely(name: []const u8) bool {
    const extension = std.Io.Dir.path.extension(name);
    if (extension.len == 0) return false;
    for (runnable_extensions) |runnable| if (std.ascii.eqlIgnoreCase(extension, runnable)) return false;
    return true;
}

/// Where a file name's link points.
const FileLink = struct {
    /// The file core resolved the call's path to, with symlinks followed
    /// (`ToolDetailRecord.resolved_path`). The link never takes the path the
    /// model named: a symlink there can point to a program.
    resolved: ?[]const u8 = null,
};

/// The absolute path a file name links to: the path core resolved. Null
/// when core resolved none, or when the path is relative, cut short with
/// "…", or holds a backslash, as core escapes a path it writes as text, so
/// it may name another file.
fn fileLinkTarget(link: FileLink) ?[]const u8 {
    const target = link.resolved orelse return null;
    if (!std.Io.Dir.path.isAbsolute(target)) return null;
    if (std.mem.find(u8, target, "…") != null or findByte(target, '\\') != null) return null;
    return target;
}

/// A file by its name, in place of its whole path. The name links to the
/// file core resolved (`fileLinkTarget`), so Cmd+click opens it, when both
/// the name and that file open safely. A path with no name shows whole. The
/// text is terminal-safe, and the link's path is percent-encoded.
fn writeFileName(writer: *std.Io.Writer, path: []const u8, link: FileLink) !void {
    const base = std.Io.Dir.path.basename(path);
    const name = if (base.len == 0) path else base;
    const target = if (base.len > 0 and linkOpensSafely(base)) fileLinkTarget(link) else null;
    // The file the link opens can have another name than the row shows,
    // such as a symlink's target, which must open safely too.
    const opens = if (target) |absolute| linkOpensSafely(std.Io.Dir.path.basename(absolute)) else false;
    if (opens) {
        try writer.writeAll("\x1b]8;;file://");
        try writeFileUrlPath(writer, target.?);
        try writer.writeAll("\x1b\\");
    }
    try writeTerminalSafe(writer, name);
    if (opens) try writer.writeAll(link_close);
}

/// The text of a row that names several files, patterns, sources, searches,
/// or pages: what they did, how many older names do not fit, then the newest
/// names that fit in `cols` after the row's two-column connector, oldest
/// first, such as "Read +3, c.zig, d.zig", and for pages their host after
/// them. The last name is the newest call's, which may still run. At least
/// one name shows; the row clips it when even that one is too wide. Ctrl+O
/// shows every call.
fn nameListRowText(scratch: std.mem.Allocator, row: *const StoryRow, cols: u16) !StoryRowText {
    const kind = row.identity.kind;
    // A row of reads or searches stands for every call it names, so it says
    // what they did, even while the newest still runs. A row of reads of
    // saved output or of fetches says what its newest call does, as that
    // call's own row does.
    const head = switch (kind) {
        .read => "Read ",
        .more_output => try std.mem.concat(scratch, u8, &.{ try savedReadVerb(scratch, row, "Read"), " ", more_output_marker }),
        .output_search => try outputSearchHead(scratch, try savedReadVerb(scratch, row, "Searched"), row.identity.key),
        .fetch => try std.mem.concat(scratch, u8, &.{ phraseVerb(try entryStatus(scratch, row.entry) orelse "") orelse "Fetched", " " }),
        else => if (std.mem.eql(u8, storySearchTool(row.identity.key), "glob_files")) "Matched " else "Searched ",
    };
    const tail = if (kind == .fetch) try std.mem.concat(scratch, u8, &.{ fetch_host_separator, try terminalSafeText(scratch, fetchKeyHost(row.identity.key)) }) else "";

    const budget: usize = if (cols > 2) cols - 2 else 1;
    const names = row.names.items;
    const page_names = if (kind == .fetch) try fetchPageNames(scratch, names) else names;
    const pieces = try scratch.alloc([]const u8, names.len);
    for (names, page_names, pieces) |name, page_name, *piece| {
        var text: std.Io.Writer.Allocating = .init(scratch);
        switch (kind) {
            .read => try writeFileName(&text.writer, name, .{ .resolved = readLink(row, name) }),
            .more_output => try writeTerminalSafe(&text.writer, moreOutputShortName(name)),
            // Core quotes a search terminal-safe.
            .output_search => try text.writer.writeAll(name),
            .fetch => try writeTerminalSafe(&text.writer, page_name),
            else => try writeTerminalSafe(&text.writer, name),
        }
        piece.* = text.written();
    }
    // The most names, counted from the newest, whose row fits.
    const frame_width = display_width.visibleWidthIgnoringAnsi(head) + display_width.visibleWidthIgnoringAnsi(tail);
    var shown: usize = 0;
    var names_width: usize = 0;
    while (shown < names.len) {
        const piece_width = display_width.visibleWidthIgnoringAnsi(pieces[names.len - shown - 1]) + @as(usize, if (shown > 0) 2 else 0);
        const left_out = names.len - shown - 1;
        const count_width: usize = if (left_out == 0) 0 else display_width.visibleWidthIgnoringAnsi(try countNote(scratch, "+", left_out, ", "));
        if (shown > 0 and frame_width + count_width + names_width + piece_width > budget) break;
        names_width += piece_width;
        shown += 1;
    }

    var body: std.Io.Writer.Allocating = .init(scratch);
    try body.writer.writeAll(head);
    if (shown < names.len) try writeCount(&body.writer, "+", names.len - shown, ", ");
    for (pieces[names.len - shown ..], 0..) |piece, position| {
        if (position > 0) try body.writer.writeAll(", ");
        try body.writer.writeAll(piece);
    }
    try body.writer.writeAll(tail);
    return .{ .display = body.written(), .body = body.written(), .suffix = "" };
}

/// The key that joins searches for the same pattern with the same tool,
/// wherever they look. Null for other calls.
fn storySearchKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const name = record.tool_name;
    if (!std.mem.eql(u8, name, "grep_files") and !std.mem.eql(u8, name, "glob_files")) return null;
    const pattern = storyArgString(scratch, record, "pattern") orelse return null;
    return try std.mem.concat(scratch, u8, &.{ name, "\x00", pattern });
}

fn addSearchPath(scratch: std.mem.Allocator, row: *StoryRow, detail: ?*const ToolDetailRecord) !void {
    if (row.identity.kind != .search) return;
    const record = detail orelse return;
    const path = storyArgString(scratch, record, "path") orelse "";
    const trimmed = std.mem.trimEnd(u8, path, "/");
    try StoryTally.addLatest(&row.search_paths, scratch, if (trimmed.len == 0 and path.len > 0) "/" else trimmed);
}

/// How many leading parts two paths share, split at "/".
fn sharedPathParts(a: []const u8, b: []const u8) usize {
    var a_parts = std.mem.splitScalar(u8, a, '/');
    var b_parts = std.mem.splitScalar(u8, b, '/');
    var count: usize = 0;
    while (a_parts.next()) |a_part| {
        const b_part = b_parts.next() orelse break;
        if (!std.mem.eql(u8, a_part, b_part)) break;
        count += 1;
    }
    return count;
}

/// A folder by the part of its path after the `shared` leading parts. The
/// shared folder itself shows by its last part, and no path shows as ".".
fn folderName(path: []const u8, shared: usize) []const u8 {
    if (path.len == 0) return ".";
    var rest = path;
    var skipped: usize = 0;
    while (skipped < shared) : (skipped += 1) {
        const slash = findByte(rest, '/') orelse {
            rest = "";
            break;
        };
        rest = rest[slash + 1 ..];
    }
    if (rest.len > 0) return rest;
    const last = std.mem.findScalarLast(u8, path, '/') orelse return path;
    return if (last + 1 < path.len) path[last + 1 ..] else path;
}

/// Names the folders of a search row by the part of each path that differs
/// from the others, so "/w/reviews" and "/w/docs" are "reviews, docs". The
/// newest three show, after how many older ones do not, such as
/// "+2, c, d, e". Every name is terminal-safe.
fn searchFolderNames(scratch: std.mem.Allocator, paths: []const []const u8) ![]const u8 {
    var shared: usize = std.math.maxInt(usize);
    for (paths[1..]) |path| shared = @min(shared, sharedPathParts(paths[0], path));
    var out: std.Io.Writer.Allocating = .init(scratch);
    const shown = @min(paths.len, short_command_max_steps);
    if (paths.len > shown) try writeCount(&out.writer, "+", paths.len - shown, ", ");
    for (paths[paths.len - shown ..], 0..) |path, position| {
        if (position > 0) try out.writer.writeAll(", ");
        try writeTerminalSafe(&out.writer, folderName(path, shared));
    }
    return out.written();
}

noinline fn storyRowCallFailed(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    return isShellCommandCall(scratch, record) and storyCallFailed(detail) and !shellCallNeverRan(scratch, record);
}

/// Whether a shell call failed before it ran its command because its request
/// was wrong, such as one that set both a profile and a shell. That is the
/// model's own mistake, not a command that failed, and it reads as one.
fn shellCallNeverRan(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.outcome != .failed or !isShellCommandCall(scratch, record)) return false;
    if (record.invalid_field_count > 0) return true;
    const result = record.result orelse return false;
    const correction = tool_result_errors.inspectTerminalActionFieldCorrection(result) catch return false;
    return correction != null;
}

/// Adds a call's notice lines to its row, once for the call, in the call's order
/// (`ToolDetailRecord.notice`).
fn addCallNotices(scratch: std.mem.Allocator, row: *StoryRow, detail: ?*const ToolDetailRecord) !void {
    const notice = (detail orelse return).notice orelse return;
    var lines = std.mem.splitScalar(u8, notice, '\n');
    while (lines.next()) |line| try row.notices.append(scratch, line);
}

/// Why a shell call never ran, as core's status says it, such as
/// "2 invalid fields". Null when its result names no wrong field.
fn neverRanReason(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const count: usize = if (record.invalid_field_count > 0)
        record.invalid_field_count
    else blk: {
        const result = record.result orelse return null;
        const correction = tool_result_errors.inspectTerminalActionFieldCorrection(result) catch return null;
        break :blk (correction orelse return null).invalid_field_count;
    };
    if (count == 0) return null;
    return try countNote(scratch, "", count, if (count == 1) " invalid field" else " invalid fields");
}

/// The key under which a shell call repeats one that never ran: the short
/// form of its command, so a fixed request for the same steps counts as its
/// retry even when the model also reworded the command.
fn shellRetryKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    const command = storyCommandArg(scratch, record) orelse record.command_display orelse return null;
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return null;
    const short = try shortCommand(scratch, command) orelse command;
    return try std.mem.concat(scratch, u8, &.{ "shell\x00", short });
}

/// Whether one of an edit row's calls named its file as `path`.
fn namedFileBefore(row: *const StoryRow, path: []const u8) bool {
    for (row.named_paths.items) |named| if (std.mem.eql(u8, named, path)) return true;
    return false;
}

/// The identity of a completed edit or write whose record kept no path, by
/// the file its status names, so it joins that file's row as a call with
/// its path would. Any other call keeps `identity`.
fn statusFileIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .single) return identity;
    const record = detail orelse return identity;
    // A running call waits in its file's row instead (`pendingCallRow`).
    if (record.outcome != .completed) return identity;
    const change = try fileChangeOf(scratch, detail) orelse return identity;
    if (jsonArgString(scratch, change.arguments, "path") != null) return identity;
    const path = statusFilePath(record, try entryStatus(scratch, entry) orelse return identity) orelse return identity;
    return try fileChangeIdentity(scratch, record, path);
}

/// A running toolbox call's identity by the MCP tool its status names, such
/// as "Running MCP mcp_x", while its arguments, which name the tool, have
/// not arrived, so it joins that tool's row at once instead of showing on a
/// row of its own that folds into it later.
fn streamingToolboxIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .mcp) return identity;
    const record = detail orelse return identity;
    if (record.outcome != null or !toolbox.isCall(record.tool_name)) return identity;
    if (storyArgString(scratch, record, "run") != null) return identity;
    const phrase = try entryStatus(scratch, entry) orelse return identity;
    const prefix = tooling_presentation.mcp_running_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, prefix)) return identity;
    const name = std.mem.trim(u8, phrase[prefix.len..], " \t\r\n");
    if (name.len == 0) return identity;
    return .{ .kind = .mcp, .key = name };
}

/// How an MCP call's result starts: the server it ran on comes first
/// (`write_envelope` in src/core/mcp/tool_result.zig).
const mcp_result_server_field = "{\"server\":";

/// The server an MCP call's result names. Null for any other call and for a
/// result that names none, such as a failure fx reported itself.
fn mcpResultServer(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (record.activity_kind != .mcp) return null;
    if (record.mcp_server) |server| if (server.len > 0) return server;
    const result = record.result orelse return null;
    if (!std.mem.startsWith(u8, result, mcp_result_server_field)) return null;
    // A result cut short still names the server whole, since it comes first.
    const value = fieldValue(scratch, result, mcp_result_server_field.len) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (value) {
        .string => |server| if (server.len > 0) server else null,
        else => null,
    };
}

pub fn extractProjectionFlagsFromResult(alloc: std.mem.Allocator, detail: *ToolDetailRecord) void {
    const res = detail.result orelse return;
    if (std.mem.eql(u8, res, session_adapter.unfinished_tool_output)) {
        detail.stopped_question = true;
    }
    if (std.mem.startsWith(u8, res, skill_invocation.content_name_prefix)) {
        detail.toolbox_opened_skill = true;
    }
    if (detail.outcome == .completed and
        std.mem.eql(u8, detail.tool_name, "subagent") and
        !detail.subagent_report and
        std.mem.find(u8, res, new_subagent_result_marker) != null)
    {
        detail.subagent_started = true;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();
    if (detail.outcome == .failed and isShellCommandCall(scratch, detail)) {
        if (tool_result_errors.inspectTerminalActionFieldCorrection(res) catch null) |correction| {
            detail.invalid_field_count = @intCast(@min(correction.invalid_field_count, std.math.maxInt(u16)));
        }
    }
    if (detail.activity_kind == .mcp and detail.mcp_server == null) {
        if (mcpResultServer(scratch, detail) catch null) |server| {
            detail.mcp_server = alloc.dupe(u8, server) catch null;
        }
    }
    if (detail.activity_kind == .command and detail.command_session_id == null) {
        if (jsonField(scratch, res, "session_id")) |field| switch (field) {
            .string => |id| if (id.len > 0) {
                detail.command_session_id = alloc.dupe(u8, id) catch null;
            },
            else => {},
        };
    }
    if (detail.failure_reason == null and storyCallFailed(detail)) {
        if (storyFailureReason(scratch, detail) catch null) |reason| {
            detail.failure_reason = alloc.dupe(u8, reason) catch null;
        }
    }
}

/// Whether `text` starts with `segment`, then "_" and more.
fn startsWithSegment(text: []const u8, segment: []const u8) bool {
    return segment.len > 0 and text.len > segment.len + 1 and std.mem.startsWith(u8, text, segment) and text[segment.len] == '_';
}

/// `server` as an MCP tool's alias spells it (`buildBaseToolName` in
/// src/core/mcp/tool_names.zig).
fn mcpAliasSegment(scratch: std.mem.Allocator, server: []const u8) ![]const u8 {
    const segment = try scratch.dupe(u8, server);
    for (segment) |*byte| if (!mcp_tool_names.isIdentifierByte(byte.*)) {
        byte.* = '_';
    };
    return segment;
}

/// The most bytes in an MCP tool's alias. Core cuts a longer one there
/// (`candidateWithSuffix` in src/core/mcp/tool_names.zig), so an alias that
/// long may have lost the end of its tool's name.
const max_mcp_alias_bytes = 64;

/// What an MCP row says for a tool whose server or name it cannot be sure of.
const unnamed_mcp_tool = "an MCP tool";

const McpToolParts = struct {
    server: []const u8,
    tool: []const u8,
    /// Whether the alias can only be this server's tool. Without the server
    /// a result names, the alias shows where the server's name ends only
    /// when one "_" follows "mcp_": with more, the name may hold some, as
    /// "my_srv" and "Team notes" do (`buildBaseToolName` in
    /// src/core/mcp/tool_names.zig). An alias core cut short may also have
    /// lost the end of the tool's name.
    certain: bool,
};

/// An MCP tool's server and the tool's own name, from its alias
/// `mcp_<server>_<tool>`: "slack" and "read_thread" for slack's
/// slack_read_thread. A tool name that repeats its server's name, as many do,
/// leaves it out. `server` is the server the call's result names, or "" when
/// none does, and then the alias up to its first "_" names the server. Null
/// for a name that is no alias, such as another program's "mcp__server__tool".
fn mcpToolParts(scratch: std.mem.Allocator, alias: []const u8, server: []const u8) !?McpToolParts {
    if (!types.isMcpToolName(alias)) return null;
    const rest = alias[types.mcp_tool_prefix.len..];
    const named = try mcpAliasSegment(scratch, server);
    const known = startsWithSegment(rest, named);
    const server_segment = if (known) named else rest[0 .. findByte(rest, '_') orelse return null];
    if (server_segment.len == 0) return null;
    var tool = rest[server_segment.len + 1 ..];
    if (startsWithSegment(tool, server_segment)) tool = tool[server_segment.len + 1 ..];
    if (tool.len == 0) return null;
    return .{
        .server = if (known) server else server_segment,
        .tool = tool,
        .certain = (known or std.mem.count(u8, rest, "_") == 1) and alias.len < max_mcp_alias_bytes,
    };
}

/// An MCP tool in words: its server once, with its first letter in upper
/// case, then what the tool does, as "Slack to read thread" for slack's
/// slack_read_thread and "Linear to get issue" for linear's getIssue.
/// "an MCP tool" when the alias could be another server's tool or lost the
/// end of its name, so the row never names the wrong one. Terminal-safe.
/// Null for a name that is no alias (`mcpToolParts`).
fn mcpToolWords(scratch: std.mem.Allocator, alias: []const u8, server: []const u8) !?[]const u8 {
    const parts = try mcpToolParts(scratch, alias, server) orelse return null;
    if (!parts.certain) return unnamed_mcp_tool;
    const words = try toolNameWords(scratch, parts.tool);
    if (words.len == 0) return null;
    const name = try scratch.dupe(u8, parts.server);
    name[0] = std.ascii.toUpper(name[0]);
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, name), " to ", try terminalSafeText(scratch, words) });
}

/// An MCP tool in words from the names core gave it (`StoryRow.mcp_tool`),
/// as `mcpToolWords` writes them, but sure of the server and whole: no
/// alias cut short or `_2` it took for a name another tool had. Null when
/// the tool's name leaves no words.
fn namedMcpToolWords(scratch: std.mem.Allocator, name: types.McpToolName) !?[]const u8 {
    if (name.server.len == 0) return null;
    const tool = withoutServerName(name.tool, name.server);
    const words = try toolNameWords(scratch, tool);
    if (words.len == 0) return null;
    const server = try scratch.dupe(u8, name.server);
    server[0] = std.ascii.toUpper(server[0]);
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, server), " to ", try terminalSafeText(scratch, words) });
}

/// `tool` without its repeat of `server`'s name, as slack's slack_read_thread
/// reads as read_thread: the bytes the alias would spell alike, with case
/// ignored, then "_" and more.
fn withoutServerName(tool: []const u8, server: []const u8) []const u8 {
    if (tool.len <= server.len + 1 or tool[server.len] != '_') return tool;
    for (server, tool[0..server.len]) |a, b| {
        if (aliasByte(a) != aliasByte(b)) return tool;
    }
    return tool[server.len + 1 ..];
}

fn aliasByte(byte: u8) u8 {
    return if (mcp_tool_names.isIdentifierByte(byte)) std.ascii.toLower(byte) else '_';
}

/// The words for an MCP row's tool: from core's names when it gave them,
/// else from its alias (`mcpToolWords`).
fn mcpRowWords(scratch: std.mem.Allocator, alias: []const u8, row: *const StoryRow) !?[]const u8 {
    if (row.mcp_tool) |name| if (types.isMcpToolName(alias)) {
        if (try namedMcpToolWords(scratch, name)) |words| return words;
    };
    return mcpToolWords(scratch, alias, row.mcp_server);
}

/// A tool's name as lower-case words: "read thread" for read_thread, and
/// "get issue" for getIssue. Core's aliases hold only letters, digits, "_",
/// and "-" (`isIdentifierByte` in src/core/mcp/tool_names.zig), but a name a
/// model sent or a session saved may hold any byte, so callers make the
/// words terminal-safe.
fn toolNameWords(scratch: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |byte, index| {
        const starts_word = std.ascii.isUpper(byte) and index > 0 and
            (std.ascii.isLower(name[index - 1]) or std.ascii.isDigit(name[index - 1]) or
                (std.ascii.isUpper(name[index - 1]) and index + 1 < name.len and std.ascii.isLower(name[index + 1])));
        if (byte == '_' or starts_word) {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(scratch, ' ');
            if (byte == '_') continue;
        }
        try out.append(scratch, std.ascii.toLower(byte));
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

/// Core's labels that lead an MCP tool's row, and the compact row's for each.
/// A call that did not run has a row of its own (`unrunMcpRowText`).
const mcp_row_labels = [_]struct { core: []const u8, shown: []const u8 }{
    .{ .core = tooling_presentation.mcp_ran_label ++ " ", .shown = "Used " },
    .{ .core = tooling_presentation.mcp_running_label ++ " ", .shown = "Using " },
    .{ .core = "Failed ", .shown = "Couldn't use " },
    .{ .core = cancelled_label ++ " ", .shown = cancelled_label ++ " using " },
};

/// An MCP tool's row in words, such as "Used Slack to read thread" for
/// core's "Ran MCP mcp_slack_slack_read_thread". Null for any other row.
fn mcpRowPhrase(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.activity_kind != .mcp) return null;
    for (mcp_row_labels) |label| if (std.mem.startsWith(u8, phrase, label.core)) {
        const shown = try mcpRowWords(scratch, phrase[label.core.len..], row) orelse return null;
        return try std.mem.concat(scratch, u8, &.{ label.shown, shown });
    };
    return null;
}

/// Core's labels for a call that did not run (`permissionDeniedStatusLabel`
/// in src/core/agent/runtime/tool_admission.zig), and the note an MCP call's
/// row ends with for each. The longest come first, so "Denied" does not take
/// "Denied by auto agent".
const mcp_unrun_labels = [_]struct { core: []const u8, note: []const u8 }{
    .{ .core = "Denied by auto agent ", .note = " · denied by auto agent" },
    .{ .core = "Denied ", .note = " · denied" },
    .{ .core = "Review evidence incomplete ", .note = " · review evidence incomplete" },
    .{ .core = "Review unavailable ", .note = " · review unavailable" },
    .{ .core = "Permission required ", .note = " · permission required" },
    .{ .core = safety_caution_label ++ " ", .note = safety_caution_note },
};

/// An MCP call that did not run, as "Didn't use Slack to read thread ·
/// denied": what happened to the call, then why, as a held command reads.
/// Null for any other row.
fn unrunMcpRowText(scratch: std.mem.Allocator, phrase: []const u8, row: *const StoryRow) !?StoryRowText {
    const record = row.detail orelse return null;
    if (record.outcome != .denied or record.activity_kind != .mcp) return null;
    for (mcp_unrun_labels) |label| if (std.mem.startsWith(u8, phrase, label.core)) {
        const words = try mcpRowWords(scratch, phrase[label.core.len..], row) orelse return null;
        const body = try std.mem.concat(scratch, u8, &.{ "Didn't use ", words });
        return .{ .display = try std.mem.concat(scratch, u8, &.{ body, label.note }), .body = body, .suffix = label.note };
    };
    return null;
}

/// A running subagent call's identity by the agent its status names, such
/// as "Managing reviewer", while its arguments, which name the agent, have
/// not arrived or do not parse yet, so a second message to an agent joins
/// that agent's row at once instead of showing on a row of its own that
/// folds into it later. Only a status of one verb and one name counts, so
/// "Subagent working · inspect auth" keeps its own row.
fn streamingSubagentIdentity(scratch: std.mem.Allocator, entry: TranscriptEntry, detail: ?*const ToolDetailRecord, identity: StoryIdentity) !StoryIdentity {
    if (identity.kind != .single) return identity;
    const record = detail orelse return identity;
    if (record.outcome != null or !std.mem.eql(u8, record.tool_name, "subagent")) return identity;
    switch (subagentTarget(scratch, record)) {
        .named, .many => return identity,
        .none, .unknown => {},
    }
    const name = streamingStatusAgent(try entryStatus(scratch, entry) orelse return identity) orelse return identity;
    return .{ .kind = .subagent, .key = name };
}

fn storyIdentity(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !StoryIdentity {
    const record = detail orelse return .{};
    // A deferred call waits for project instructions and has not run, so it
    // keeps its own row instead of counting as a run of the same command.
    if (record.outcome == .deferred) return .{};
    const kind = record.activity_kind orelse return .{};
    switch (kind) {
        .command => {
            // A denied or cancelled command did not run, so it keeps its own
            // row instead of counting as a run of the same command. A failed
            // run still joins, so a row can say "passed on the 3rd run".
            if (record.outcome) |outcome| if (outcome == .denied or outcome == .cancelled) return .{};
            if (shellCallNeverRan(scratch, record)) return .{};
            // A follow-up names the session it acts on. A run's session is
            // the one its result names: a `session_id` the run carries, such
            // as a strict-schema model's "null", is one the tool drops
            // before it runs (src/tools/shell/shell.zig elideKnownNullFields).
            if (isSessionFollowUp(scratch, record)) if (storyArgString(scratch, record, "session_id")) |id| return .{ .kind = .session, .key = id };
            if (record.command_session_id) |id| if (id.len > 0) return .{ .kind = .session, .key = id };
            if (record.result) |result| if (jsonField(scratch, result, "session_id")) |field| switch (field) {
                .string => |id| if (id.len > 0) return .{ .kind = .session, .key = id },
                else => {},
            };
            const command = storyCommandArg(scratch, record) orelse record.command_display orelse "";
            if (command.len > 0) return .{ .kind = .command, .key = command };
            return .{};
        },
        .read, .list => {
            // A read or search that failed, was denied, or was cancelled
            // keeps its own row, so what happened to it shows. One still
            // running joins the row it shares.
            if (storyCallFailed(detail)) return .{};
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            if (try storySearchKey(scratch, record)) |key| return .{ .kind = .search, .key = key };
            if (kind != .read or !std.mem.eql(u8, record.tool_name, "read_file")) return .{};
            const path = storyArgString(scratch, record, "path") orelse return .{};
            return .{ .kind = .read, .key = path };
        },
        .edit, .write => {
            // A change that failed, was denied, or was cancelled keeps its
            // own row, so what happened to it shows. One still running joins
            // the file's row, where it stays when it completes.
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            const change = try fileChangeOf(scratch, detail) orelse return .{};
            // A completed change with no path of its own takes the file its
            // status names (`statusFileIdentity`).
            const path = jsonArgString(scratch, change.arguments, "path") orelse return .{};
            return try fileChangeIdentity(scratch, record, path);
        },
        .mcp => {
            // A call that failed, was denied, or was cancelled keeps its own
            // row, so what happened to it shows. One still running joins the
            // row it shares.
            if (storyCallFailed(detail)) return .{};
            if (record.outcome) |outcome| if (outcome != .completed) return .{};
            return .{ .kind = .mcp, .key = storyArgString(scratch, record, "run") orelse record.tool_name };
        },
        .subagent => {
            switch (subagentTarget(scratch, record)) {
                .named => |agent| return .{ .kind = .subagent, .key = agent },
                .many => |agents| if (agents.len == 1) return .{ .kind = .subagent, .key = agents[0] },
                .none, .unknown => {},
            }
            // A report row carries no call; only a bare wait or status
            // joins other subagent rows.
            const action = storyArgString(scratch, record, "action") orelse return .{};
            if (std.mem.eql(u8, action, "wait") or std.mem.eql(u8, action, "status")) return .{ .kind = .subagent_wait, .key = action };
            return .{};
        },
        else => return .{},
    }
}

/// The failed calls of a group that the model fixed at once, and the call
/// that fixed each run of them.
const StoryRetries = struct {
    /// Failed calls that the next call repeated and completed. They get no
    /// row and no count; Ctrl+O still shows them.
    fixed: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The call that completed after such failures, by entry id, and which
    /// try it was.
    tries: std.AutoHashMapUnmanaged(u32, usize) = .empty,
};

fn collectStoryRetries(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
) !StoryRetries {
    var retries: StoryRetries = .{};
    var failed_run: std.ArrayList(u32) = .empty;
    var run_key: []const u8 = "";
    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        const record = detail orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        // A call held for project instructions has no row.
        if (record.outcome == .deferred) continue;
        // A shell call repeats by its steps, and only one that never ran
        // starts a run of failures: a command that ran and failed stays, as
        // "passed on the 3rd run".
        const shell = isShellCommandCall(scratch, record);
        const key = (if (shell) try shellRetryKey(scratch, record) else try retryKey(scratch, record)) orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        if (failed_run.items.len > 0 and !std.mem.eql(u8, key, run_key)) failed_run.clearRetainingCapacity();
        const outcome = record.outcome orelse {
            failed_run.clearRetainingCapacity();
            continue;
        };
        switch (outcome) {
            .failed => if (!shell or shellCallNeverRan(scratch, record)) {
                try failed_run.append(scratch, entry_id);
                run_key = key;
            } else failed_run.clearRetainingCapacity(),
            .completed => if (failed_run.items.len > 0) {
                for (failed_run.items) |id| try retries.fixed.put(scratch, id, {});
                try retries.tries.put(scratch, entry_id, failed_run.items.len + 1);
                failed_run.clearRetainingCapacity();
            },
            else => failed_run.clearRetainingCapacity(),
        }
    }
    return retries;
}

/// The tool and target a call acts on, which a retry of it repeats: the
/// tool's name and the first argument that names a target. A skill or tool
/// to open or run counts by its base name, so one opened by its path repeats
/// one opened by its name; a path counts whole, so another file with the
/// same name is not a retry. Null for a shell command, which repeats as
/// "passed on the 3rd run" instead, and for a call that names no target,
/// such as an MCP tool's: its next call may do other work, so its failure
/// stays.
fn retryKey(scratch: std.mem.Allocator, record: *const ToolDetailRecord) !?[]const u8 {
    if (isShellCommandCall(scratch, record)) return null;
    if (std.mem.eql(u8, record.tool_name, "subagent")) {
        switch (subagentTarget(scratch, record)) {
            .named => |agent| return try std.mem.concat(scratch, u8, &.{ record.tool_name, "\x00", agent }),
            .many => |agents| {
                var out: std.Io.Writer.Allocating = .init(scratch);
                try out.writer.writeAll(record.tool_name);
                for (agents) |name| {
                    try out.writer.writeByte('\x00');
                    try out.writer.writeAll(name);
                }
                return out.written();
            },
            .none, .unknown => return null,
        }
    }
    const fields = [_][]const u8{ "path", "open", "run", "search", "pattern", "url", "query" };
    for (fields) |field| if (storyArgString(scratch, record, field)) |value| {
        const by_name = std.mem.eql(u8, field, "open") or std.mem.eql(u8, field, "run");
        const target = if (by_name) std.Io.Dir.path.basename(value) else value;
        return try std.mem.concat(scratch, u8, &.{ record.tool_name, "\x00", target });
    };
    return null;
}

/// The rows of a group after calls for the same task share one row. Rows
/// keep the position of their first call and show their latest call.
fn collectStoryRows(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    focused_entry_id: ?u32,
    retries: *const StoryRetries,
    unshown: *std.AutoHashMapUnmanaged(u32, void),
) !std.ArrayList(StoryRow) {
    var rows: std.ArrayList(StoryRow) = .empty;
    calls: for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail) or focused_entry_id == entry_id) continue;
        // A failure the model fixed at once shows as the try that worked.
        if (retries.fixed.contains(entry_id)) continue;
        // A call held for project instructions has not run. The call that
        // runs once they load shows instead, so the hold gets no row; Ctrl+O
        // still shows it.
        if (detail) |record| if (record.outcome == .deferred) continue;
        // A call that has not said what it does yet has no row, and the row
        // it joins keeps its latest status until it does.
        if (detail) |record| if (try awaitsStatus(scratch, entry, record)) {
            try unshown.put(scratch, entry_id, {});
            continue :calls;
        };
        const identity = try reopenedRecordIdentity(scratch, detail, try savedOutputIdentity(scratch, entry, detail, details, output_sources, try streamingSubagentIdentity(scratch, entry, detail, try streamingToolboxIdentity(scratch, entry, detail, try statusFileIdentity(scratch, entry, detail, try fetchIdentity(scratch, entry, detail, try storyIdentity(scratch, detail)))))));
        // A call whose arguments have not arrived yet waits in the row it
        // will most likely join, and shows once they arrive.
        if (identity.kind == .single) if (detail) |record| if (record.outcome == null and (!storyHasArgs(record) or joinsByArgument(record))) {
            if (try pendingCallRow(scratch, rows.items, entry, record) != null) continue :calls;
            // With no row to wait in, a call that names nothing yet, a bare
            // verb such as "Reading", has nothing to show: its row shows once
            // its target or the call itself arrives.
            if (try saysNothingYet(scratch, entry, record)) {
                try unshown.put(scratch, entry_id, {});
                continue :calls;
            }
        };

        // A repeated command and a reopened record join only the row right
        // before them; the other kinds join the first row they share,
        // wherever it is.
        const candidates: []StoryRow = switch (identity.kind) {
            .single, .commands => rows.items[0..0],
            .command, .reopened => rows.items[rows.items.len -| 1..],
            else => rows.items,
        };
        const target = for (candidates) |*row| {
            if (sharesStoryRow(row.identity, identity)) break row;
            // A change still running has only the path it named, so it
            // joins the row of a call that named the file the same way.
            if (identity.kind == .edit and row.identity.kind == .edit and namedFileBefore(row, identity.alias)) break row;
            if (identity.kind == .session and std.mem.eql(u8, row.session, identity.key)) break row;
        } else new: {
            // A run's record keeps its output but not the session it started,
            // so a session's first input or stop joins the run in the group
            // that still goes on, which is the one that started it.
            if (identity.kind == .session) if (sessionRunRow(rows.items, detail.?)) |run_row| {
                // A row of several commands keeps naming their steps.
                if (run_row.identity.kind == .commands) {
                    run_row.session = identity.key;
                    // The session's command is the newest step the row ran.
                    try run_row.combined.append(scratch, detail.?);
                } else run_row.identity = identity;
                break :new run_row;
            };
            // A different command right after one with the same label joins
            // its row as one more step.
            if (identity.kind == .command and rows.items.len > 0) {
                const last = &rows.items[rows.items.len - 1];
                if (try joinsCommandRow(scratch, last, entry, detail)) {
                    if (last.identity.kind == .command) {
                        last.identity = .{ .kind = .commands };
                        try last.combined.append(scratch, last.detail.?);
                    }
                    try last.combined.append(scratch, detail.?);
                    last.count += 1;
                    try addCallNotices(scratch, last, detail);
                    last.entry = entry;
                    last.entry_id = entry_id;
                    last.detail = detail;
                    last.status_index = status_index;
                    if (try commandStillRunning(scratch, entry)) last.background = detail;
                    continue :calls;
                }
            }
            try rows.append(scratch, .{ .entry = entry, .entry_id = entry_id, .detail = detail, .identity = identity, .count = 0, .status_index = status_index });
            break :new &rows.items[rows.items.len - 1];
        };
        target.count += 1;
        try addCallNotices(scratch, target, detail);
        if (storyRowCallFailed(scratch, detail)) target.failures += 1;
        if (rechecksEndedCommand(scratch, target.detail, detail)) continue :calls;
        target.entry = entry;
        target.entry_id = entry_id;
        target.detail = detail;
        target.starts = try messageStarts(scratch, details, entry, detail);
        target.status_index = status_index;
        if (try commandStillRunning(scratch, entry)) target.background = detail;
        target.tries = retries.tries.get(entry_id) orelse 0;
        if (target.mcp_server.len == 0) if (detail) |record| if (try mcpResultServer(scratch, record)) |server| {
            target.mcp_server = server;
        };
        if (target.mcp_tool == null) if (detail) |record| if (record.mcp_server) |server| if (record.mcp_tool) |tool| {
            target.mcp_tool = .{ .server = server, .tool = tool };
        };
        try addSearchPath(scratch, target, detail);
        if (storyRowName(identity)) |name| try StoryTally.addLatest(&target.names, scratch, name);
        if (completedResolvedPath(detail)) |path| switch (identity.kind) {
            .read => if (std.mem.eql(u8, detail.?.tool_name, "read_file")) try setReadLink(&target.read_links, scratch, identity.key, path),
            .edit => target.resolved_path = path,
            else => {},
        };
        if (identity.kind == .edit) {
            const totals = diffTotalsOfPhrase(try entryStatus(scratch, entry) orelse "");
            target.diff.added +|= totals.added;
            target.diff.removed +|= totals.removed;
            if (try fileChangeOf(scratch, detail)) |change| if (std.mem.eql(u8, change.tool, "write_file")) {
                target.writes += 1;
            };
            try StoryTally.addDistinct(&target.named_paths, scratch, identity.alias);
        }
    }
    for (rows.items) |*row| {
        row.launch_command = sessionLaunchCommand(scratch, details, row.detail);
        if (row.detail) |record| if (isSessionCheck(scratch, record)) {
            row.turn_ended = turnEndedAfter(entries, row.status_index);
        };
    }
    return rows;
}

/// A finished row that says the same as an earlier row of its group joins
/// that row, which then counts the calls of both, so a repeat shows once and
/// the other rows keep their order. A row still running or that failed keeps
/// its own, and so does a row for a file, a saved output, a pattern, or a
/// host, whose calls already share a row: two files with the same name stay
/// two rows. A subagent's report keeps its own line, and so does a subagent
/// wait or status, whose row tells what main did while its subagents worked.
fn joinRepeatedRows(scratch: std.mem.Allocator, rows: *std.ArrayList(StoryRow)) !void {
    // Where the first row with each key went among the kept rows.
    var firsts: std.StringHashMapUnmanaged(usize) = .empty;
    // Most finished rows have a key, such as each of a group of searches,
    // so the map gets room for every row at once and does not grow.
    try firsts.ensureTotalCapacity(scratch, @intCast(rows.items.len));
    var kept: usize = 0;
    for (rows.items) |row| {
        if (try repeatKey(scratch, &row)) |key| {
            const first = try firsts.getOrPut(scratch, key);
            if (first.found_existing) {
                rows.items[first.value_ptr.*].joined_calls += row.count;
                continue;
            }
            first.value_ptr.* = kept;
        }
        rows.items[kept] = row;
        kept += 1;
    }
    rows.shrinkRetainingCapacity(kept);
}

/// The widest row joinRepeatedRows compares, so no row's text is clipped.
const repeat_key_cols = std.math.maxInt(u16);

/// What a row says once its calls finished, which a later row must say too
/// to join it. Null for a row that keeps its own.
fn repeatKey(scratch: std.mem.Allocator, row: *const StoryRow) !?[]const u8 {
    const record = row.detail orelse return null;
    if (record.activity_kind == .subagent and !isSubagentMessage(scratch, record)) return null;
    switch (row.identity.kind) {
        // Reopened records share a row only when one comes right after the
        // other.
        .read, .more_output, .search, .fetch, .edit, .subagent_wait, .reopened => return null,
        // A command, read, search, or change whose arguments do not name
        // what it ran or touched may not be the same call, so it keeps its
        // own row, and so does any call with no usable arguments.
        .single => if (record.activity_kind == .command or joinsByArgument(record) or !storyHasArgs(record)) return null,
        else => {},
    }
    if (record.outcome != .completed or record.streaming or row.failures > 0 or row.tries > 1 or storyCallFailed(row.detail)) return null;
    // A web search's row says only its words (`webSearchRowText`), so its
    // key needs none of the rest of a row's work.
    if (row.web_search) |call| return (try webSearchRowText(scratch, call, .lone)).phrase;
    const body = (try storyRowText(scratch, row, .{}, repeat_key_cols)).body;
    // A row whose command has not ended, such as a check's "Waiting for",
    // has not finished either.
    return if (phraseShowsProgress(body)) null else body;
}

/// How many calls a row stands for, with those of the later rows
/// joinRepeatedRows folded into it.
fn rowCalls(row: *const StoryRow) usize {
    return row.count + row.joined_calls;
}

/// How many calls a row that later repeats joined stands for, such as
/// " · 4 calls", or " · 2 messages" for messages to or from a subagent. ""
/// when no row joined it.
fn joinedNote(scratch: std.mem.Allocator, row: *const StoryRow) ![]const u8 {
    if (row.joined_calls == 0) return "";
    const messages = isSubagentMessage(scratch, row.detail.?);
    return countNote(scratch, " · ", rowCalls(row), if (messages) " messages" else " calls");
}

/// Whether a call is main's message to a subagent, not a report, wait, or
/// status.
fn isSubagentMessage(scratch: std.mem.Allocator, record: *const ToolDetailRecord) bool {
    if (record.activity_kind != .subagent or record.subagent_report) return false;
    return std.mem.eql(u8, storyArgString(scratch, record, "action") orelse "", "message");
}

/// The command the run that started a session sent, for a later call to that
/// session. Such a call has no `command` argument, and its display folds the
/// command onto one line, where a here-document's body no longer lexes as
/// one, so its row's short form reads the run's command. Null when no earlier
/// run in `details` shows the same command.
fn sessionLaunchCommand(scratch: std.mem.Allocator, details: []const ToolDetailRecord, follow_up: ?*const ToolDetailRecord) ?[]const u8 {
    const record = follow_up orelse return null;
    if (!isSessionFollowUp(scratch, record)) return null;
    const display = record.command_display orelse return null;
    var index = details.len;
    while (index > 0) {
        index -= 1;
        const run = &details[index];
        if (run.entry_id >= record.entry_id or isSessionFollowUp(scratch, run)) continue;
        const run_display = run.command_display orelse continue;
        if (std.mem.eql(u8, run_display, display)) return storyCommandArg(scratch, run);
    }
    return null;
}

/// The latest row with a run that returned while its command went on, for a
/// session's first follow-up to join, though later calls may have joined
/// that row too. When both calls show the command, it must be the same one,
/// so input to one session never joins another's run.
fn sessionRunRow(rows: []StoryRow, follow_up: *const ToolDetailRecord) ?*StoryRow {
    var index = rows.len;
    while (index > 0) {
        index -= 1;
        const row = &rows[index];
        if (row.identity.kind != .command and row.identity.kind != .commands) continue;
        if (row.session.len > 0) continue;
        const run = row.background orelse continue;
        if (follow_up.command_display) |shown| if (run.command_display) |run_shown| {
            if (!std.mem.eql(u8, shown, run_shown)) continue;
        };
        return row;
    }
    return null;
}

/// Whether a call with `identity` joins the row of an earlier call with
/// `row`. Every read shares one row, every search with the same tool, every
/// search of the same saved output, and every fetch from the same host.
/// A bare subagent wait or status says what main did while its subagents
/// worked, so it keeps a row of its own; later calls with the same action
/// join it with their latest state, and a status and a wait stay apart, so
/// neither hides the other.
fn sharesStoryRow(row: StoryIdentity, identity: StoryIdentity) bool {
    if (row.kind != identity.kind) return false;
    return switch (identity.kind) {
        .read, .more_output, .reopened => true,
        .search => std.mem.eql(u8, storySearchTool(row.key), storySearchTool(identity.key)),
        .output_search => std.mem.eql(u8, outputSearchSource(row.key), outputSearchSource(identity.key)),
        .fetch => std.mem.eql(u8, fetchKeyHost(row.key), fetchKeyHost(identity.key)),
        else => std.mem.eql(u8, row.key, identity.key),
    };
}

const StoryRowText = struct {
    /// The phrase and the merge note together.
    display: []const u8,
    /// The phrase alone, which clips first when the row is too wide.
    body: []const u8,
    /// What stays when the row clips: a web search's sites, such as
    /// " · github.com", and how many calls share the row, such as " ×3" or
    /// " · 2 calls".
    suffix: []const u8,
    /// Why the row's latest call failed, in one short line, or "".
    reason: []const u8 = "",
    /// For a web search's row, which cuts at a word end, where the search's
    /// words start in `body` (`clipAtWordEnd`); null for a row cut where it
    /// ends.
    word_cut: ?usize = null,
    /// The phrase with fewer of its command's steps named, each one narrower
    /// than the one before, which a failed row tries so its reason fits.
    fewer_steps: []const []const u8 = &.{},
};

/// One row's phrase: the recorded status of its latest call, then how many
/// calls share the row. A command that passed after failing says so, so the
/// earlier failures stay in the story.
fn storyRowText(scratch: std.mem.Allocator, row: *const StoryRow, style: SummaryStyle, cols: u16) !StoryRowText {
    if (rowListsNames(row)) return nameListRowText(scratch, row, cols);
    if (row.identity.kind == .commands) {
        const own_label = try commandRowLabel(scratch, row.entry, row.detail) orelse "Ran ";
        const check_label = try checkRowPhrase(scratch, row, own_label) orelse own_label;
        const label = try combinedCommandRowLabel(scratch, check_label, row.combined.items);
        var steps = try combinedCommandSteps(scratch, row.combined.items);
        var display = try std.mem.concat(scratch, u8, &.{ label, try formatShortCommand(scratch, steps, style.text_style) });
        // The row names each step once, so only its count says how many
        // calls it holds, which are two or more.
        const note = try countNote(scratch, " · ", rowCalls(row), " calls");
        // A narrow row leaves out its oldest steps first, so the newest stays
        // in view. The budget leaves room for the connector and the mark.
        const budget: usize = if (cols > 4) cols - 4 else 1;
        while (steps.steps.len > 1 and display_width.visibleWidthIgnoringAnsi(display) + display_width.visibleWidthIgnoringAnsi(note) > budget) {
            steps.steps = steps.steps[1..];
            steps.earlier += 1;
            display = try std.mem.concat(scratch, u8, &.{ label, try formatShortCommand(scratch, steps, style.text_style) });
        }
        return .{ .display = try std.mem.concat(scratch, u8, &.{ display, note }), .body = display, .suffix = note };
    }
    const merged_read = row.identity.kind == .read and row.count > 1;
    const status_phrase = if (merged_read)
        try std.mem.concat(scratch, u8, &.{ "Read ", try terminalSafeText(scratch, row.identity.key) })
    else
        try entryStatus(scratch, row.entry) orelse if (row.detail) |record| record.tool_name else "tool activity";
    // A shell call that never ran says so by its command's steps, like any
    // call the model got wrong, and leaves why to Ctrl+O, unless the turn
    // ended on it, as for any failure a turn ends on.
    if (row.detail) |record| if (shellCallNeverRan(scratch, record)) {
        const command = storyCommandArg(scratch, record) orelse row.launch_command orelse record.command_display orelse record.tool_name;
        const short = try shortCommand(scratch, command) orelse try terminalSafeText(scratch, command);
        const phrase = try inFailureStyle(scratch, try std.mem.concat(scratch, u8, &.{ "Couldn't run ", short }), style);
        const reason = if (row.ends_turn) try neverRanReason(scratch, record) orelse "" else "";
        return .{ .display = phrase, .body = phrase, .suffix = "", .reason = reason };
    };
    if (row.detail) |record| if (try heldCommandRowText(scratch, status_phrase, record, row.launch_command, style)) |held| return held;
    if (try unrunMcpRowText(scratch, status_phrase, row)) |unrun| return unrun;
    const split_failure = splitFailedPhrase(status_phrase, row.detail);
    const raw_phrase = if (split_failure) |split| split.row else status_phrase;
    const reprojected_phrase = try reprojectTruncatedCommandPhrase(scratch, raw_phrase, row.detail) orelse raw_phrase;
    const full_phrase = try checkRowPhrase(scratch, row, reprojected_phrase) orelse reprojected_phrase;
    // A subagent row names its agents in their colors. A failed row is in
    // the failure style, which comes back after each name.
    const agent_restyle = if (storyCallFailed(row.detail)) style.failure_style else style.text_style;
    const agent_phrase = if (row.detail) |record| if (try subagentRowPhraseParts(scratch, full_phrase, record, row.starts)) |parts|
        try parts.styled(scratch, agent_restyle)
    else
        null else null;
    // A web search's row takes its words from the call's arguments, since
    // core's status cuts a long query and names no site (`webSearchRowText`).
    const search_text: ?WebSearchRowText = if (row.web_search) |call| try webSearchRowText(scratch, call, row.web_search_form) else null;
    const named_phrase = if (search_text) |search|
        search.phrase
    else if (try savedReadRowPhrase(scratch, row)) |saved|
        saved
    else if (try fetchRowPhrase(scratch, full_phrase, row)) |fetch|
        fetch
    else if (try readRowPhrase(scratch, full_phrase, row, merged_read)) |read|
        read
    else if (try editRowPhrase(scratch, full_phrase, row)) |edit|
        edit
    else if (agent_phrase) |agent|
        agent
    else if (try mcpRowPhrase(scratch, full_phrase, row)) |mcp|
        mcp
    else if (try shortenCommandPhrase(scratch, full_phrase, row.detail, row.launch_command, style.text_style)) |short|
        short
    else
        try shownStatusPhrase(scratch, full_phrase, row.detail, style.text_style);
    // A failed call says what it tried, whether its reason came in its
    // status or in its result. A command keeps core's label, such as
    // "Exited 1", which says how it ended.
    const phrase = if (row.detail) |record| if (storyCallFailed(row.detail) and !isShellCommandCall(scratch, record))
        try inFailureStyle(scratch, try couldNotPhrase(scratch, named_phrase, record), style)
    else
        named_phrase else named_phrase;
    // Why a call failed is for the model, which most often fixes it in its
    // next call, so the row says only that it failed; Ctrl+O shows the
    // error. A command or a subagent says why, since how it ended is part of
    // the story, and so does a failure the turn ended on.
    const says_why = if (row.detail) |record|
        isShellCommandCall(scratch, record) or record.activity_kind == .subagent or row.ends_turn
    else
        false;
    const reason = if (!says_why)
        ""
    else if (split_failure) |split|
        try storySafeLine(scratch, firstSentence(split.reason), story_reason_max_bytes)
    else
        try storyFailureReason(scratch, row.detail) orelse "";
    // A pattern searched in several folders names them, so its calls do not
    // look like one search made twice.
    const many_folders = row.identity.kind == .search and row.search_paths.items.len > 1;
    const display = if (many_folders)
        try std.mem.concat(scratch, u8, &.{ phrase, " in ", try searchFolderNames(scratch, row.search_paths.items) })
    else
        phrase;
    const fewer_steps: []const []const u8 = if (reason.len > 0) try fewerStepPhrases(scratch, display, full_phrase, row, style.text_style) else &.{};
    if (row.received_messages > 0) {
        const note = try countNote(scratch, " · ", row.received_messages, pluralWord(row.received_messages, " message", " messages"));
        return .{ .display = try std.mem.concat(scratch, u8, &.{ display, note }), .body = display, .suffix = note, .reason = reason };
    }
    const passed_after_failing = row.failures > 0 and row.detail != null and
        row.detail.?.outcome != null and !storyCallFailed(row.detail);
    // A call that completed after the model repeated it says which try it was.
    const suffix: []const u8 = if (row.joined_calls > 0) try joinedNote(scratch, row) else if (row.count < 2) (if (row.tries > 1) try countNote(scratch, " · ", row.tries, ordinalEnding(row.tries, " try")) else "") else switch (row.identity.kind) {
        .command => if (passed_after_failing)
            // " ×3 · passed on the 3rd run".
            try countNote(scratch, try countNote(scratch, " ×", row.count, " · passed on the "), row.count, ordinalEnding(row.count, " run"))
        else
            try countNote(scratch, " ×", row.count, ""),
        .session => try countNote(scratch, " · ", row.count, " calls"),
        .mcp => try countNote(scratch, " ×", row.count, ""),
        .read, .more_output => try countNote(scratch, " · ", row.count, " parts"),
        .search => if (many_folders) "" else try countNote(scratch, " ×", row.count, ""),
        .output_search => try countNote(scratch, " ×", row.count, ""),
        // One page fetched again, which a joined row counts the same way.
        .fetch => try countNote(scratch, " · ", row.count, " calls"),
        .edit => try countNote(scratch, " · ", row.count, if (row.writes == 0) " edits" else if (row.writes == row.count) " writes" else " changes"),
        // A row of reopened records says how many it holds in its phrase.
        .single, .subagent, .subagent_wait, .commands, .reopened => "",
    };
    const tail = if (search_text) |search| try std.mem.concat(scratch, u8, &.{ search.sites, suffix }) else suffix;
    return .{
        .display = if (tail.len == 0) display else try std.mem.concat(scratch, u8, &.{ display, tail }),
        .body = display,
        .suffix = tail,
        .reason = reason,
        .fewer_steps = fewer_steps,
        // A web search's body is its phrase, since a search row neither
        // fails nor names folders.
        .word_cut = if (search_text) |search| search.words_start else null,
    };
}

/// `before`, `count`, then `after`, such as " ×3" or " +2 more", in
/// `scratch`. It writes through writeCount, so every count shares one format.
fn countNote(scratch: std.mem.Allocator, before: []const u8, count: usize, after: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    writeCount(&out.writer, before, count, after) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// A phrase that says its command has not ended, such as the status line
/// `fx ask` prints when a command starts and never rewrites, core's
/// "Still running" for a run that returned before its command ended, or a
/// check row's "Waiting for" and "Waited for".
fn phraseShowsProgress(phrase: []const u8) bool {
    return std.mem.startsWith(u8, phrase, "Running ") or
        std.mem.startsWith(u8, phrase, still_running_label ++ " ") or
        std.mem.startsWith(u8, phrase, check_running_label ++ " ") or
        std.mem.startsWith(u8, phrase, check_waited_label ++ " ");
}

/// Whether a row's own status already says it failed, as an old record with
/// no exit code can ("Exited 1 make"), so it never gets a ✓.
fn phraseNamesFailure(phrase: []const u8) bool {
    const labels = [_][]const u8{ "Exited ", "Failed", "Couldn't ", "Timed out", "Killed", "Denied", "Cancelled" };
    for (labels) |label| if (std.mem.startsWith(u8, phrase, label)) return true;
    return false;
}

/// The ordinal ending of `number` and the word after it, such as the
/// "rd run" of "3rd run" or the "nd try" of "2nd try".
fn ordinalEnding(number: usize, comptime word: []const u8) []const u8 {
    if (number % 100 >= 11 and number % 100 <= 13) return "th" ++ word;
    return switch (number % 10) {
        1 => "st" ++ word,
        2 => "nd" ++ word,
        3 => "rd" ++ word,
        else => "th" ++ word,
    };
}

/// Command output kept in its escaped form, where text_utils.encodeTerminalSafe
/// writes every control byte, line feeds included, as "\xNN", gets its escaped
/// line feeds back as line breaks, so the reason line can pick one line of it.
/// Text with real line breaks is returned as is.
fn storyOutputLines(scratch: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (findByte(text, '\n') != null) return text;
    if (std.mem.find(u8, text, "\\x0a") == null) return text;
    return std.mem.replaceOwned(u8, scratch, text, "\\x0a", "\n");
}

/// The line of command output that says what went wrong: the first line that
/// reports an error or a failure, such as "Error: timed out" or
/// "main.c:3: error: ...", else the last line where one of `programs`, the
/// programs the command ran, or its shell reports, such as "sed: 1: ...",
/// else the first line that names an error or a failure, else the heading of
/// the list the output ends with (lastListHeading), else the last line.
/// "error" or "fail" inside a longer name, such as "error_code", counts as
/// neither, so a command that prints code does not read as its own error.
fn verdictLine(text: []const u8, programs: []const []const u8) ?[]const u8 {
    var named: ?[]const u8 = null;
    var reported: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        switch (failureWord(trimmed)) {
            .reports => return trimmed,
            .names => if (named == null) {
                named = trimmed;
            },
            .none => {},
        }
        if (programReports(trimmed, programs)) reported = trimmed;
    }
    return reported orelse named orelse lastListHeading(text) orelse lastNonEmptyLine(text);
}

/// The fewest lines a list has under its heading.
const list_heading_min_lines = 2;

/// The words of the heading the output's last list has, without its colon,
/// such as "Tracked paths found" for "Tracked paths found:" and the paths
/// under it. A heading counts when list_heading_min_lines or more lines
/// follow it and none of them ends a sentence, so a closing summary such as
/// "2 files need formatting." stays the reason. A line that looks like code
/// or a key heads nothing: one that is indented, holds "(" or "=", or has the
/// line after it indented under it, as YAML's "spec:", Python's "if x:", and
/// a help text's "Options:" do. Escape sequences count for nothing, so a
/// colored heading counts. Null when the output ends with no such list.
fn lastListHeading(text: []const u8) ?[]const u8 {
    var lines_after: usize = 0;
    var next_indented = false;
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const shown = shownLine(line) orelse continue;
        if (lines_after >= list_heading_min_lines and !next_indented) if (headingWords(line, shown)) |words| return words;
        if (std.mem.findScalar(u8, ".!?", line[shown.last]) != null) return null;
        lines_after += 1;
        next_indented = shown.indented;
    }
    return null;
}

/// A line as the screen shows it, with its escape sequences left out.
const ShownLine = struct {
    /// Whether it starts with a space or a tab.
    indented: bool,
    /// Whether it holds "(" or "=", as code does.
    code_like: bool,
    /// Where its last byte that is not a space is.
    last: usize,
};

/// Null for a line that shows nothing but spaces.
fn shownLine(line: []const u8) ?ShownLine {
    var shown: ShownLine = .{ .indented = false, .code_like = false, .last = 0 };
    var shows_text = false;
    var at_start = true;
    var index: usize = 0;
    while (index < line.len) {
        const byte = line[index];
        if (byte == 0x1b) {
            index = display_width.ansiSequenceEnd(line, index);
            continue;
        }
        if (at_start) shown.indented = byte == ' ' or byte == '\t';
        at_start = false;
        if (byte == '(' or byte == '=') shown.code_like = true;
        if (byte != ' ' and byte != '\t' and byte != '\r') {
            shown.last = index;
            shows_text = true;
        }
        index += 1;
    }
    return if (shows_text) shown else null;
}

/// The words before a heading's colon. Null for a line that heads no list.
fn headingWords(line: []const u8, shown: ShownLine) ?[]const u8 {
    if (line[shown.last] != ':' or shown.indented or shown.code_like) return null;
    const words = std.mem.trimEnd(u8, line[0..shown.last], " \t");
    return if (shownLine(words) == null) null else words;
}

const FailureWord = enum { none, names, reports };

/// Whether `line` holds "error" or "fail" as a word of its own, such as
/// "errors", "failed", or the end of "TypeError", and whether that word
/// reports, starting the line or right before a colon.
fn failureWord(line: []const u8) FailureWord {
    var found: FailureWord = .none;
    for ([_][]const u8{ "error", "fail" }) |stem| {
        var start: usize = 0;
        while (start + stem.len <= line.len) : (start += 1) {
            if (!std.ascii.eqlIgnoreCase(line[start .. start + stem.len], stem)) continue;
            var end = start + stem.len;
            for ([_][]const u8{ "ures", "ure", "ing", "ed", "s" }) |ending| {
                if (end + ending.len <= line.len and std.ascii.eqlIgnoreCase(line[end .. end + ending.len], ending)) {
                    end += ending.len;
                    break;
                }
            }
            const before_ok = start == 0 or !isNameByte(line[start - 1]) or
                (std.ascii.isUpper(line[start]) and (std.ascii.isLower(line[start - 1]) or std.ascii.isDigit(line[start - 1])));
            const after_ok = end == line.len or (!isNameByte(line[end]) and
                !(line[end] == '.' and end + 1 < line.len and std.ascii.isAlphanumeric(line[end + 1])));
            if (!before_ok or !after_ok) continue;
            if (start == 0 or (end < line.len and line[end] == ':')) return .reports;
            found = .names;
        }
    }
    return found;
}

fn isNameByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// Whether `line` is a program speaking for itself, as in "sed: 1: ..." or
/// "/bin/sh: line 1: ...": its first word before a colon names one of
/// `programs` or a shell.
fn programReports(line: []const u8, programs: []const []const u8) bool {
    const colon = std.mem.findScalar(u8, line, ':') orelse return false;
    if (colon == 0 or colon + 1 >= line.len) return false;
    const speaker = line[0..colon];
    if (std.mem.findAny(u8, speaker, " \t") != null) return false;
    const name = std.Io.Dir.path.basenamePosix(speaker);
    for ([_][]const u8{ "sh", "bash", "zsh", "dash", "ksh" }) |shell| if (std.mem.eql(u8, name, shell)) return true;
    for (programs) |program| if (std.mem.eql(u8, name, program)) return true;
    return false;
}

/// The programs a command runs, by name, such as "sed" and "git" for
/// "sed -n 2p f && git status", so its output can tell their own messages.
fn commandPrograms(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ![]const []const u8 {
    const command = storyCommandArg(scratch, record) orelse record.command_display orelse return &.{};
    var steps: std.ArrayList([]const u8) = .empty;
    var raw_steps: usize = 0;
    if (!try collectShortSteps(scratch, command, &steps, &raw_steps, 0)) return &.{};
    var programs: std.ArrayList([]const u8) = .empty;
    for (steps.items) |step| {
        const word = step[0 .. std.mem.findScalar(u8, step, ' ') orelse step.len];
        try programs.append(scratch, std.Io.Dir.path.basenamePosix(word));
    }
    return programs.items;
}

fn lastNonEmptyLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

fn firstNonEmptyLine(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len > 0) return trimmed;
    }
    return null;
}

noinline fn storyCallFailed(detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (record.fallback_disposition != null) return false;
    const failed = if (record.outcome) |outcome| outcome == .failed else false;
    return failed or commandProcessFailed(record);
}

/// A failed non-command row reads "Failed <target>: <error>". Splits it so the
/// row keeps "Failed <target>" and the error moves to the reason line.
const SplitFailure = struct { row: []const u8, reason: []const u8 };

fn splitFailedPhrase(phrase: []const u8, detail: ?*const ToolDetailRecord) ?SplitFailure {
    const record = detail orelse return null;
    if (record.activity_kind == .command or !storyCallFailed(detail)) return null;
    const colon = std.mem.find(u8, phrase, ": ") orelse return null;
    // "Failed: <action>: <error>", as `fx ask` writes it, names no target
    // before its first colon, so the row keeps the whole phrase.
    if (std.mem.eql(u8, std.mem.trim(u8, phrase[0..colon], " "), "Failed")) return null;
    const reason = std.mem.trim(u8, phrase[colon + 2 ..], " ");
    if (reason.len == 0) return null;
    return .{ .row = phrase[0..colon], .reason = reason };
}

/// One plain line that says why a call failed, such as
/// "exit 1 · 1 failed: backoff adds 500ms". Null for calls that did not fail
/// and for failures whose output has no line to show.
/// The most bytes of a failure's reason line, before the row clips it.
const story_reason_max_bytes = 160;

fn storyFailureReason(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) !?[]const u8 {
    const record = detail orelse return null;
    if (!storyCallFailed(detail)) return null;
    if (record.failure_reason) |reason| return try scratch.dupe(u8, reason);

    const is_command = record.activity_kind == .command;
    const line: ?[]const u8 = if (record.result) |result| blk: {
        // Command details keep the plain output, where the line that names
        // the error says the most; other tools lead with their error.
        const programs = if (is_command) try commandPrograms(scratch, record) else &.{};
        const plain_line = if (is_command) verdictLine(try storyOutputLines(scratch, result), programs) else firstNonEmptyLine(result);
        const fields = [_][]const u8{ "output_delta", "error", "message" };
        for (fields) |field_name| {
            const field = jsonObjectField(scratch, result, field_name) catch break :blk plain_line;
            if (field) |value| switch (value) {
                .string => |text| break :blk if (std.mem.eql(u8, field_name, "output_delta")) verdictLine(text, programs) else firstNonEmptyLine(text),
                else => {},
            };
        }
        break :blk null;
    } else null;
    // The row's own status already says how a command ended, such as
    // "Exited 2" or "Timed out", so the reason is only its line of output,
    // by its message alone; Ctrl+O shows the whole output.
    const text = line orelse return null;
    const safe = try storySafeLine(scratch, if (is_command) commandMessage(text) else firstSentence(text), story_reason_max_bytes);
    return if (safe.len == 0) null else safe;
}

/// The text after the first "error" or "fatal" label in `line`, such as
/// "error: ", "error[E0308]: " or "error TS2554: ", when text follows it. A
/// label starts the line or follows ": " or " - ", as in compiler output,
/// so "connection error: timeout" inside a message is no label.
fn afterErrorLabel(line: []const u8) ?[]const u8 {
    for ([_][]const u8{ "error", "fatal" }) |label| {
        var start: usize = 0;
        while (start + label.len <= line.len) : (start += 1) {
            if (!std.ascii.eqlIgnoreCase(line[start .. start + label.len], label)) continue;
            if (start > 0 and !std.mem.endsWith(u8, line[0..start], ": ") and !std.mem.endsWith(u8, line[0..start], " - ")) continue;
            var end = start + label.len;
            // A code after the label: "[E0308]" right after it, or one word
            // after a space, such as "TS2554".
            if (end < line.len and line[end] == '[') {
                end = (std.mem.findScalarPos(u8, line, end, ']') orelse continue) + 1;
            } else if (end < line.len and line[end] == ' ') {
                var code_end = end + 1;
                while (code_end < line.len and isNameByte(line[code_end])) code_end += 1;
                if (code_end > end + 1 and std.mem.startsWith(u8, line[code_end..], ": ")) end = code_end;
            }
            if (!std.mem.startsWith(u8, line[end..], ": ")) continue;
            const message = std.mem.trimStart(u8, line[end + 2 ..], " \t");
            if (message.len > 0) return message;
        }
    }
    return null;
}

/// An error line's message without the words before it that say who spoke
/// and where, so "ls: missing-file: No such file or directory" is "No such
/// file or directory" and "src/main.zig:3:5: error: expected type" is
/// "expected type". The message starts after an "error" or "fatal" with its
/// code, as in "src/main.ts:14:15 - error TS2554: Expected 1 arguments", and
/// after each word with no space that ends in ": " while the text after it
/// has a space. The line stays whole when nothing would be left.
fn commandMessage(line: []const u8) []const u8 {
    var rest = std.mem.trim(u8, line, " \t");
    if (afterErrorLabel(rest)) |message| rest = message;
    while (std.mem.find(u8, rest, ": ")) |colon| {
        const prefix = rest[0..colon];
        if (prefix.len == 0 or std.mem.findAny(u8, prefix, " \t") != null) break;
        const after = std.mem.trimStart(u8, rest[colon + 2 ..], " \t");
        // A word before text with no space is the message's own, as in
        // "undefined: foo" or "KeyError: 'key'", so it stays.
        if (after.len == 0 or std.mem.findAny(u8, after, " \t") == null) break;
        rest = after;
    }
    return rest;
}

/// The first sentence of an error, which says what went wrong. What follows
/// it, such as how to retry, is for the model.
fn firstSentence(text: []const u8) []const u8 {
    var index: usize = 0;
    while (index + 1 < text.len) : (index += 1) {
        if ((text[index] == '.' or text[index] == '!' or text[index] == '?') and text[index + 1] == ' ') return text[0..index];
    }
    return std.mem.trimEnd(u8, text, ".");
}

/// A failed call's row, "Couldn't edit main.zig", from core's "Failed
/// main.zig". A call that names no target says the tool, as in "Couldn't
/// run mcp_tool". The phrase stays as it is when it does not start with
/// "Failed " or the tool's row says it another way.
fn couldNotPhrase(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord) ![]const u8 {
    const failed = "Failed ";
    if (!std.mem.startsWith(u8, phrase, failed) or phrase.len == failed.len) return phrase;
    const verb = failedVerb(scratch, record) orelse return phrase;
    const target = phrase[failed.len..];
    return std.mem.concat(scratch, u8, &.{ "Couldn't ", if (std.mem.eql(u8, target, record.tool_name)) "run" else verb, " ", target });
}

/// What a failed call tried to do, as in "Couldn't edit". Null for a
/// subagent, whose rows say it in their own words.
fn failedVerb(scratch: std.mem.Allocator, record: *const ToolDetailRecord) ?[]const u8 {
    const verbs = [_]struct { tool: []const u8, verb: []const u8 }{
        .{ .tool = "read_file", .verb = "read" },
        .{ .tool = "read_tool_result", .verb = "read" },
        .{ .tool = "write_file", .verb = "write" },
        .{ .tool = "edit_file", .verb = "edit" },
        .{ .tool = "glob_files", .verb = "match" },
        .{ .tool = "grep_files", .verb = "search" },
        .{ .tool = "web_fetch", .verb = "fetch" },
        .{ .tool = "web_search", .verb = "search" },
        .{ .tool = "vision", .verb = "inspect" },
        .{ .tool = "install_skill", .verb = "install" },
        .{ .tool = "ask_user_question", .verb = "ask" },
    };
    for (verbs) |entry| if (std.mem.eql(u8, record.tool_name, entry.tool)) return entry.verb;
    if (std.mem.eql(u8, record.tool_name, "subagent")) return null;
    if (toolbox.isCall(record.tool_name)) {
        for ([_][]const u8{ "open", "run", "search" }) |action| if (storyArgString(scratch, record, action) != null) return action;
        return "use";
    }
    return "run";
}

/// The recap a turn summary leads with: "1 file changed +2 -1 · ran 4
/// commands · ". It has no result mark, since the group headers show how
/// each command ended. Empty when the turn changed and ran nothing.
fn formatTurnRecap(scratch: std.mem.Allocator, tally: StoryTally) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    const changed = tally.changedFiles();
    if (changed > 0) {
        try writeCount(w, "", changed, pluralWord(changed, " file changed", " files changed"));
        if (tally.diff.added > 0) try writeCount(w, " +", tally.diff.added, "");
        if (tally.diff.removed > 0) try writeCount(w, " -", tally.diff.removed, "");
        try w.writeAll(" · ");
    }
    if (tally.commands > 0) {
        try writeCount(w, "ran ", tally.commands, pluralWord(tally.commands, " command · ", " commands · "));
    }
    // A turn that handed its work to subagents did more than explore.
    if (changed == 0 and tally.commands == 0 and tally.subagent_calls == 0 and tally.read_paths.items.len > 0) {
        const reads = tally.read_paths.items.len;
        try writeCount(w, "explored ", reads, pluralWord(reads, " file · ", " files · "));
    }
    const recap = out.written();
    if (recap.len > 0) recap[0] = std.ascii.toUpper(recap[0]);
    return recap;
}

/// Index of the first entry of the turn that the turn summary at
/// `summary_index` ends: the entry after its prompt, or after the turn
/// summary or cancellation before it when the prompt is gone.
fn turnSummaryTurnStart(entries: []const TranscriptEntry, summary_index: usize) usize {
    var turn_start = summary_index;
    while (turn_start > 0) {
        const boundary = switch (entries[turn_start - 1]) {
            .user_turn => true,
            .raw_bytes => |raw| raw.class == .turn_summary or raw.class == .turn_cancellation,
            else => false,
        };
        if (boundary) break;
        turn_start -= 1;
    }
    return turn_start;
}

fn computeTurnRecapText(
    scratch: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    summary_index: usize,
) ![]const u8 {
    const turn_start = turnSummaryTurnStart(entries, summary_index);
    var tally: StoryTally = .{};
    for (entries[turn_start..summary_index]) |entry| {
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        try tally.observe(scratch, entry, detail);
    }
    return formatTurnRecap(scratch, tally);
}

/// Computes the recap for a turn summary about to be appended after `entries`.
/// Caller owns any `.text` slice returned.
pub fn computeTurnRecap(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
) !transcript_blocks.TurnRecap {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    for (details, 0..) |detail, detail_index| {
        const result = try detail_indices.getOrPut(scratch, detail.entry_id);
        if (!result.found_existing) result.value_ptr.* = detail_index;
    }
    const recap = try computeTurnRecapText(scratch, entries, details, &detail_indices, entries.len);
    if (recap.len == 0) return .empty;
    return .{ .text = try alloc.dupe(u8, recap) };
}

/// Inserts the turn recap before the first visible character of a turn
/// summary row, after its indent and any leading style. Null when the turn
/// has nothing to recap or the longer row would not fit `cols`, since the
/// painter shows a turn summary as it is and never wraps it. Caller owns it.
fn recapTurnSummary(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    summary_index: usize,
    cols: u16,
) !?[]u8 {
    const raw = switch (entries[summary_index]) {
        .raw_bytes => |value| value,
        else => return null,
    };
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();

    const recap = switch (raw.turn_recap) {
        .empty => return null,
        .text => |text| text,
        .uncomputed => try computeTurnRecapText(scratch, entries, details, detail_indices, summary_index),
    };
    if (recap.len == 0) return null;

    var insert_at: usize = 0;
    while (insert_at < raw.bytes.len) {
        if (skipSgrSequence(raw.bytes, &insert_at)) continue;
        if (raw.bytes[insert_at] != ' ') break;
        insert_at += 1;
    }
    const recapped = try std.mem.concat(scratch, u8, &.{ raw.bytes[0..insert_at], recap, raw.bytes[insert_at..] });
    if (display_width.visibleWidthIgnoringAnsi(std.mem.trimEnd(u8, recapped, "\n")) > cols) return null;
    return try alloc.dupe(u8, recapped);
}

const GroupBlock = struct {
    bytes: []u8,
    lines: []const transcript_blocks.LineProvenance,
};

fn formatGroupBlock(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    summary: Summary,
    wait_messages: []const usize,
    counted_messages: []bool,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) !GroupBlock {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    var lines: std.ArrayList(transcript_blocks.LineProvenance) = .empty;
    errdefer lines.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // writeGroupBlock has no cleanup of its own, so its many failure points
    // share this one; each `try` here would repeat the cleanup in the binary.
    const header = try writeGroupBlock(alloc, scratch_state.allocator(), &out.writer, &lines, entries, status_indices, details, detail_indices, output_sources, summary, wait_messages, counted_messages, focused_entry_id, collapse_tool_calls, cols, style, styles);
    const bytes = if (collapse_tool_calls) try alloc.dupe(u8, header) else try out.toOwnedSlice();
    errdefer alloc.free(bytes);
    return .{ .bytes = bytes, .lines = try lines.toOwnedSlice(alloc) };
}

/// Writes a group's header and, unless `collapse_tool_calls`, its rows to
/// `out`, and their provenance to `lines`. `wait_messages` are the messages
/// the group's waits took (`joinWaitChain`); `counted_messages` says which of
/// them a row counts (`countWaitMessages`). Returns the header, which lives
/// in `scratch`.
fn writeGroupBlock(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    out: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    output_sources: *const OutputSources,
    summary: Summary,
    wait_messages: []const usize,
    counted_messages: []bool,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    cols: u16,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
) ![]const u8 {
    const retries = try collectStoryRetries(scratch, entries, status_indices, details, detail_indices);
    var unshown: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var rows = try collectStoryRows(scratch, entries, status_indices, details, detail_indices, output_sources, focused_entry_id, &retries, &unshown);
    var search_sites: SearchSites = .{};
    try readWebSearches(scratch, rows.items, &search_sites);
    try joinRepeatedRows(scratch, &rows);
    // A group whose only calls name nothing yet shows nothing until they do.
    if (rows.items.len == 0 and unshown.count() > 0) return "";
    var tally: StoryTally = .{ .search_sites = &search_sites };
    var focused_in_group = false;
    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (statusNamesAsk(entry, detail)) continue;
        if (focused_entry_id == entry_id) focused_in_group = true;
        // A failure the model fixed at once is not counted as a failure, and
        // a call with no row yet is not counted at all.
        if (retries.fixed.contains(entry_id) or unshown.contains(entry_id)) continue;
        try tally.observe(scratch, entry, detail);
    }
    try tally.subagent_rows.note(scratch, rows.items);
    try countWaitMessages(scratch, entries, rows.items, wait_messages, counted_messages);
    for (rows.items) |*row| {
        if (!storyCallFailed(row.detail)) continue;
        row.ends_turn = callEndsTurn(entries, row.status_index);
        if (row.ends_turn and (!isShellCommandCall(scratch, row.detail.?) or shellCallNeverRan(scratch, row.detail.?))) tally.turn_ending_failures += 1;
    }
    var last_command_row: ?usize = null;
    for (rows.items, 0..) |*row, index| {
        if (row.detail) |record| if (isShellCommandCall(scratch, record)) {
            last_command_row = index;
        };
    }
    for (rows.items, 0..) |*row, index| {
        if (index != last_command_row and storyRowCallFailed(scratch, row.detail)) tally.earlier_command_failures += 1;
    }
    if (last_command_row) |index| {
        const row = &rows.items[index];
        tally.last_command_row_failed = storyRowCallFailed(scratch, row.detail) and !shellCallNeverRan(scratch, row.detail.?);
    }

    // A group left with one row needs no summary above it: the row is the
    // header, so nothing is said twice. That holds for a row that names
    // several commands' steps, files, or patterns too, since the header
    // would only repeat its verb; collapsed groups keep their header, which
    // leaves those names out.
    const lone = if (rows.items.len == 1) &rows.items[0] else null;
    const single_row: ?*const StoryRow = if (lone) |row|
        if (!focused_in_group and (!collapse_tool_calls or (row.identity.kind != .commands and !rowListsNames(row)))) row else null
    else
        null;
    const single_text: ?StoryRowText = if (single_row) |row| try storyRowText(scratch, row, style, cols) else null;

    const header = if (single_row) |row| blk: {
        const text = single_text.?;
        const succeeded_command = if (row.detail) |record|
            isShellCommandCall(scratch, record) and record.outcome == .completed and
                !storyCallFailed(row.detail) and !phraseNamesFailure(text.display) and
                !phraseShowsProgress(text.display)
        else
            false;
        // A failure the phrase does not name, such as a status line `fx ask`
        // never rewrites, still shows on the header.
        const unnamed_failure = storyCallFailed(row.detail) and !phraseNamesFailure(text.display);
        const runner_note = try tally.mixedRunnerNote(scratch);
        var single_text_value = text;
        if (tally.isMixedRunner() and row.identity.kind == .command) {
            if (try commandRowLabel(scratch, row.entry, row.detail)) |row_label| {
                const base = baseCommandLabel(row_label);
                if (base.len < row_label.len) {
                    const strip_len = row_label.len - base.len;
                    const suffix_slice = row_label[base.len..];
                    if (std.mem.find(u8, single_text_value.body, suffix_slice)) |at| {
                        const stripped_body = try std.mem.concat(scratch, u8, &.{ single_text_value.body[0..at], single_text_value.body[at + strip_len ..] });
                        single_text_value.body = stripped_body;
                        single_text_value.display = if (single_text_value.suffix.len == 0) stripped_body else try std.mem.concat(scratch, u8, &.{ stripped_body, single_text_value.suffix });
                    }
                }
            }
        }
        const base_mark = if (succeeded_command) " ✓" else if (unnamed_failure) try std.mem.concat(scratch, u8, &.{ " ", try inFailureStyle(scratch, "✗", style) }) else "";
        const mark = if (runner_note.len > 0) try std.mem.concat(scratch, u8, &.{ runner_note, base_mark }) else base_mark;
        var row_style = style;
        const kind_color = rowKindStyle(row, style);
        if (kind_color.len > 0) row_style.marker_style = kind_color;
        break :blk try applySummaryStyle(scratch, try clipStoryRow(scratch, "● ", row, &single_text_value, mark, cols, style), row_style);
    } else if (try formatStoryHeader(scratch, tally, summary, style, collapse_tool_calls)) |story|
        try applySummaryStyle(scratch, try clipStoryHeader(scratch, story, cols), style)
    else
        try formatGroupHeader(scratch, summary, cols, style);
    const header_entry_id = if (single_row) |row| row.entry_id else entries[status_indices[0]].id();
    try lines.append(alloc, .{ .entry = .{ .entry_id = header_entry_id, .entry_class = .tool_status, .projection_part = .group_header } });
    if (collapse_tool_calls) return header;
    try out.writeAll(header);

    const search_form = webSearchChildForm(rows.items, try headerNamesSearchSite(scratch, header, tally));
    if (single_row) |row| {
        try writeRowDetails(alloc, scratch, out, lines, row, "  ", cols, style);
    } else for (rows.items, 0..) |*row, row_index| {
        row.web_search_form = search_form;
        const text = try storyRowText(scratch, row, style, cols);
        const last_static_row = !focused_in_group and row_index + 1 == rows.items.len;
        const clipped = try clipStoryRow(scratch, try kindLead(scratch, row, if (last_static_row) "└" else "├", style), row, &text, "", cols, style);
        try writeChildLine(alloc, out, lines, row.entry_id, style.text_style, clipped, childLineClose(style));
        try writeRowDetails(alloc, scratch, out, lines, row, if (last_static_row) "  " else "│ ", cols, style);
    }

    for (status_indices) |status_index| {
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null) orelse continue;
        if (detail.outcome != .cancelled) continue;

        // A cancelled command's notice names no command, and a stopped
        // wait's names no subagent; its row does. A call whose row names it
        // in the compact row's words, such as a read of saved output or an
        // MCP call, has a notice that names it so too.
        var shown = entry;
        const name = if (isShellCommandCall(scratch, detail) or isWaitAction(scratch, detail)) "" else try cancelledCallName(scratch, rows.items, entry_id);
        if (name) |shown_name| if (try cancelledNotice(scratch, entry.raw_bytes.bytes, shown_name)) |notice| {
            shown.raw_bytes.bytes = notice;
        };
        const terminal = try transcript_blocks.renderEntryToBlock(scratch, shown, cols, styles);
        if (terminal.bytes.len > 0) {
            try lines.append(alloc, .block_separator);
            const count = std.mem.count(u8, std.mem.trimEnd(u8, terminal.bytes, "\n"), "\n") + 1;
            try lines.appendNTimes(alloc, .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_cancel } }, count);
            try out.writeAll("\n\n");
            try out.writeAll(terminal.bytes);
        }
        terminal.deinit(scratch);
    }
    return header;
}

/// What the row of the cancelled call `entry_id` names it by in the compact
/// row's words, such as "github.com output for "npx"", "prompt-turn ·
/// agentclientprotocol.com", or "using Fixture to echo". Null for a call
/// whose row keeps core's name.
fn cancelledCallName(scratch: std.mem.Allocator, rows: []const StoryRow, entry_id: u32) !?[]const u8 {
    const row = for (rows) |*candidate| {
        if (candidate.entry_id == entry_id) break candidate;
    } else return null;
    const phrase = try savedReadRowPhrase(scratch, row) orelse named: {
        const status = try entryStatus(scratch, row.entry) orelse return null;
        break :named try fetchRowPhrase(scratch, status, row) orelse
            try mcpRowPhrase(scratch, status, row) orelse
            return null;
    };
    return withoutPrefix(phrase, cancelled_label ++ " ");
}

/// A row clipped to `cols` behind `lead`, such as "● " or "├ ", with `mark`
/// after it, accented like the status line it stands for. The merge note and
/// the mark stay when the phrase is clipped, like the diff counts.
fn clipStoryRow(scratch: std.mem.Allocator, lead: []const u8, row: *const StoryRow, text: *const StoryRowText, mark: []const u8, cols: u16, style: SummaryStyle) ![]const u8 {
    if (text.reason.len == 0) return clipStoryPhrase(scratch, lead, row, text, mark, cols, style);
    // A failed row says why after its phrase, in the failure style, and
    // before its mark. A command's row names fewer of its steps until its
    // whole reason fits, then the reason clips at the edge. A row with no
    // room for the reason drops it and keeps its steps; Ctrl+O still shows
    // the call's whole error.
    const mark_width = display_width.visibleWidthIgnoringAnsi(mark);
    if (cols <= mark_width * 2) return clipStoryPhrase(scratch, lead, row, text, mark, cols, style);
    const phrase_cols: u16 = @intCast(cols - mark_width);
    const separator = " · ";
    const separator_width = display_width.visibleWidthIgnoringAnsi(separator);
    const reason_width = display_width.visibleWidthIgnoringAnsi(text.reason);
    const all_steps = try clipStoryPhrase(scratch, lead, row, text, "", phrase_cols, style);
    var phrase = all_steps;
    var fewer = text.*;
    for (text.fewer_steps) |body| {
        if (display_width.visibleWidthIgnoringAnsi(phrase) + mark_width + separator_width + reason_width <= cols) break;
        fewer.body = body;
        phrase = try clipStoryPhrase(scratch, lead, row, &fewer, "", phrase_cols, style);
    }
    const used = display_width.visibleWidthIgnoringAnsi(phrase) + mark_width;
    if (used + separator_width + story_reason_min_cols > cols) return std.mem.concat(scratch, u8, &.{ all_steps, mark });
    const reason = try clipSummary(scratch, text.reason, @intCast(cols - used - separator_width));
    return std.mem.concat(scratch, u8, &.{ phrase, style.text_style, separator, try inFailureStyle(scratch, reason, style), mark });
}

/// The fewest cells a failed row gives its reason; with less room the row
/// leaves the reason out.
const story_reason_min_cols = 8;

/// A row's phrase and merge note clipped to `cols` behind `lead`, with
/// `mark` after them, as clipStoryRow writes a row with no reason.
fn clipStoryPhrase(scratch: std.mem.Allocator, lead: []const u8, row: *const StoryRow, text: *const StoryRowText, mark: []const u8, cols: u16, style: SummaryStyle) ![]const u8 {
    const tail = try std.mem.concat(scratch, u8, &.{ text.suffix, mark });
    if (text.word_cut) |words_start| return clipAtWordEnd(scratch, lead, text.body, words_start, tail, cols, style.text_style);
    if (!try entryShowsDiffStats(scratch, row.detail))
        return clipKeepingTail(scratch, try std.mem.concat(scratch, u8, &.{ lead, text.body }), tail, cols, style.text_style);
    const tail_width = display_width.visibleWidthIgnoringAnsi(tail);
    const phrase_cols: u16 = if (cols > tail_width * 2) @intCast(cols - tail_width) else cols;
    const clipped_phrase = try clipKeepingDiffStats(scratch, try std.mem.concat(scratch, u8, &.{ lead, text.body }), phrase_cols);
    const accented = try accentTrailingDiffStats(scratch, clipped_phrase, style.text_style);
    // The counts end their color, so the tail takes the row's style again.
    return if (phrase_cols == cols or tail.len == 0) accented else try std.mem.concat(scratch, u8, &.{ accented, style.text_style, tail });
}

/// Whether the call at `status_index` was the last call of a turn that has
/// ended: no other call follows it before the turn's summary.
fn callEndsTurn(entries: []const TranscriptEntry, status_index: usize) bool {
    for (entries[status_index + 1 ..]) |entry| {
        if (toolStatusEntryId(entry) != null) return false;
        switch (entry) {
            .raw_bytes => |raw| if (raw.class == .turn_summary or raw.class == .turn_cancellation) return true,
            else => {},
        }
    }
    return false;
}

/// The lines under a row: a subagent's model line and the reason its latest
/// call failed, each behind `indent`.
fn writeRowDetails(
    alloc: std.mem.Allocator,
    scratch: std.mem.Allocator,
    writer: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    row: *const StoryRow,
    indent: []const u8,
    cols: u16,
    style: SummaryStyle,
) !void {
    if (subagentStatusContinuation(row.entry, row.detail)) |continuation| {
        const clipped_continuation = try clipSummary(scratch, try std.mem.concat(scratch, u8, &.{ indent, continuation }), cols);
        try writeChildLine(alloc, writer, lines, row.entry_id, style.text_style, clipped_continuation, childLineClose(style));
    }
    for (row.notices.items) |notice| {
        const safe_notice = try terminalSafeText(scratch, notice);
        const clipped_notice = try clipSummary(scratch, try std.mem.concat(scratch, u8, &.{ indent, "├ ", safe_notice }), cols);
        try writeChildLine(alloc, writer, lines, row.entry_id, style.text_style, clipped_notice, childLineClose(style));
    }
}

/// The style that ends a child line in the row text style: a reset, but only
/// when that style sets something.
fn childLineClose(style: SummaryStyle) []const u8 {
    return if (style.text_style.len > 0) style.reset_style else "";
}

/// Writes one line under a group's header: `open`, the text, then `close`.
fn writeChildLine(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    lines: *std.ArrayList(transcript_blocks.LineProvenance),
    entry_id: u32,
    open: []const u8,
    text: []const u8,
    close: []const u8,
) !void {
    try lines.append(alloc, .{ .entry = .{ .entry_id = entry_id, .entry_class = .tool_status, .projection_part = .group_child } });
    try writer.writeByte('\n');
    try writer.writeAll(open);
    try writer.writeAll(text);
    try writer.writeAll(close);
}

/// The minimum tail length accepted as an identity match in
/// reprojectTruncatedCommandPhrase. Genuinely truncated command phrases carry
/// roughly 116 bytes of command prefix (the compact activity bound), so a long
/// threshold cannot reject a real row; it exists to stop a short coincidental
/// tail from rewriting an unrelated one.
const min_reclip_tail_bytes = 16;

/// Returns the longest suffix of `text` that is also a prefix of `base`, when
/// it is long enough to prove the two share a command. O(n^2) over a frozen
/// phrase of at most ~120 bytes; the loop count is bounded and tiny.
fn commandTailMatch(text: []const u8, base: []const u8) ?[]const u8 {
    var len: usize = @min(text.len, base.len);
    while (len >= min_reclip_tail_bytes) : (len -= 1) {
        const tail = text[text.len - len ..];
        if (std.mem.startsWith(u8, base, tail)) return tail;
    }
    return null;
}

/// Substitutes the stored full command for a status phrase that was truncated
/// to the compact activity bound at generation time. Records carry the full
/// display whenever the command is known — captured runs, tty runs, and
/// terminal-session actions — so the phrase can be reclipped to the live
/// terminal width instead of keeping the frozen "..." marker.
///
/// The row's own leading label is preserved ("Running", "Ran", "Exited 1"):
/// the stored action label is a start-time prediction that cannot know the
/// settled outcome, and an active row must never be rewritten to the
/// completed label. Identity is proven by the command itself — the frozen
/// tail is a generation-time prefix of the stored display — which is a
/// stronger guard than comparing the predicted label against the row.
fn reprojectTruncatedCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
) !?[]const u8 {
    const record = detail orelse return null;
    if (!std.mem.endsWith(u8, phrase, "...")) return null;
    const command = record.command_display orelse return null;
    if (command.len == 0) return null;
    const body = phrase[0 .. phrase.len - "...".len];
    const tail = commandTailMatch(body, command) orelse return null;
    const label = body[0 .. body.len - tail.len];
    if (label.len == 0 or label[label.len - 1] != ' ') return null;
    return try std.mem.concat(scratch, u8, &.{ label, command });
}

/// A one-step command up to this many bytes keeps its full text in a row.
const short_command_max_len = 60;

/// What a word means to the short form, from the lists below. A word can be
/// in several, such as `sh`, a shell and an interpreter.
const WordRoles = packed struct(u16) {
    shell_setup: bool = false,
    leading_keyword: bool = false,
    step_keyword: bool = false,
    wrapper: bool = false,
    output_filter: bool = false,
    plain: bool = false,
    shell: bool = false,
    interpreter: bool = false,
    command_operator: bool = false,
    redirection: bool = false,
    _pad: u6 = 0,
};

const word_roles_lists = .{
    .{ "shell_setup", shell_setup_programs },
    .{ "leading_keyword", leading_keywords },
    .{ "step_keyword", step_keywords },
    .{ "wrapper", wrapper_programs },
    .{ "output_filter", output_filter_programs },
    .{ "plain", plain_programs },
    .{ "shell", shell_programs },
    .{ "interpreter", interpreter_programs },
    .{ "command_operator", command_lex.control_operators },
    .{ "redirection", command_lex.redirection_operators },
};

const word_roles_meta = blk: {
    @setEvalBranchQuota(200_000);
    var words: [256][]const u8 = undefined;
    var count: usize = 0;
    var max_len: usize = 0;
    var total_bytes: usize = 0;
    for (word_roles_lists) |list| {
        for (list[1]) |word| {
            const seen = for (words[0..count]) |known| {
                if (std.mem.eql(u8, known, word)) break true;
            } else false;
            if (!seen) {
                words[count] = word;
                count += 1;
                if (word.len > max_len) max_len = word.len;
                total_bytes += word.len + 2;
            }
        }
    }
    break :blk .{ .max_len = max_len, .total_bytes = total_bytes };
};

const WordRolesTable = struct {
    offsets: [word_roles_meta.max_len + 2]u16,
    bytes: [word_roles_meta.total_bytes]u8,
};

/// Every word of the lists below with its roles, packed into one pointer-free
/// byte table grouped by word length so lookups need no `[]const []const u8`
/// slice array in `__DATA_CONST,__const`.
const word_roles_table: WordRolesTable = blk: {
    @setEvalBranchQuota(200_000);
    var words: [256][]const u8 = undefined;
    var roles: [256]WordRoles = undefined;
    var count: usize = 0;
    for (word_roles_lists) |list| {
        for (list[1]) |word| {
            const index = for (words[0..count], 0..) |known, at| {
                if (std.mem.eql(u8, known, word)) break at;
            } else added: {
                words[count] = word;
                roles[count] = .{};
                count += 1;
                break :added count - 1;
            };
            @field(roles[index], list[0]) = true;
        }
    }
    var table: WordRolesTable = undefined;
    var pos: usize = 0;
    for (0..word_roles_meta.max_len + 1) |len| {
        table.offsets[len] = @intCast(pos);
        for (words[0..count], roles[0..count]) |w, role| {
            if (w.len != len) continue;
            @memcpy(table.bytes[pos..][0..len], w);
            pos += len;
            std.mem.writeInt(u16, table.bytes[pos..][0..2], @bitCast(role), .little);
            pos += 2;
        }
    }
    table.offsets[word_roles_meta.max_len + 1] = @intCast(pos);
    break :blk table;
};

noinline fn wordRoles(word: []const u8) WordRoles {
    if (word.len == 0 or word.len > word_roles_meta.max_len) return .{};
    const stride = word.len + 2;
    var pos: usize = word_roles_table.offsets[word.len];
    const end: usize = word_roles_table.offsets[word.len + 1];
    while (pos < end) : (pos += stride) {
        if (std.mem.eql(u8, word_roles_table.bytes[pos..][0..word.len], word)) {
            return @bitCast(std.mem.readInt(u16, word_roles_table.bytes[pos + word.len ..][0..2], .little));
        }
    }
    return .{};
}

/// Programs that change the shell's own state rather than run work, so a
/// step that starts with one says nothing about what the command did.
const shell_setup_programs = [_][]const u8{
    "cd",     "pushd", "popd",  "export",   "set",    "unset",
    "source", ".",     "true",  ":",        "exit",   "wait",
    "trap",   "shopt", "alias", "ulimit",   "umask",  "[",
    "[[",     "test",  "break", "continue", "return",
};

/// Shell words that lead into the command after them.
const leading_keywords = [_][]const u8{
    "if", "then", "else", "elif", "do", "while", "until", "!",
};

/// Shell words whose whole step runs no program of its own, such as a loop's
/// header or its end.
const step_keywords = [_][]const u8{
    "for", "select", "case", "esac", "done", "fi", "in", "function",
};

/// Programs that run the program after them.
const wrapper_programs = [_][]const u8{
    "sudo", "time",    "nohup", "exec",    "command",
    "env",  "builtin", "nice",  "timeout",
};

/// Programs that only reshape the output of the step before a pipe.
const output_filter_programs = [_][]const u8{
    "head",   "tail", "grep", "rg",   "egrep", "fgrep",
    "jq",     "sed",  "awk",  "sort", "uniq",  "wc",
    "cut",    "tr",   "tee",  "less", "more",  "cat",
    "column", "fold", "nl",
};

/// Programs whose next words are arguments, not subcommands.
const plain_programs = [_][]const u8{
    "echo",     "printf",   "cat",   "ls",    "grep",     "rg",
    "find",     "fd",       "sed",   "awk",   "head",     "tail",
    "sleep",    "rm",       "cp",    "mv",    "mkdir",    "rmdir",
    "touch",    "chmod",    "chown", "ln",    "wc",       "sort",
    "uniq",     "cut",      "tr",    "tee",   "xargs",    "which",
    "test",     "pwd",      "date",  "curl",  "wget",     "jq",
    "diff",     "stat",     "du",    "df",    "ps",       "kill",
    "pkill",    "pgrep",    "open",  "tar",   "unzip",    "zip",
    "ssh",      "scp",      "rsync", "file",  "basename", "dirname",
    "realpath", "readlink", "seq",   "watch", "uname",    "whoami",
};

/// Shells whose `-c` flag runs the script that follows it.
const shell_programs = [_][]const u8{
    "sh", "bash", "zsh", "dash", "ksh",
};

/// How deep the short form looks into `sh -c` scripts inside `sh -c` scripts.
const short_command_max_depth = 2;

/// How many `$( )`, `<( )`, and array lists inside one another shortText
/// reads part by part. Deeper ones it only counts its way through, so a
/// command nested without end cannot run the stack out.
const short_text_max_depth = 16;

/// Programs that run a script named by their first argument.
const interpreter_programs = [_][]const u8{
    "sh",      "bash", "zsh", "dash", "fish", "python",
    "python3", "node", "bun", "deno", "ruby", "perl",
    "php",     "tsx",
};

/// One step of a shell command as the short form shows it.
const ShortStep = struct {
    program: []const u8 = "",
    /// The roles of `program`, once it names one.
    program_roles: WordRoles = .{},
    words: [2][]const u8 = .{ "", "" },
    word_count: usize = 0,
    /// The step's own words are done: a flag, a path, or quoted text ended
    /// them, or its program takes none.
    closed: bool = false,
    /// A wrapper such as `timeout` came first, so its flags and its number
    /// are skipped until the program it runs.
    after_wrapper: bool = false,
    /// The wrapper that came first, such as `env`.
    wrapper: []const u8 = "",
    /// git's `-C <dir>` and `-c <key=value>`, and env's `-u <name>`, take
    /// the next token.
    skip_next: bool = false,
    after_pipe: bool = false,
    /// A loop header or a block's end, which the short form leaves out.
    dropped: bool = false,
    /// A shell's `-c` came, so the next token is the script it runs.
    script_flag: bool = false,
    /// The script a `sh -c` step runs, whose own steps the short form shows.
    inline_script: ?[]const u8 = null,
    /// Where the step's first token starts in the lexed text, once it has one.
    start: ?usize = null,
};

fn isWordToken(token: command_lex.ArgvToken) bool {
    if (token.quoted or token.value.len == 0) return false;
    if (!std.ascii.isLower(token.value[0])) return false;
    for (token.value) |byte| {
        if (!(std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '_' or byte == ':')) return false;
    }
    return true;
}

fn looksLikeWrapperArgument(value: []const u8) bool {
    if (value.len == 0) return false;
    if (value[0] == '-') return true;
    // A duration or a count: "30", "5m", "1.5s".
    if (!std.ascii.isDigit(value[0])) return false;
    for (value) |byte| if (!(std.ascii.isDigit(byte) or byte == '.' or std.ascii.isLower(byte))) return false;
    return true;
}

/// A program as the short form names it: the base name of a path, except a
/// script in the current folder ("./build.sh"), which stays as written.
fn shortProgramName(value: []const u8) []const u8 {
    const slash = std.mem.findScalarLast(u8, value, '/') orelse return value;
    if (std.mem.startsWith(u8, value, "./") and slash == 1) return value;
    return value[slash + 1 ..];
}

/// Adds `token`, whose value has `roles`, to `step`.
fn addShortToken(step: *ShortStep, token: command_lex.ArgvToken, roles: WordRoles) void {
    const value = token.value;
    if (step.program.len == 0) {
        if (step.skip_next) {
            step.skip_next = false;
            return;
        }
        if (command_lex.is_safe_env_assignment(value) or isEnvAssignment(value)) return;
        // The `$` of a leading `$( ... )`, whose program comes after it.
        if (!token.quoted and std.mem.eql(u8, value, "$")) return;
        if (step.after_wrapper and looksLikeWrapperArgument(value)) {
            step.skip_next = std.mem.eql(u8, step.wrapper, "env") and isEnvValueOption(value);
            return;
        }
        if (roles.wrapper) {
            step.after_wrapper = true;
            step.wrapper = value;
            return;
        }
        if (!token.quoted and roles.leading_keyword) return;
        if (!token.quoted and roles.step_keyword) {
            step.program = value;
            step.dropped = true;
            step.closed = true;
            return;
        }
        step.program = shortProgramName(value);
        step.program_roles = wordRoles(step.program);
        if (step.program_roles.plain) step.closed = true;
        return;
    }
    if (step.closed) return;
    if (step.script_flag) {
        step.inline_script = value;
        step.closed = true;
        return;
    }
    // `sh -c`, `bash -lc`: the next token is the script the shell runs.
    if (step.word_count == 0 and step.program_roles.shell and !token.quoted and
        value.len > 1 and value[0] == '-' and value[1] != '-' and findByte(value, 'c') != null)
    {
        step.script_flag = true;
        return;
    }
    if (step.skip_next) {
        step.skip_next = false;
        return;
    }
    if (step.word_count == 0 and std.mem.eql(u8, step.program, "git") and token.value.len > 0 and value[0] == '-') {
        step.skip_next = std.mem.eql(u8, value, "-C") or std.mem.eql(u8, value, "-c");
        return;
    }
    if (isWordToken(token)) {
        step.words[step.word_count] = value;
        step.word_count += 1;
        if (step.word_count == step.words.len) step.closed = true;
        return;
    }
    // An interpreter's first argument names the script it runs, quoted or not.
    if (step.word_count == 0 and step.program_roles.interpreter and value.len > 0 and value[0] != '-') {
        step.words[0] = shortProgramName(value);
        if (std.mem.startsWith(u8, step.words[0], "./")) step.words[0] = step.words[0][2..];
        step.word_count = 1;
    }
    step.closed = true;
}

/// Whether `value` sets a variable, as `name=value` or `name+=value`. A name
/// that starts with a digit, as in `69c=$(…)`, is no valid name, so the
/// shell looks for a command by that word and finds none; it names no
/// program either way.
fn isEnvAssignment(value: []const u8) bool {
    const eq = findByte(value, '=') orelse return false;
    const name = if (eq > 0 and value[eq - 1] == '+') value[0 .. eq - 1] else value[0..eq];
    if (name.len == 0) return false;
    for (name) |byte| if (!(byte == '_' or std.ascii.isAlphanumeric(byte))) return false;
    return true;
}

/// env's options whose value is the next word, such as `-u NAME`, so that
/// word is not the program env runs.
fn isEnvValueOption(value: []const u8) bool {
    const options = [_][]const u8{ "-u", "--unset", "-C", "--chdir" };
    for (options) |option| if (std.mem.eql(u8, value, option)) return true;
    return false;
}

/// The program a step runs through a variable the command set, as
/// `R=~/bin/review; $R status` runs `review`: the variable's value, whose
/// base name the step shows. Null when `word` is no variable, or the command
/// did not set it to a program path.
fn variableProgram(scope: *const ShortScope, word: []const u8) ?[]const u8 {
    if (word.len < 2 or word[0] != '$') return null;
    const value = scope.variable(word[1..]) orelse return null;
    const program = shortProgramName(value);
    return if (program.len > 0 and program[0] != '$') value else null;
}

/// The errors of the short-form step walk, which recurses into `sh -c`
/// scripts and so cannot infer them.
const ShortStepError = std.mem.Allocator.Error || std.Io.Writer.Error;

fn finishShortStep(
    scratch: std.mem.Allocator,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    step: ShortStep,
    depth: usize,
    scope: *const ShortScope,
    /// The command's `$( )` scripts that no earlier step had, and where the
    /// step's last token ends.
    substitutions: *ShortSubstitutions,
    end: usize,
) ShortStepError!void {
    // A step that only sets variables, as `mb=$(git merge-base …)`, and a
    // loop's word list run the commands in their `$( )`, which show. A
    // `$( )` in a program's own arguments stays part of them.
    const sets_only = step.program.len == 0 and !step.after_wrapper;
    const loop_list = std.mem.eql(u8, step.program, "for") or std.mem.eql(u8, step.program, "select");
    const own = substitutions.take(step.start, end);
    if ((sets_only or loop_list) and depth < short_command_max_depth) {
        for (own) |substitution| _ = try collectScopedSteps(scratch, substitution.script, steps, raw_steps, depth + 1, scope);
    }
    if (sets_only) return;
    // A `sh -c` step shows the steps of its script, when they lex.
    if (step.inline_script) |script| if (depth < short_command_max_depth) {
        const before = steps.items.len;
        if (try collectScopedSteps(scratch, script, steps, raw_steps, depth + 1, scope) and steps.items.len > before) return;
    };
    raw_steps.* += 1;
    if (step.dropped or step.program.len == 0 or step.program_roles.shell_setup) return;
    // A call to a function the command defined runs its body, which shows.
    if (scope.defines(step.program)) return;
    if (step.after_pipe and step.program_roles.output_filter) return;
    // Words past `word_count` are empty, so they add nothing.
    try steps.append(scratch, try std.mem.concat(scratch, u8, &.{
        step.program,
        if (step.word_count > 0) " " else "",
        step.words[0],
        if (step.word_count > 1) " " else "",
        step.words[1],
    }));
}

/// The closing byte of the expansion that the token at `index` opens: `)`
/// for the `(` of a `$(`, and `}` for a `{` right after a `$` or with no
/// space after it, as in `${name}` and `{1..80}`. A `{ cmd; }` group has the
/// space, so it opens no expansion. Null for other tokens.
fn expansionClose(command: []const u8, tokens: []const command_lex.ArgvToken, index: usize) ?u8 {
    const token = tokens[index];
    if (token.quoted or token.value.len != 1) return null;
    const after_dollar = token.start > 0 and command[token.start - 1] == '$';
    return switch (token.value[0]) {
        '(' => if (after_dollar) ')' else null,
        '{' => if (after_dollar or (token.end < command.len and !command_lex.is_whitespace(command[token.end]))) '}' else null,
        else => null,
    };
}

/// Whether the tokens at `index` are the `()` of a function definition.
fn isFunctionParens(tokens: []const command_lex.ArgvToken, index: usize) bool {
    if (index + 1 >= tokens.len) return false;
    const open = tokens[index];
    const close = tokens[index + 1];
    return !open.quoted and !close.quoted and std.mem.eql(u8, open.value, "(") and std.mem.eql(u8, close.value, ")");
}

/// Whether the token at `index` is the file descriptor of a redirection
/// right after it, as the `2` in `2>&1`.
fn isRedirectionFd(tokens: []const command_lex.ArgvToken, index: usize) bool {
    const token = tokens[index];
    if (token.quoted or token.value.len == 0 or index + 1 >= tokens.len) return false;
    for (token.value) |byte| if (!std.ascii.isDigit(byte)) return false;
    const next = tokens[index + 1];
    return !next.quoted and next.start == token.end and wordRoles(next.value).redirection;
}

fn expansionOpen(close: u8) u8 {
    return if (close == ')') '(' else '{';
}

fn gapHasNewline(command: []const u8, from: usize, to: usize) bool {
    if (from >= to) return false;
    return findByte(command[from..to], '\n') != null;
}

/// A shell command's short form: the first steps it runs, and how many more.
const ShortCommand = struct {
    steps: []const []const u8,
    /// How many steps after `steps` the form leaves out.
    more: usize,
    /// How many steps before `steps` the form leaves out.
    earlier: usize = 0,
};

const short_command_max_steps = 3;

/// The short form as plain text, such as "npm ci, npm run build".
fn shortCommand(scratch: std.mem.Allocator, command: []const u8) !?[]const u8 {
    const short = try shortCommandSteps(scratch, command, command) orelse return null;
    return try formatShortCommand(scratch, short, null);
}

/// Writes a short form, with every step made terminal-safe. With a style,
/// each step takes the shell palette on its own, so every step's program
/// shows in the same color, and the ", " between them stays plain.
fn formatShortCommand(scratch: std.mem.Allocator, short: ShortCommand, base_style: ?[]const u8) ![]const u8 {
    const profile = if (base_style != null) code_highlight_languages.resolve("sh") else null;
    const variant: code_highlight.Theme = if (shared_theme.current().light) .light else .dark;
    var out: std.Io.Writer.Allocating = .init(scratch);
    if (short.earlier > 0) try writeCount(&out.writer, "+", short.earlier, ", ");
    for (short.steps, 0..) |step, position| {
        if (position > 0) try out.writer.writeAll(", ");
        const safe = try terminalSafeText(scratch, step);
        if (profile) |shell| {
            const style = base_style.?;
            try out.writer.writeAll(try code_highlight.highlight(scratch, safe, shell, variant, if (style.len > 0) style else null));
        } else try out.writer.writeAll(safe);
    }
    if (short.more > 0) try writeCount(&out.writer, " +", short.more, " more");
    return out.written();
}

/// The steps a shell command runs, by program and subcommand, without flags,
/// arguments, `cd`, variables, wrappers, and output filters, so
/// "cd desktop && npm ci --no-audit && npm run build -- --mode production"
/// is "npm ci, npm run build". A one-step command whose `shown` text, the
/// command as its row shows it, is at most short_command_max_len bytes keeps
/// that text. A command whose steps it cannot name shows one name instead,
/// from unnamedCommandName, so a row never shows a long command whole. Null
/// when the command keeps its text. The steps live in `scratch`.
fn shortCommandSteps(scratch: std.mem.Allocator, command: []const u8, shown_text: []const u8) !?ShortCommand {
    var steps: std.ArrayList([]const u8) = .empty;
    var raw_steps: usize = 0;
    const lexed = try collectShortSteps(scratch, command, &steps, &raw_steps, 0);
    const lexable = try shortText(scratch, command);
    // The same step twice in a row shows once.
    var shown: std.ArrayList([]const u8) = .empty;
    for (steps.items) |text| {
        if (shown.items.len > 0 and std.mem.eql(u8, shown.items[shown.items.len - 1], text)) continue;
        try shown.append(scratch, text);
    }
    // A here-document's body never shows, however short.
    if (lexed and raw_steps == 1 and shown_text.len <= short_command_max_len and !lexable.here_document) return null;
    if (!lexed or shown.items.len == 0) {
        const name = try scratch.alloc([]const u8, 1);
        name[0] = unnamedCommandName(lexable.text);
        return .{ .steps = name, .more = 0 };
    }
    // A command that is already its own short form keeps its text.
    if (shown.items.len == 1 and (std.mem.eql(u8, shown.items[0], command) or std.mem.eql(u8, shown.items[0], shown_text))) return null;
    const kept = @min(shown.items.len, short_command_max_steps);
    return .{ .steps = shown.items[0..kept], .more = shown.items.len - kept };
}

/// What a row names a command by when it shows none of its steps, as the
/// shell tool's own label does when a call has no command.
const unnamed_command = "command";

/// The name of a command whose steps the short form cannot name, as one that
/// does not lex or only sets variables: the first program its lexed `text`
/// names, such as "python3", or unnamed_command when it names none.
fn unnamedCommandName(text: []const u8) []const u8 {
    var words = std.mem.tokenizeAny(u8, text, command_lex.word_delimiters ++ "{}");
    while (words.next()) |word| {
        const roles = wordRoles(word);
        if (isEnvAssignment(word) or roles.leading_keyword or roles.wrapper) continue;
        if (word[0] == '\'' or word[0] == '"' or word[0] == '$' or word[0] == '-') continue;
        return shortProgramName(word);
    }
    return unnamed_command;
}

/// Appends the steps `command` runs to `steps`, and counts every step it has,
/// shown or not, in `raw_steps`. False when the command does not lex.
fn collectShortSteps(
    scratch: std.mem.Allocator,
    command: []const u8,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    depth: usize,
) ShortStepError!bool {
    return collectScopedSteps(scratch, command, steps, raw_steps, depth, null);
}

/// The functions and variables a script sets, which its later steps and the
/// scripts it runs in a `$( )` or with `sh -c` can use. A script looks in
/// the scope of the command around it after its own, so no scope copies
/// another's.
const ShortScope = struct {
    /// Functions the script defines, such as `p() { sed -n "$1"p f; }`.
    defined: std.StringHashMapUnmanaged(void) = .empty,
    /// The value the script last gave each variable, such as `R=~/bin/review`.
    variables: std.StringHashMapUnmanaged([]const u8) = .empty,
    outer: ?*const ShortScope = null,

    fn defines(self: *const ShortScope, name: []const u8) bool {
        var scope: ?*const ShortScope = self;
        while (scope) |current| {
            if (current.defined.contains(name)) return true;
            scope = current.outer;
        }
        return false;
    }

    fn variable(self: *const ShortScope, name: []const u8) ?[]const u8 {
        var scope: ?*const ShortScope = self;
        while (scope) |current| {
            if (current.variables.get(name)) |value| return value;
            scope = current.outer;
        }
        return null;
    }
};

/// A command's `$( )` scripts, which its steps take in order, each the ones
/// inside its own words.
const ShortSubstitutions = struct {
    all: []const ShortSubstitution,
    next: usize = 0,

    /// The scripts whose `$()` is between `start` and `end`, after it skips
    /// the ones before `start`. A later step's range starts past `end`, so
    /// each script is looked at once.
    fn take(self: *ShortSubstitutions, start: ?usize, end: usize) []const ShortSubstitution {
        const from = start orelse end;
        while (self.next < self.all.len and self.all[self.next].at < from) self.next += 1;
        const first = self.next;
        while (self.next < self.all.len and self.all[self.next].at < end) self.next += 1;
        return self.all[first..self.next];
    }
};

/// collectShortSteps for a script that runs inside a command with `outer`.
fn collectScopedSteps(
    scratch: std.mem.Allocator,
    command: []const u8,
    steps: *std.ArrayList([]const u8),
    raw_steps: *usize,
    depth: usize,
    outer: ?*const ShortScope,
) ShortStepError!bool {
    const lexable = try shortText(scratch, command);
    const source = lexable.text;
    const argv = command_lex.tokenize_argv(scratch, source) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const tokens = argv.tokens;

    var step: ShortStep = .{};
    var scope: ShortScope = .{ .outer = outer };
    var substitutions: ShortSubstitutions = .{ .all = lexable.substitutions };
    // The `case` blocks still open, and whether the words up to the next
    // `)` are a branch's pattern, which runs nothing.
    var open_cases: usize = 0;
    var in_pattern = false;
    var index: usize = 0;
    while (index <= tokens.len) : (index += 1) {
        const at_end = index == tokens.len;
        const token: ?command_lex.ArgvToken = if (at_end) null else tokens[index];
        // The `)` that ends a pattern ends the step before it too, and an
        // `esac` after the last branch closes the block.
        if (in_pattern) if (token) |t| {
            const ends = !t.quoted and (std.mem.eql(u8, t.value, ")") or std.mem.eql(u8, t.value, "esac"));
            if (!ends) continue;
            in_pattern = false;
        };
        // A command substitution, `$( ... )`, and an expansion such as
        // `{1..80}` or `${name}` belong to the word around them, and so
        // does the rest of a word that started before them, as the `-b` of
        // `out=a-$(date)-b`.
        if (!at_end) if (expansionClose(source, tokens, index)) |close| {
            const inside_word = index > 0 and tokens[index - 1].end == tokens[index].start and
                !(!tokens[index - 1].quoted and std.mem.eql(u8, tokens[index - 1].value, "$"));
            var nesting: usize = 0;
            while (index < tokens.len) : (index += 1) {
                const inner = tokens[index];
                if (inner.quoted or inner.value.len != 1) continue;
                if (inner.value[0] == expansionOpen(close)) nesting += 1;
                if (inner.value[0] == close) {
                    nesting -= 1;
                    if (nesting == 0) break;
                }
            }
            if (inside_word) while (index + 1 < tokens.len) {
                const next = tokens[index + 1];
                if (next.start != tokens[index].end) break;
                const next_roles = wordRoles(next.value);
                if (!next.quoted and (next_roles.command_operator or next_roles.redirection)) break;
                index += 1;
            };
            // An expansion core cut off still lets the last step finish.
            if (index == tokens.len) index -= 1;
            continue;
        };
        // `name() { ...; }` defines a function: its body shows, and calls to
        // it are not steps of their own.
        if (!at_end and step.program.len > 0 and step.word_count == 0 and !step.dropped and isFunctionParens(tokens, index)) {
            try scope.defined.put(scratch, step.program, {});
            step.dropped = true;
            index += 1;
            continue;
        }
        const roles: WordRoles = if (token) |t| wordRoles(t.value) else .{};
        const operator = if (token) |t| !t.quoted and roles.command_operator else false;
        const new_line = if (token) |t| index > 0 and gapHasNewline(source, tokens[index - 1].end, t.start) else false;
        if (at_end or operator or new_line) {
            const end = if (index > 0) tokens[index - 1].end else 0;
            try finishShortStep(scratch, steps, raw_steps, step, depth, &scope, &substitutions, end);
            // `;;` ends a `case` branch, so the words up to the next `)`
            // are the next branch's pattern.
            if (operator and open_cases > 0 and std.mem.eql(u8, token.?.value, ";") and index > 0 and
                !tokens[index - 1].quoted and std.mem.eql(u8, tokens[index - 1].value, ";")) in_pattern = true;
            step = .{ .after_pipe = operator and std.mem.eql(u8, token.?.value, "|") };
            if (operator or at_end) continue;
        }
        const t = token.?;
        if (step.start == null) step.start = t.start;
        if (isRedirectionFd(tokens, index)) continue;
        if (step.program.len == 0 and !t.quoted and std.mem.eql(u8, t.value, "function") and index + 1 < tokens.len) {
            try scope.defined.put(scratch, tokens[index + 1].value, {});
            step.program = "function";
            step.dropped = true;
            step.closed = true;
            index += 1;
            continue;
        }
        if (!t.quoted and roles.redirection) {
            // A redirection's target, such as a here-document's delimiter,
            // is not a word of the step.
            index += 1;
            continue;
        }
        // `case WORD in` opens a block whose branches each start with a
        // pattern.
        if (!t.quoted and std.mem.eql(u8, step.program, "case") and std.mem.eql(u8, t.value, "in")) {
            open_cases += 1;
            in_pattern = true;
            continue;
        }
        if (step.program.len == 0) {
            if (!t.quoted and std.mem.eql(u8, t.value, "esac")) open_cases -|= 1;
            if (isEnvAssignment(t.value)) {
                const eq = findByte(t.value, '=').?;
                const name = std.mem.trimEnd(u8, t.value[0..eq], "+");
                try scope.variables.put(scratch, name, t.value[eq + 1 ..]);
            }
            if (variableProgram(&scope, t.value)) |program| {
                var through_variable = t;
                // A token value the lexer made in `scratch`; nothing writes it.
                through_variable.value = @constCast(program);
                through_variable.quoted = false;
                addShortToken(&step, through_variable, wordRoles(program));
                continue;
            }
        }
        addShortToken(&step, t, roles);
    }
    return true;
}

/// A command's text as the short form lexes it, and the scripts of its
/// command substitutions.
const ShortText = struct {
    /// The command without its here-document bodies, its comments, and the
    /// insides of its `$( )`, `<( )`, `>( )`, and array lists, which the
    /// plain lexer cannot read: quotes nest inside `$( )`, and a comment or
    /// a body can hold a lone apostrophe. Each `$( )` stays as an empty
    /// `$()`, and a process substitution as `''`, a file name. A line that
    /// a backslash continues joins the next, and a quote left open at the
    /// end, as in a command core cut short, is closed.
    text: []const u8,
    /// The scripts of the `$()` in `text`, in order.
    substitutions: []const ShortSubstitution,
    /// Whether the command opens a here-document, whose body `text` leaves
    /// out.
    here_document: bool,
};

/// A command substitution's script, and where its `$()` is in the lexed
/// text.
const ShortSubstitution = struct { at: usize, script: []const u8 };

/// `command` as the short form lexes it. The text lives in `scratch`.
fn shortText(scratch: std.mem.Allocator, command: []const u8) std.mem.Allocator.Error!ShortText {
    var scan: ShortTextScan = .{ .scratch = scratch, .command = command, .folded = findByte(command, '\n') == null };
    try scan.run(true, false);
    return .{ .text = scan.out.items, .substitutions = scan.substitutions.items, .here_document = scan.here_document };
}

/// The walk behind shortText. `keep` says whether what it reads goes into
/// the text, which a part it skips, such as a `$( )`, does not.
const ShortTextScan = struct {
    scratch: std.mem.Allocator,
    command: []const u8,
    /// Whether core folded the command's lines into one, so a
    /// here-document's body follows the words of its opening line.
    folded: bool,
    index: usize = 0,
    /// How many parts the scan is inside, up to short_text_max_depth.
    depth: usize = 0,
    out: std.ArrayList(u8) = .empty,
    substitutions: std.ArrayList(ShortSubstitution) = .empty,
    /// Here-documents whose bodies start on the next line.
    here_docs: std.ArrayList(HereDoc) = .empty,
    here_document: bool = false,
    /// The bytes of the last run of line continuations that `escape`
    /// dropped, for `atWordStart`. A `\` and newline that end a comment or a
    /// here-document line are no continuation and never land here.
    joined_from: usize = 0,
    joined_until: usize = 0,
    /// Where the last `$( )`, `$(( ))`, `<( )`, or `>( )` that the scan read
    /// ended, for `atWordStart`. The word goes on after one, so a `#` right
    /// after its `)`, as in `$(echo 1)#2`, starts no comment.
    word_part_end: usize = 0,
    /// Where the words that a `(` looks back to start: past the last comment
    /// or here-document body the scan skipped. A `\` at the end of one joins
    /// no lines, so `#\<newline>a=(` opens an array and `# a=\<newline>(` a
    /// subshell.
    line_start: usize = 0,

    const HereDoc = struct { delimiter: []const u8, strip_tabs: bool };
    const Error = std.mem.Allocator.Error;

    fn emit(self: *ShortTextScan, keep: bool, bytes: []const u8) Error!void {
        if (keep) try self.out.appendSlice(self.scratch, bytes);
    }

    /// Reads to the end, or with `closes`, to the `)` that closes the part
    /// the scan is in.
    fn run(self: *ShortTextScan, keep: bool, closes: bool) Error!void {
        const command = self.command;
        var parens: usize = 0;
        while (self.index < command.len) {
            const rest = command[self.index..];
            const byte = rest[0];
            switch (byte) {
                '\'' => {
                    try self.singleQuoted(keep);
                    continue;
                },
                '"' => {
                    try self.doubleQuoted(keep);
                    continue;
                },
                '\\' => {
                    try self.escape(keep);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(keep);
                        self.word_part_end = self.index;
                        continue;
                    },
                    .substitution => {
                        try self.substitution(keep);
                        self.word_part_end = self.index;
                        continue;
                    },
                    .other => {},
                },
                '#' => if (self.atWordStart()) {
                    // A comment runs to the end of its line.
                    self.index = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                    self.line_start = self.index;
                    continue;
                },
                '<', '>' => if (self.operatorEnd("<(") orelse self.operatorEnd(">(")) |end| {
                    self.index = end;
                    _ = try self.skipToClose();
                    self.word_part_end = self.index;
                    try self.emit(keep, "''");
                    continue;
                } else if (self.operatorEnd("<<<")) |end| {
                    // A here-string opens no here-document.
                    try self.emit(keep, "<<<");
                    self.index = end;
                    continue;
                } else if (self.operatorEnd("<<")) |end| {
                    try self.hereDoc(keep, end);
                    continue;
                },
                '(' => if (self.opensArray()) {
                    // An array's words are values, not commands. A `#` after
                    // its `)` starts a comment.
                    self.index += 1;
                    _ = try self.skipToClose();
                    continue;
                } else if (self.qualifiesWord()) {
                    // A glob qualifier or pattern, as in `test(N.om)` or
                    // `@(a|b)`, belongs to its word, so a `#` right after its
                    // `)` starts no comment.
                    self.index += 1;
                    try self.skipPattern();
                    self.word_part_end = self.index;
                    continue;
                } else if (closes) {
                    parens += 1;
                },
                ')' => if (closes) {
                    if (parens == 0) return;
                    parens -= 1;
                },
                else => {},
            }
            try self.emit(keep, rest[0..1]);
            self.index += 1;
            if (byte == '\n' and self.here_docs.items.len > 0) self.skipHereDocBodies();
        }
    }

    /// Skips the words of a glob qualifier or pattern, past the `)` that
    /// closes it. They are no command's, so a `#` in one starts no comment
    /// and a `<<` opens no here-document, as in `@(#a|b)` or `test(#qN)`, as
    /// arithmetic's pattern part reads them. Quotes, a `\`, a `$( )` or
    /// `$(( ))`, and a nested `(` keep their rule.
    fn skipPattern(self: *ShortTextScan) Error!void {
        const command = self.command;
        var parens: usize = 0;
        while (self.index < command.len) {
            const byte = command[self.index];
            switch (byte) {
                '\'' => {
                    try self.singleQuoted(false);
                    continue;
                },
                '"' => {
                    try self.doubleQuoted(false);
                    continue;
                },
                '\\' => {
                    try self.escape(false);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(false);
                        continue;
                    },
                    .substitution => {
                        try self.substitution(false);
                        continue;
                    },
                    .other => {},
                },
                '(' => parens += 1,
                ')' => {
                    if (parens == 0) {
                        self.index += 1;
                        return;
                    }
                    parens -= 1;
                },
                else => {},
            }
            self.index += 1;
            if (byte == '\n' and self.here_docs.items.len > 0) self.skipHereDocBodies();
        }
    }

    /// Skips past the `)` that closes the part the scan is in. True when
    /// the part closes before the end.
    fn skipToClose(self: *ShortTextScan) Error!bool {
        if (self.depth >= short_text_max_depth) return self.countToClose();
        self.depth += 1;
        defer self.depth -= 1;
        try self.run(false, true);
        if (self.index == self.command.len) return false;
        self.index += 1;
        return true;
    }

    /// skipToClose for a part too deep to read: it counts the parentheses
    /// and quotes up to the part's `)`, with no recursion. True when the
    /// part closes before the end.
    fn countToClose(self: *ShortTextScan) Error!bool {
        const command = self.command;
        // The `)` or `"` that closes each part the count is inside.
        var closers: std.ArrayList(u8) = .empty;
        try closers.append(self.scratch, ')');
        while (self.index < command.len) {
            const byte = command[self.index];
            self.index += 1;
            if (byte == '\\') {
                self.index = @min(self.index + 1, command.len);
                continue;
            }
            if (closers.last().? == '"') {
                if (byte == '"') _ = closers.pop();
                const open = command_lex.skipLineContinuations(command, self.index);
                if (byte == '$' and open < command.len and command[open] == '(') {
                    try closers.append(self.scratch, ')');
                    self.index = open + 1;
                }
                continue;
            }
            switch (byte) {
                '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                '"' => try closers.append(self.scratch, '"'),
                '(' => try closers.append(self.scratch, ')'),
                ')' => {
                    _ = closers.pop();
                    if (closers.items.len == 0) return true;
                },
                else => {},
            }
        }
        return false;
    }

    /// Where `operator` ends when it starts at the scan's byte, or null. A line
    /// continuation may come between its bytes, as in `<\<newline><`, since
    /// the shell removes it first.
    fn operatorEnd(self: *const ShortTextScan, operator: []const u8) ?usize {
        var at = self.index;
        for (operator, 0..) |byte, position| {
            if (position > 0) at = command_lex.skipLineContinuations(self.command, at);
            if (at >= self.command.len or self.command[at] != byte) return null;
            at += 1;
        }
        return at;
    }

    /// What the `$` at the scan opens. A line continuation may come between
    /// its bytes, as in `$\<newline>(`, since the shell removes it first.
    fn dollarOpens(self: *const ShortTextScan) enum { arithmetic, substitution, other } {
        const open = command_lex.skipLineContinuations(self.command, self.index + 1);
        if (open >= self.command.len or self.command[open] != '(') return .other;
        return if (command_lex.byteAfterContinuations(self.command, open + 1) == '(') .arithmetic else .substitution;
    }

    /// A `$( )`, which stays as `$()`. The scan keeps the script of one in
    /// the text it keeps, for the step the script belongs to.
    fn substitution(self: *ShortTextScan, keep: bool) Error!void {
        self.index = command_lex.skipLineContinuations(self.command, self.index + 1) + "(".len;
        const start = self.index;
        const closed = try self.skipToClose();
        const script_end = if (closed) self.index - 1 else self.index;
        if (keep) try self.substitutions.append(self.scratch, .{ .at = self.out.items.len, .script = self.command[start..script_end] });
        try self.emit(keep, "$()");
    }

    fn singleQuoted(self: *ShortTextScan, keep: bool) Error!void {
        const close = std.mem.findScalarPos(u8, self.command, self.index + 1, '\'');
        const end = if (close) |at| at + 1 else self.command.len;
        try self.emit(keep, self.command[self.index..end]);
        if (close == null) try self.emit(keep, "'");
        self.index = end;
    }

    /// A double-quoted string, whose `$( )` holds quotes of its own.
    fn doubleQuoted(self: *ShortTextScan, keep: bool) Error!void {
        try self.emit(keep, "\"");
        self.index += 1;
        while (self.index < self.command.len) {
            const rest = self.command[self.index..];
            switch (rest[0]) {
                '"' => {
                    try self.emit(keep, "\"");
                    self.index += 1;
                    return;
                },
                '\\' => {
                    try self.escape(keep);
                    continue;
                },
                '$' => switch (self.dollarOpens()) {
                    .arithmetic => {
                        try self.arithmetic(keep);
                        continue;
                    },
                    .substitution => {
                        try self.substitution(keep);
                        continue;
                    },
                    .other => {},
                },
                else => {},
            }
            try self.emit(keep, rest[0..1]);
            self.index += 1;
        }
        try self.emit(keep, "\"");
    }

    /// A backslash and the byte it quotes. One before a newline joins the
    /// two lines, and one at the very end, as in a command core cut short,
    /// quotes nothing, so both drop out.
    fn escape(self: *ShortTextScan, keep: bool) Error!void {
        const next = self.index + 1;
        if (next < self.command.len and self.command[next] == '\n') {
            if (self.index != self.joined_until) self.joined_from = self.index;
            self.joined_until = next + 1;
        } else if (next < self.command.len) {
            try self.emit(keep, self.command[self.index .. next + 1]);
        }
        self.index = @min(next + 1, self.command.len);
    }

    /// `$(( ... ))`, whose `<<` is a shift, not a here-document. It stays as
    /// `$(())`, as a `$( )` stays as `$()`: its words run no step, and a quote
    /// of a `$( )` inside it, as in `"$(( $(printf "1") ))"`, must not end the
    /// quotes around it. A `\` outside single quotes takes the byte after it,
    /// and a quoted `(` or `)`, as in `$(printf ")")`, opens or closes nothing.
    /// In a `$( )` inside it the words are a command's: a `#` that starts a
    /// word starts a comment, as in `$(( 1 + $(echo 2 # don't) ))`, and a
    /// quote in the comment opens nothing. A `#` right after a part that
    /// closes inside a word, as in `$(echo 1)#2`, `<(echo 1)#2`,
    /// `"$(echo 1)"#2`, or `@(a|b)#2`, is part of the word; after a
    /// subshell's `)`, as in `(echo 2)#note`, it starts a comment. In the
    /// arithmetic itself a `#` is part of a number, as in `16#ff`.
    fn arithmetic(self: *ShortTextScan, keep: bool) Error!void {
        const command = self.command;
        // Each part open at the scan, innermost last: one entry for each `(`
        // of arithmetic, one for each `$(`, `<(`, or `>(` of a command, each
        // `(` of a subshell in it, and each `(` of a glob qualifier or pattern
        // that belongs to a word, as in `test(N)` or `@(a|b)`, and one for
        // each pair of double quotes, so quotes inside a `$( )` in double
        // quotes are their own.
        const Part = enum { arithmetic, command, subshell, pattern, double };
        var parts: std.ArrayList(Part) = .empty;
        // The scan is at the `$` of `$((`.
        self.index = arithmeticOpener(command, self.index) orelse self.index + 1;
        try parts.appendSlice(self.scratch, &.{ .arithmetic, .arithmetic });
        // Whether the byte at the scan starts a word of a command.
        var word_start = false;
        while (self.index < command.len and parts.items.len > 0) {
            const byte = command[self.index];
            if (byte == '\\') {
                // A line continuation joins the word around it.
                if (self.index + 1 < command.len and command[self.index + 1] != '\n') word_start = false;
                self.index = @min(self.index + 2, command.len);
                continue;
            }
            if (byte == '$') {
                if (arithmeticOpener(command, self.index)) |end| {
                    try parts.appendSlice(self.scratch, &.{ .arithmetic, .arithmetic });
                    self.index = end;
                    word_start = false;
                    continue;
                }
                const open = command_lex.skipLineContinuations(command, self.index + 1);
                if (open < command.len and command[open] == '(') {
                    try parts.append(self.scratch, .command);
                    self.index = open + 1;
                    word_start = true;
                    continue;
                }
            }
            self.index += 1;
            const part = parts.items[parts.items.len - 1];
            const closes = switch (part) {
                .double => byte == '"',
                .arithmetic, .command, .subshell, .pattern => byte == ')',
            };
            if (closes) {
                _ = parts.pop();
                // The word goes on after a `$( )`, quotes, arithmetic, or a
                // pattern that closes in it, and a new one starts after a
                // subshell.
                word_start = part == .subshell;
                continue;
            }
            switch (part) {
                .double => {},
                // A pattern's words are no command's, so a `#` in one starts
                // no comment, as in arithmetic.
                .arithmetic, .pattern => switch (byte) {
                    '(' => try parts.append(self.scratch, part),
                    '"' => try parts.append(self.scratch, .double),
                    '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                    else => {},
                },
                .command, .subshell => {
                    // A `<( )` or `>( )` runs a command, and the word goes on
                    // after it, as after a `$( )`.
                    if (byte == '<' or byte == '>') {
                        const open = command_lex.skipLineContinuations(command, self.index);
                        if (open < command.len and command[open] == '(') {
                            try parts.append(self.scratch, .command);
                            self.index = open + 1;
                            word_start = true;
                            continue;
                        }
                    }
                    switch (byte) {
                        '#' => if (word_start) {
                            self.index = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                            self.line_start = self.index;
                        },
                        '(' => {
                            // A `(` right after a word's byte opens a glob
                            // qualifier or pattern of that word, as `run`
                            // reads it. An array's `(`, as in `a=(1 # one`,
                            // and a function's empty `( )` open a part whose
                            // words keep the comment rule, as a subshell's do.
                            // A `(` that starts a word opens a subshell: a
                            // `\` at the end of a comment joins no lines, so
                            // the words before it end at the comment's newline.
                            const line = self.wordsSinceLineStart();
                            const open = (self.index - 1) -| self.line_start;
                            const pattern = !word_start and command_lex.opensPatternAfterWordAt(line, open);
                            try parts.append(self.scratch, if (pattern) .pattern else .subshell);
                        },
                        '"' => try parts.append(self.scratch, .double),
                        '\'' => self.index = if (std.mem.findScalarPos(u8, command, self.index, '\'')) |at| at + 1 else command.len,
                        else => {},
                    }
                    word_start = std.mem.findScalar(u8, command_lex.word_delimiters, byte) != null;
                },
            }
        }
        try self.emit(keep, "$(())");
    }

    /// Where the `$((` that starts at `at` ends, or null when `at` starts
    /// none. A line continuation may come between its bytes.
    fn arithmeticOpener(command: []const u8, at: usize) ?usize {
        if (at >= command.len or command[at] != '$') return null;
        const first = command_lex.skipLineContinuations(command, at + 1);
        if (first >= command.len or command[first] != '(') return null;
        const second = command_lex.skipLineContinuations(command, first + 1);
        if (second >= command.len or command[second] != '(') return null;
        return second + 1;
    }

    /// A here-document's `<<` and delimiter, which stay as `<< ''`. Its body
    /// is on the lines after the one that opens it, and drops out there. In
    /// a command core folded into one line, the body runs on from here to
    /// the delimiter as a word of its own, or to the end, and drops out, and
    /// what comes after it starts a new line. `operator_end` is where its `<<`
    /// ends. A line continuation may come before the `-` of `<<-`, among the
    /// blanks, and in the delimiter.
    fn hereDoc(self: *ShortTextScan, keep: bool, operator_end: usize) Error!void {
        const command = self.command;
        var scan = command_lex.skipLineContinuations(command, operator_end);
        const strip_tabs = scan < command.len and command[scan] == '-';
        if (strip_tabs) scan += 1;
        while (true) {
            scan = command_lex.skipLineContinuations(command, scan);
            if (scan >= command.len or (command[scan] != ' ' and command[scan] != '\t')) break;
            scan += 1;
        }
        // The delimiter is one word, with its quotes and escapes taken out.
        var delimiter: std.ArrayList(u8) = .empty;
        var delimiter_quote: u8 = 0;
        while (scan < command.len and command[scan] != '\n') : (scan += 1) {
            const c = command[scan];
            if (delimiter_quote == '"' and c == '\\' and scan + 1 < command.len) {
                // In double quotes a line continuation goes, a `\` before `"`, `\`, `$`, or a
                // backquote quotes it, and any other `\` stays.
                const next = command[scan + 1];
                if (next == '\n' or std.mem.findScalar(u8, "\"\\$`", next) != null) {
                    scan += 1;
                    if (next != '\n') try delimiter.append(self.scratch, next);
                    continue;
                }
            }
            if (delimiter_quote != 0) {
                if (c == delimiter_quote) delimiter_quote = 0 else try delimiter.append(self.scratch, c);
                continue;
            }
            if (c == '\'' or c == '"') {
                delimiter_quote = c;
                continue;
            }
            if (c == '\\') {
                // A line continuation joins the word, and any other `\` quotes the byte after it.
                if (scan + 1 < command.len) {
                    scan += 1;
                    if (command[scan] != '\n') try delimiter.append(self.scratch, command[scan]);
                }
                continue;
            }
            if (std.mem.findScalar(u8, command_lex.word_delimiters, c) != null) break;
            try delimiter.append(self.scratch, c);
        }
        self.index = scan;
        try self.emit(keep, "<< ''");
        if (delimiter.items.len == 0) return;
        self.here_document = true;
        if (!self.folded) return self.here_docs.append(self.scratch, .{ .delimiter = delimiter.items, .strip_tabs = strip_tabs });
        self.index = foldedBodyEnd(command, scan, delimiter.items);
        self.line_start = self.index;
        try self.emit(keep, "\n");
    }

    /// Skips the bodies of the here-documents the line before opened, one
    /// after another, each up to and with its delimiter line.
    fn skipHereDocBodies(self: *ShortTextScan) void {
        const command = self.command;
        for (self.here_docs.items, 0..) |here_doc, position| {
            // The next body starts after the line that closed the last one.
            if (position > 0 and self.index < command.len) self.index += 1;
            while (self.index < command.len) {
                const line_end = std.mem.findScalarPos(u8, command, self.index, '\n') orelse command.len;
                // A `\r` stays in the line, as in the delimiter: only a line
                // that is the delimiter, `\r` and all, closes the document.
                var line = command[self.index..line_end];
                if (here_doc.strip_tabs) line = std.mem.trimStart(u8, line, "\t");
                self.index = line_end;
                if (std.mem.eql(u8, line, here_doc.delimiter)) break;
                if (self.index < command.len) self.index += 1;
            }
        }
        self.here_docs.clearRetainingCapacity();
        // The newline after the last closing line follows the opening line,
        // which already ended with one.
        if (self.index < command.len) self.index += 1;
        self.line_start = self.index;
    }

    /// Whether a word starts at the scan's byte, so a `#` there opens a
    /// comment. A line continuation that `escape` dropped just before it
    /// joins it to the word before, so `a\<newline>#b` is the word `a#b`.
    /// A `\` that ends a comment or a here-document line joins nothing.
    /// The `)` of a `$( )`, `$(( ))`, `<( )`, or `>( )` ends no word, but a
    /// subshell's does. A blank or an operator that a `\` quotes is part of
    /// the word, as in `x\ #y`; a `\` of the comment or here-document line
    /// before `line_start` quotes nothing.
    fn atWordStart(self: *const ShortTextScan) bool {
        const at = self.joinedAt();
        if (at == 0) return true;
        if (at == self.word_part_end) return false;
        if (at <= self.line_start) return true;
        return command_lex.delimitsWordAt(self.wordsSinceLineStart(), at - 1 - self.line_start);
    }

    /// The scan's byte, or the start of the line continuations that `escape`
    /// dropped just before it, so the byte before that is the one the shell
    /// reads before the scan's byte.
    fn joinedAt(self: *const ShortTextScan) usize {
        return if (self.index == self.joined_until) self.joined_from else self.index;
    }

    /// Whether the `(` at the scan follows a word with no space, as a zsh
    /// glob qualifier or a ksh pattern does, and is no function's empty `()`.
    /// A line continuation may come before or after the `(`, and the
    /// look-back stops at `line_start`, as in `opensArray`. Right after a
    /// part that closes in the word, as the `)` of `$(echo /tmp)` or of a
    /// glob qualifier in `/tmp(N)(.)`, the `(` follows the word.
    fn qualifiesWord(self: *const ShortTextScan) bool {
        const at = self.joinedAt();
        if (at > 0 and at == self.word_part_end) {
            return command_lex.opensPatternAfterWordAt(self.wordsSinceLineStart(), self.index -| self.line_start);
        }
        return command_lex.qualifiesWordAt(self.wordsSinceLineStart(), at -| self.line_start, self.index + 1 -| self.line_start);
    }

    /// Whether the `(` at the scan opens an array's words, as in
    /// `files=(a b)`, where a line continuation may come before the `(`,
    /// the `=`, or the `+`, and in the name, but not at the end of a comment
    /// or here-document line before them (`line_start`).
    fn opensArray(self: *const ShortTextScan) bool {
        return command_lex.opensArrayAt(self.wordsSinceLineStart(), self.joinedAt() -| self.line_start);
    }

    /// The command from `line_start` on, for a rule that looks back from a
    /// `(`: it never reads into the comment or here-document line before.
    fn wordsSinceLineStart(self: *const ShortTextScan) []const u8 {
        return self.command[@min(self.line_start, self.command.len)..];
    }
};

/// Where a here-document's body ends in a command core folded into one
/// line: after its delimiter as a word of its own, past `from`, or at the
/// end when core cut the command short first.
fn foldedBodyEnd(command: []const u8, from: usize, delimiter: []const u8) usize {
    var at = from;
    while (std.mem.findPos(u8, command, at, delimiter)) |found| : (at = found + 1) {
        const end = found + delimiter.len;
        if (found > from and command[found - 1] == ' ' and (end == command.len or command[end] == ' ')) return end;
    }
    return command.len;
}

/// Replaces the command a command row ends with by its short form, so a long
/// command does not fill the row, and colors each step. `base_style` is the
/// row's text style, as for highlightCommandPhrase. `launch_command` is the
/// command a session's run sent, for a later call to the session. The full
/// command stays in Ctrl+O and in approval prompts. Null when the row keeps
/// its full command.
fn shortenCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    launch_command: ?[]const u8,
    base_style: []const u8,
) !?[]const u8 {
    const parts = try shortPhraseParts(scratch, phrase, detail, launch_command) orelse return null;
    return try formatShortPhrase(scratch, parts, base_style);
}

/// A command row's label, such as "Exited 1 ", and its command's short form.
const ShortPhrase = struct { label: []const u8, short: ShortCommand };

/// The label and short form shortenCommandPhrase writes. Null when the row
/// keeps its full command.
fn shortPhraseParts(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    launch_command: ?[]const u8,
) !?ShortPhrase {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    const display = rowCommandDisplay(record) orelse return null;
    const label = commandPhraseLabel(phrase, display) orelse return null;
    // Lex the command as the model sent it. The display folds its lines into
    // one, which would turn a comment line into a comment over the whole
    // command.
    const source = storyCommandArg(scratch, record) orelse launch_command orelse display;
    const short = try shortCommandSteps(scratch, source, display) orelse return null;
    return .{ .label = label, .short = short };
}

fn formatShortPhrase(scratch: std.mem.Allocator, parts: ShortPhrase, base_style: []const u8) ![]const u8 {
    return std.mem.concat(scratch, u8, &.{ parts.label, try formatShortCommand(scratch, parts.short, base_style) });
}

/// The phrases of a row that shows its command's short form, `shown`, with
/// one step fewer named each time, down to one: "Exited 1 git add, echo +7
/// more", then "Exited 1 git add +8 more", for "Exited 1 git add, echo,
/// check-public-surface.sh +6 more". Empty for any other row.
fn fewerStepPhrases(scratch: std.mem.Allocator, shown: []const u8, full_phrase: []const u8, row: *const StoryRow, base_style: []const u8) ![]const []const u8 {
    var parts = try shortPhraseParts(scratch, full_phrase, row.detail, row.launch_command) orelse return &.{};
    if (!std.mem.eql(u8, shown, try formatShortPhrase(scratch, parts, base_style))) return &.{};
    var phrases: std.ArrayList([]const u8) = .empty;
    while (parts.short.steps.len > 1) {
        parts.short.steps = parts.short.steps[0 .. parts.short.steps.len - 1];
        parts.short.more += 1;
        try phrases.append(scratch, try formatShortPhrase(scratch, parts, base_style));
    }
    return phrases.items;
}

/// Shell-highlight the command portion of a command phrase ("Running <cmd>",
/// "Ran <cmd>"). The leading action word and connector stay in the row's
/// ambient style; only the command's syntax tokens pick up palette colors.
/// `base_style` (the row's text style, when any) is re-established after every
/// token close so untokenized text keeps the row's color.
/// Multi-word status labels that can lead a command row when no label was
/// recorded. Mirrors the terminal-outcome labels composed in
/// tool_admission.permissionDeniedStatusLabel and the lifecycle rows.
const known_multiword_labels = [_][]const u8{
    "Denied by auto agent",
    "Review evidence incomplete",
    "Permission required",
    safety_caution_label,
    "Review unavailable",
    "Timed out",
    still_running_label,
};

/// Core's label for a command the safety review held
/// (`permissionDeniedStatusLabel` in src/core/agent/runtime/tool_admission.zig).
const safety_caution_label = "Safety caution";
/// Why a held command's row says it was held.
const safety_caution_note = " · safety caution";

/// A command the safety review held, as "Held python3 · safety caution":
/// what happened to the command, then why, so core's label does not read
/// as part of the command. Null for any other row.
fn heldCommandRowText(scratch: std.mem.Allocator, phrase: []const u8, record: *const ToolDetailRecord, launch_command: ?[]const u8, style: SummaryStyle) !?StoryRowText {
    if (record.outcome != .denied or !isShellCommandCall(scratch, record)) return null;
    const label = safety_caution_label ++ " ";
    if (!std.mem.startsWith(u8, phrase, label)) return null;
    // Core cuts a long command short in its row; the short form needs it whole.
    const full_phrase = try reprojectTruncatedCommandPhrase(scratch, phrase, record) orelse phrase;
    const shown = try shortenCommandPhrase(scratch, full_phrase, record, launch_command, style.text_style) orelse
        try shownStatusPhrase(scratch, full_phrase, record, style.text_style);
    if (!std.mem.startsWith(u8, shown, label)) return null;
    return try heldRowText(scratch, shown[label.len..]);
}

/// "Held <name> · safety caution": what happened to the call, then why.
fn heldRowText(scratch: std.mem.Allocator, name: []const u8) !StoryRowText {
    const body = try std.mem.concat(scratch, u8, &.{ "Held ", name });
    return .{ .display = try std.mem.concat(scratch, u8, &.{ body, safety_caution_note }), .body = body, .suffix = safety_caution_note };
}

fn knownLabelPrefix(phrase: []const u8) ?usize {
    for (known_multiword_labels) |label| {
        if (std.mem.startsWith(u8, phrase, label) and phrase.len > label.len and phrase[label.len] == ' ')
            return label.len;
    }
    return null;
}

/// A status phrase as a row or a Ctrl+O line draws it: a command with its
/// syntax colored, else the phrase terminal-safe. The phrase is core's status
/// line, which can hold a model's words, such as a search's query, so a C1
/// control or another byte the terminal acts on shows as its escape (RULES.md
/// R4.6). Code that reads the phrase, to match a label or a command, reads it
/// as core wrote it.
fn shownStatusPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    base_style: []const u8,
) ![]const u8 {
    return try highlightCommandPhrase(scratch, phrase, detail, base_style) orelse try terminalSafeText(scratch, phrase);
}

/// A command's phrase with its command's syntax colored, terminal-safe; null
/// when the phrase names no command or the command has nothing to color.
fn highlightCommandPhrase(
    scratch: std.mem.Allocator,
    phrase: []const u8,
    detail: ?*const ToolDetailRecord,
    base_style: []const u8,
) !?[]const u8 {
    const record = detail orelse return null;
    if (record.activity_kind != .command) return null;
    // Prefer the recorded action label so multi-word labels ("Timed out")
    // split at the true boundary. Otherwise trust the stored command text:
    // prose-prefixed rows ("Reading project instructions before continuing:
    // <cmd>") end with it. Then known multi-word labels, then first space.
    const label_end = if (record.command_action_label) |action| blk: {
        if (std.mem.startsWith(u8, phrase, action) and phrase.len > action.len and phrase[action.len] == ' ') {
            if (record.command_placement) |placement| {
                if (placement.runnerPhrase()) |suffix| {
                    const after_action = phrase[action.len + 1 ..];
                    if (std.mem.startsWith(u8, after_action, suffix) and after_action.len > suffix.len and after_action[suffix.len] == ' ') {
                        break :blk action.len + 1 + suffix.len;
                    }
                }
            }
            break :blk action.len;
        }
        break :blk null;
    } else null;
    const display_end = if (rowCommandDisplay(record)) |display|
        if (commandPhraseLabel(phrase, display)) |label| label.len - 1 else null
    else
        null;
    const split = label_end orelse display_end orelse knownLabelPrefix(phrase) orelse findByte(phrase, ' ') orelse return null;
    if (split + 1 >= phrase.len) return null;
    const command = try terminalSafeText(scratch, phrase[split + 1 ..]);
    const theme = shared_theme.current();
    const profile = code_highlight_languages.resolve("sh") orelse return null;
    const variant: code_highlight.Theme = if (theme.light) .light else .dark;
    // Commands without tokens keep their exact plain bytes.
    const plain = try code_highlight.highlight(scratch, command, profile, variant, null);
    if (std.mem.eql(u8, plain, command)) return null;
    const highlighted = try code_highlight.highlight(
        scratch,
        command,
        profile,
        variant,
        if (base_style.len > 0) base_style else null,
    );
    return try std.mem.concat(scratch, u8, &.{ try terminalSafeText(scratch, phrase[0..split]), " ", highlighted });
}

/// One expanded child as complete logical rows. Expanded rows are never
/// clipped; materializeExpandedOverride wraps them to the live width.
/// Ctrl+O's line for one tool call: its state mark, then its phrase at the
/// two-column indent responses use, with no tree marks, and any status
/// continuation under the four-column detail indent.
pub fn formatExpandedChild(
    alloc: std.mem.Allocator,
    entry: TranscriptEntry,
    detail: ?*const ToolDetailRecord,
) ![]u8 {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    const raw_phrase = switch (entry) {
        .raw_bytes => |raw| try normalizeStatusPhrase(scratch, raw.bytes),
        else => null,
    } orelse if (detail) |record| record.tool_name else "tool activity";
    const phrase = try reprojectTruncatedCommandPhrase(
        scratch,
        raw_phrase,
        detail,
    ) orelse raw_phrase;
    // A reopened record keeps its row's words and adds the record's ID.
    const reopened = if (detail) |record| try reopenedCall(scratch, record) else null;
    // Expanded rows carry no ambient text style, so tokens highlight over the
    // terminal default foreground.
    const search = if (detail) |record| try webSearchCall(scratch, record) else null;
    const display_phrase = if (reopened) |call|
        try std.mem.concat(scratch, u8, &.{ call.phrase, " (", call.id, ")" })
    else if (search) |call|
        (try webSearchRowText(scratch, call, .lone)).phrase
    else
        try shownStatusPhrase(scratch, phrase, detail, "");
    const marker = statusMarker(entry);
    // A colored mark ends its color before the phrase.
    const marker_reset = if (findByte(marker, 0x1b) != null and
        !std.mem.endsWith(u8, marker, ui_render.reset_style))
        ui_render.reset_style
    else
        "";
    const child = try std.mem.concat(scratch, u8, &.{ marker, marker_reset, " ", display_phrase });
    const accented = if (try entryShowsDiffStats(scratch, detail))
        try accentTrailingDiffStats(scratch, child, "")
    else
        child;
    const continuation = subagentStatusContinuation(entry, detail) orelse return alloc.dupe(u8, accented);
    return std.mem.concat(alloc, u8, &.{ accented, "\n    ", continuation });
}

/// Every call of a group gets its own line in Ctrl+O, in order, with no
/// group header: the main screen's summary would only repeat them.
fn installExpandedGroup(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    status_indices: []const usize,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    for (status_indices) |status_index| {
        try build_checkpoint.tick(checkpoint);
        const entry = entries[status_index];
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        // The projection owns the line from here, and frees it on failure.
        try projection.setOwnedOverride(alloc, status_index, .tool_status, try formatExpandedChild(alloc, entry, detail));
    }
}

fn presentationGroupId(
    detail: ?*const ToolDetailRecord,
) ?types.ToolPresentationGroupId {
    const record = detail orelse return null;
    return record.presentation_group_id;
}

fn statusIndexLessThan(
    entries: []const TranscriptEntry,
    lhs: usize,
    rhs: usize,
) bool {
    return toolStatusEntryId(entries[lhs]).? < toolStatusEntryId(entries[rhs]).?;
}

fn hideAttachedRows(
    entries: []const TranscriptEntry,
    entry_actions: []transcript_blocks.EntryRenderAction,
    status_index: usize,
) void {
    var index = status_index + 1;
    while (index < entries.len) : (index += 1) {
        if (toolStatusEntryId(entries[index]) != null) break;
        if (isAttachedEntry(entries[index])) {
            entry_actions[index] = .hide;
            continue;
        }
        if (!isTransparentCompactEntry(entries[index])) break;
    }
}

/// Full-transcript tool rows fitted to `cols`. Builds the same relationships
/// the live full transcript caches and materializes them, so every
/// full-transcript build shares one width policy.
pub fn buildExpandedStyledInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var relationships = try buildExpandedRelationshipsInterruptible(alloc, entries, details, checkpoint);
    defer relationships.deinit(alloc);
    return materializeExpandedRelationshipsRangeInterruptible(alloc, &relationships, 0, cols, checkpoint);
}

pub fn buildExpandedRelationshipsInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyleAndStats(
        alloc,
        entries,
        details,
        std.math.maxInt(u16),
        null,
        false,
        .{},
        .{},
        .expanded,
        null,
        checkpoint,
    );
}

pub fn materializeExpandedRelationshipsRangeInterruptible(
    alloc: std.mem.Allocator,
    relationships: *const Projection,
    start_index: usize,
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    std.debug.assert(start_index <= relationships.entry_actions.items.len);
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    try projection.entry_actions.ensureTotalCapacity(
        alloc,
        relationships.entry_actions.items.len - start_index,
    );
    for (relationships.entry_actions.items[start_index..]) |action| {
        try build_checkpoint.tick(checkpoint);
        switch (action) {
            .keep => projection.entry_actions.appendAssumeCapacity(.keep),
            .hide => projection.entry_actions.appendAssumeCapacity(.hide),
            .override => |override| {
                const bytes = try materializeExpandedOverride(alloc, override.bytes, cols);
                try projection.appendOwnedOverride(alloc, override.kind, bytes);
            },
        }
    }
    return projection;
}

/// Fits one expanded override to `cols` without hiding any of it. The full
/// transcript exists to show everything, so rows word-wrap instead of
/// clipping, and each wrapped row continues under the detail indent.
fn materializeExpandedOverride(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    cols: u16,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try out.writer.writeByte('\n');
        first = false;
        const wrapped = try transcript_blocks.wrapFullToolStatus(alloc, line, cols, "    ");
        defer alloc.free(wrapped);
        try out.writer.writeAll(wrapped);
    }
    return out.toOwnedSlice();
}

pub fn buildStyledFocusedInterruptible(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    return buildWithStyleAndStats(
        alloc,
        entries,
        details,
        cols,
        focused_entry_id,
        collapse_tool_calls,
        style,
        styles,
        .compact,
        null,
        checkpoint,
    );
}

fn buildWithStyleAndStats(
    alloc: std.mem.Allocator,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    mode: ProjectionMode,
    stats: ?*BuildStats,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !Projection {
    var projection: Projection = .{};
    errdefer projection.deinit(alloc);
    var detail_indices: std.AutoHashMapUnmanaged(u32, usize) = .empty;
    defer detail_indices.deinit(alloc);
    const presentation_group_indices = try alloc.alloc(?usize, entries.len);
    defer alloc.free(presentation_group_indices);
    var presentation_groups: std.ArrayList(PresentationGroup) = .empty;
    defer {
        for (presentation_groups.items) |*group| group.deinit(alloc);
        presentation_groups.deinit(alloc);
    }
    var presentation_group_by_id: std.AutoHashMapUnmanaged(
        types.ToolPresentationGroupId,
        usize,
    ) = .empty;
    defer presentation_group_by_id.deinit(alloc);
    // fillProjection has no cleanup of its own, so its many failure points,
    // such as each checkpoint tick, share this one; each `try` here would
    // repeat the cleanup in the binary.
    try fillProjection(alloc, &projection, &detail_indices, presentation_group_indices, &presentation_groups, &presentation_group_by_id, entries, details, cols, focused_entry_id, collapse_tool_calls, style, styles, mode, stats, checkpoint);
    return projection;
}

/// Counts each of `messages`, the messages a group's waits took, on the row
/// that waits for its sender (`waitRowFor`), and marks it in `counted`, so
/// its own line goes. A message no row waits for keeps its own line.
fn countWaitMessages(scratch: std.mem.Allocator, entries: []const TranscriptEntry, rows: []StoryRow, messages: []const usize, counted: []bool) !void {
    for (messages, counted) |index, *is_counted| {
        const sender = try messageSender(scratch, entries[index]) orelse continue;
        const row = try waitRowFor(scratch, rows, sender) orelse continue;
        row.received_messages += 1;
        is_counted.* = true;
    }
}

/// The row that counts a message from `sender` that a group's waits took:
/// the last row that reads as a wait for `sender` (`rowWaitsFor`). Null when
/// none does: on a row that reads "Messaged lander" or "Waited for scout", a
/// count would read as main's own messages or as scout's.
fn waitRowFor(scratch: std.mem.Allocator, rows: []StoryRow, sender: []const u8) !?*StoryRow {
    var found: ?*StoryRow = null;
    for (rows) |*row| {
        if (!try rowWaitsFor(scratch, row, sender)) continue;
        if (found == null or row.status_index > found.?.status_index) found = row;
    }
    return found;
}

/// Whether `row` reads as a wait for `sender`: its latest call is a wait,
/// done or stopped, that names `sender`, or a bare wait whose row lists
/// `sender` or lists no subagent.
fn rowWaitsFor(scratch: std.mem.Allocator, row: *const StoryRow, sender: []const u8) !bool {
    const record = row.detail orelse return false;
    if (!isWaitCall(scratch, record) and !(record.outcome == .cancelled and isWaitAction(scratch, record))) return false;
    if (row.identity.kind == .subagent) return std.mem.eql(u8, row.identity.key, sender);
    const roster = waitRoster(try entryStatus(scratch, row.entry) orelse "") orelse return true;
    return listsName(roster, sender);
}

/// Whether a call is main's `subagent` wait, however it ended.
fn isWaitAction(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "wait");
}

/// Whether a call is main's `subagent` wait that has not failed.
fn isWaitCall(scratch: std.mem.Allocator, detail: ?*const ToolDetailRecord) bool {
    const record = detail orelse return false;
    if (!std.mem.eql(u8, record.tool_name, "subagent") or record.subagent_report) return false;
    if (record.outcome) |outcome| if (outcome != .completed) return false;
    if (storyCallFailed(detail)) return false;
    const action = storyArgString(scratch, record, "action") orelse return false;
    return std.mem.eql(u8, action, "wait");
}

/// Whether a report's row is a message from a subagent `roster` lists, or
/// from any subagent when the wait listed none.
fn isMessageFrom(scratch: std.mem.Allocator, entry: TranscriptEntry, roster: ?[]const u8) !bool {
    const sender = try messageSender(scratch, entry) orelse return false;
    const names = roster orelse return true;
    return listsName(names, sender);
}

/// The subagent a message's row is from, such as "lander", or null when
/// the row is no message from a subagent.
fn messageSender(scratch: std.mem.Allocator, entry: TranscriptEntry) !?[]const u8 {
    const phrase = try entryStatus(scratch, entry) orelse return null;
    const lead = if (std.mem.find(u8, phrase, " · ")) |at| phrase[0..at] else phrase;
    const message_lead = report_rewordings[0].match;
    if (!std.mem.startsWith(u8, lead, message_lead)) return null;
    return lead[message_lead.len..];
}

/// Whether `roster`, such as "lander, scout", lists `name`.
fn listsName(roster: []const u8, name: []const u8) bool {
    var listed = std.mem.splitSequence(u8, roster, ", ");
    while (listed.next()) |listed_name| if (std.mem.eql(u8, listed_name, name)) return true;
    return false;
}

/// Whether the call at `index` would be the only call of its group, as
/// fillProjection groups them: its presentation group holds nothing else,
/// or, with none, the run it starts ends before the next call (`runRow`).
fn callIsAloneInGroup(
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []const ?usize,
    presentation_groups: []const PresentationGroup,
    index: usize,
) bool {
    if (presentation_group_indices[index]) |group_index| return presentation_groups[group_index].status_indices.items.len == 1;
    var next = index + 1;
    while (next < entries.len) : (next += 1) {
        const entry = entries[next];
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        if (presentation_group_indices[next] != null) return true;
        if (toolStatusEntryId(entry)) |entry_id| {
            switch (runRow(entry, detailForEntry(details, detail_indices, entry_id, null), false)) {
                .joins => return false,
                .stays_out => continue,
                .ends => return true,
            }
        }
        if (isAttachedEntry(entry)) continue;
        if (!isTransparentCompactEntry(entry)) return true;
    }
    return true;
}

/// Lets a group's waits take in the messages their subagents sent main
/// while main waited, so "Waited for lander", "Message from lander",
/// "Waited for lander" show as one row, "Waited for lander · 1 message".
/// After the group's first wait, it takes each message from a subagent the
/// wait before it lists, whatever row that wait shares, into `messages`,
/// which the row that waits for its sender counts (`countWaitMessages`).
/// When the group ends on a wait, it goes on after the group: it takes such
/// messages and each wait that would be alone in its group and share that
/// row, and stops at anything else, such as a report like "lander
/// finished", which keeps a line of its own, or text. Ctrl+O still shows
/// every message. The waits it takes are hidden and join `status_indices`
/// and `summary`.
fn joinWaitChain(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []const ?usize,
    presentation_groups: []const PresentationGroup,
    status_indices: *std.ArrayList(usize),
    summary: *Summary,
    messages: *std.ArrayList(usize),
) !void {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer mem_utils.deinit_arena(scratch_state);
    const scratch = scratch_state.allocator();
    // The waits it takes go after these, so the group's own calls stay here.
    const member_count = status_indices.items.len;
    if (member_count == 0) return;
    const first_wait = for (status_indices.items) |member| {
        if (isWaitCall(scratch, statusDetail(entries, details, detail_indices, member))) break member;
    } else return;
    const last_index = status_indices.items[member_count - 1];
    const last_detail = statusDetail(entries, details, detail_indices, last_index);
    const ends_on_wait = isWaitCall(scratch, last_detail);
    const wait_identity: StoryIdentity = if (ends_on_wait) try storyIdentity(scratch, last_detail) else .{};
    var roster = waitRoster(try entryStatus(scratch, entries[first_wait]) orelse "");
    var index = first_wait + 1;
    while (index < entries.len) : (index += 1) {
        const entry = entries[index];
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const in_group = index <= last_index;
        if (!in_group and !ends_on_wait) break;
        const entry_id = toolStatusEntryId(entry) orelse {
            if (in_group or isAttachedEntry(entry) or isTransparentCompactEntry(entry)) continue;
            break;
        };
        const detail = detailForEntry(details, detail_indices, entry_id, null);
        if (isSubagentUpdateRow(detail)) {
            if (try isMessageFrom(scratch, entry, roster)) {
                try messages.append(alloc, index);
                continue;
            }
            if (in_group) continue;
            break;
        }
        if (in_group) {
            if (isWaitCall(scratch, detail) and std.mem.findScalar(usize, status_indices.items[0..member_count], index) != null) {
                roster = waitRoster(try entryStatus(scratch, entry) orelse "");
            }
            continue;
        }
        const takes_row = isWaitCall(scratch, detail) and sharesStoryRow(wait_identity, try storyIdentity(scratch, detail));
        if (!takes_row or projection.entry_actions.items[index] != .keep) break;
        if (!callIsAloneInGroup(entries, details, detail_indices, presentation_group_indices, presentation_groups, index)) break;
        projection.entry_actions.items[index] = .hide;
        hideAttachedRows(entries, projection.entry_actions.items, index);
        try status_indices.append(alloc, index);
        observeTool(summary, detail);
        roster = waitRoster(try entryStatus(scratch, entry) orelse "");
    }
}

/// Hides the lines of the messages a group's waits took that a row counts.
/// Ctrl+O still shows each one.
fn hideCountedMessages(projection: *Projection, messages: []const usize, counted: []const bool) void {
    for (messages, counted) |index, is_counted| if (is_counted) {
        projection.entry_actions.items[index] = .hide;
    };
}

/// The detail of the call whose status entry is at `index`.
fn statusDetail(
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    index: usize,
) ?*const ToolDetailRecord {
    const entry_id = toolStatusEntryId(entries[index]) orelse return null;
    return detailForEntry(details, detail_indices, entry_id, null);
}

/// Whether the calls of one presentation group before and after `entry` take
/// separate rows. Core keeps a turn's group open across a message the user
/// sends while it runs, across a notice the main screen shows in the middle
/// of it, such as `✓ Context compacted`, and across a line fx writes between
/// steps, such as the empty-reply nudge, but the calls after any of them
/// belong below it, not in the row above it. A notice that only Ctrl+O shows
/// draws nothing between the rows, so it keeps them together. So does the
/// model's own text between calls of one step.
fn breaksPresentationGroup(entry: TranscriptEntry) bool {
    return switch (entry) {
        .user_turn => true,
        .semantic_notice => transcript_blocks.isEntryVisibleInCompactPresentation(entry),
        .assistant_turn => |turn| turn.operational and !isTransparentCompactEntry(entry),
        else => false,
    };
}

/// Fills `projection` with every entry's action. The caller owns the state
/// it works in and frees it.
fn fillProjection(
    alloc: std.mem.Allocator,
    projection: *Projection,
    detail_indices: *std.AutoHashMapUnmanaged(u32, usize),
    presentation_group_indices: []?usize,
    presentation_groups: *std.ArrayList(PresentationGroup),
    presentation_group_by_id: *std.AutoHashMapUnmanaged(types.ToolPresentationGroupId, usize),
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    cols: u16,
    focused_entry_id: ?u32,
    collapse_tool_calls: bool,
    style: SummaryStyle,
    styles: transcript_blocks.Styles,
    mode: ProjectionMode,
    stats: ?*BuildStats,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    try projection.entry_actions.appendNTimes(alloc, .keep, entries.len);
    if (mode == .compact) {
        for (entries, projection.entry_actions.items) |entry, *action| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .command_output) {
                    action.* = .hide;
                },
                else => {},
            }
        }
    }

    for (details, 0..) |detail, detail_index| {
        try build_checkpoint.tick(checkpoint);
        const result = try detail_indices.getOrPut(alloc, detail.entry_id);
        if (!result.found_existing) result.value_ptr.* = detail_index;
    }
    var output_sources = try collectOutputSources(alloc, details, checkpoint);
    defer output_sources.deinit(alloc);

    @memset(presentation_group_indices, null);

    var group_breaks: usize = 0;
    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        if (breaksPresentationGroup(entry)) group_breaks += 1;
        if (mode == .compact and !transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const entry_id = toolStatusEntryId(entry) orelse continue;
        const detail = detailForEntry(details, detail_indices, entry_id, stats);
        if (statusNamesAsk(entry, detail)) continue;
        const group_id = presentationGroupId(detail) orelse continue;

        const result = try presentation_group_by_id.getOrPut(alloc, group_id);
        if (!result.found_existing or presentation_groups.items[result.value_ptr.*].breaks_before != group_breaks) {
            result.value_ptr.* = presentation_groups.items.len;
            try presentation_groups.append(alloc, .{ .anchor_index = entry_index, .breaks_before = group_breaks });
        }
        const group_index = result.value_ptr.*;
        const group = &presentation_groups.items[group_index];
        try group.status_indices.append(alloc, entry_index);
        observeTool(&group.summary, detail);
        presentation_group_indices[entry_index] = group_index;
    }
    for (presentation_groups.items) |*group| {
        try build_checkpoint.tick(checkpoint);
        sort_utils.sort(
            usize,
            group.status_indices.items,
            entries,
            statusIndexLessThan,
        );
    }

    if (mode == .expanded) {
        for (presentation_groups.items) |*group| {
            try build_checkpoint.tick(checkpoint);
            try installExpandedGroup(
                alloc,
                projection,
                entries,
                group.status_indices.items,
                details,
                detail_indices,
                checkpoint,
            );
        }

        var expanded_index: usize = 0;
        while (expanded_index < entries.len) {
            try build_checkpoint.tick(checkpoint);
            if (presentation_group_indices[expanded_index] != null) {
                expanded_index += 1;
                continue;
            }
            const entry_id = toolStatusEntryId(entries[expanded_index]) orelse {
                expanded_index += 1;
                continue;
            };
            const detail = detailForEntry(details, detail_indices, entry_id, stats);
            if (statusNamesAsk(entries[expanded_index], detail)) {
                expanded_index += 1;
                continue;
            }

            var status_indices: std.ArrayList(usize) = .empty;
            defer status_indices.deinit(alloc);
            while (expanded_index < entries.len) : (expanded_index += 1) {
                try build_checkpoint.tick(checkpoint);
                if (presentation_group_indices[expanded_index] != null) break;
                if (toolStatusEntryId(entries[expanded_index])) |group_entry_id| {
                    const group_detail = detailForEntry(details, detail_indices, group_entry_id, stats);
                    if (statusNamesAsk(entries[expanded_index], group_detail)) break;
                    try status_indices.append(alloc, expanded_index);
                    continue;
                }
                if (!isAttachedEntry(entries[expanded_index]) and
                    !isTransparentCompactEntry(entries[expanded_index])) break;
            }
            try installExpandedGroup(
                alloc,
                projection,
                entries,
                status_indices.items,
                details,
                detail_indices,
                checkpoint,
            );
        }
        return;
    }

    var index: usize = 0;
    while (index < entries.len) {
        try build_checkpoint.tick(checkpoint);
        // Hidden entries keep their action, but grouping below skips them, so
        // they must not anchor a group either.
        if (projection.entry_actions.items[index] != .keep or
            !transcript_blocks.isEntryVisibleInCompactPresentation(entries[index]))
        {
            index += 1;
            continue;
        }
        const entry_id = toolStatusEntryId(entries[index]) orelse {
            index += 1;
            continue;
        };

        if (presentation_group_indices[index]) |group_index| {
            const group = &presentation_groups.items[group_index];
            if (index != group.anchor_index) {
                projection.entry_actions.items[index] = .hide;
                index += 1;
                continue;
            }
            for (group.status_indices.items) |status_index| {
                projection.entry_actions.items[status_index] = .hide;
                hideAttachedRows(
                    entries,
                    projection.entry_actions.items,
                    status_index,
                );
            }
            var group_indices: std.ArrayList(usize) = .empty;
            defer group_indices.deinit(alloc);
            try group_indices.appendSlice(alloc, group.status_indices.items);
            var group_summary = group.summary;
            var wait_messages: std.ArrayList(usize) = .empty;
            defer wait_messages.deinit(alloc);
            try joinWaitChain(alloc, projection, entries, details, detail_indices, presentation_group_indices, presentation_groups.items, &group_indices, &group_summary, &wait_messages);
            const counted_messages = try alloc.alloc(bool, wait_messages.items.len);
            defer alloc.free(counted_messages);
            @memset(counted_messages, false);

            const bytes = try formatGroupBlock(
                alloc,
                entries,
                group_indices.items,
                details,
                detail_indices,
                &output_sources,
                group_summary,
                wait_messages.items,
                counted_messages,
                focused_entry_id,
                collapse_tool_calls,
                cols,
                style,
                styles,
            );
            hideCountedMessages(projection, wait_messages.items, counted_messages);
            if (bytes.bytes.len == 0) {
                // Its calls name nothing yet, so the group shows nothing.
                alloc.free(bytes.bytes);
                alloc.free(bytes.lines);
            } else try projection.setOwnedGroup(alloc, index, bytes);
            index += 1;
            continue;
        }

        const detail = detailForEntry(details, detail_indices, entry_id, stats);
        if (statusNamesAsk(entries[index], detail)) {
            if (try stoppedQuestionRow(alloc, detail, entry_id, cols, style)) |row| try projection.setOwnedGroup(alloc, index, row);
            index += 1;
            continue;
        }

        const first_index = index;
        const updates_run = isSubagentUpdateRow(detail);
        var status_indices: std.ArrayList(usize) = .empty;
        defer status_indices.deinit(alloc);
        var summary: Summary = .{};
        // The first row the run passed over, which the loop draws next.
        var first_left_out: ?usize = null;

        while (index < entries.len) : (index += 1) {
            try build_checkpoint.tick(checkpoint);
            if (!transcript_blocks.isEntryVisibleInCompactPresentation(entries[index])) continue;
            if (presentation_group_indices[index] != null) break;
            if (toolStatusEntryId(entries[index])) |group_entry_id| {
                const group_detail = detailForEntry(details, detail_indices, group_entry_id, stats);
                // A message a wait's row took shows there (`joinWaitChain`).
                if (isSubagentUpdateRow(group_detail) and projection.entry_actions.items[index] == .hide) continue;
                switch (runRow(entries[index], group_detail, updates_run)) {
                    .joins => {},
                    .stays_out => {
                        if (first_left_out == null) first_left_out = index;
                        continue;
                    },
                    .ends => break,
                }
                observeTool(&summary, group_detail);
                try status_indices.append(alloc, index);
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (isAttachedEntry(entries[index])) {
                projection.entry_actions.items[index] = .hide;
                continue;
            }
            if (!isTransparentCompactEntry(entries[index])) break;
        }
        var wait_messages: std.ArrayList(usize) = .empty;
        defer wait_messages.deinit(alloc);
        try joinWaitChain(alloc, projection, entries, details, detail_indices, presentation_group_indices, presentation_groups.items, &status_indices, &summary, &wait_messages);
        const counted_messages = try alloc.alloc(bool, wait_messages.items.len);
        defer alloc.free(counted_messages);
        @memset(counted_messages, false);

        const bytes = try formatGroupBlock(
            alloc,
            entries,
            status_indices.items,
            details,
            detail_indices,
            &output_sources,
            summary,
            wait_messages.items,
            counted_messages,
            focused_entry_id,
            collapse_tool_calls,
            cols,
            style,
            styles,
        );
        hideCountedMessages(projection, wait_messages.items, counted_messages);
        if (bytes.bytes.len == 0) {
            alloc.free(bytes.bytes);
            alloc.free(bytes.lines);
        } else try projection.setOwnedGroup(alloc, first_index, bytes);
        // The run's own rows are hidden now, so the loop skips them on its
        // way back to the rows it left out.
        if (first_left_out) |left_out| index = left_out;
    }

    try recapTurnSummaries(alloc, projection, entries, details, detail_indices, cols, checkpoint);
}

/// Leads each visible turn summary with its turn's recap. A function of its
/// own, so its failure points share one of the caller's cleanup paths.
fn recapTurnSummaries(
    alloc: std.mem.Allocator,
    projection: *Projection,
    entries: []const TranscriptEntry,
    details: []const ToolDetailRecord,
    detail_indices: *const std.AutoHashMapUnmanaged(u32, usize),
    cols: u16,
    checkpoint: ?*build_checkpoint.BuildCheckpoint,
) !void {
    for (entries, 0..) |entry, entry_index| {
        try build_checkpoint.tick(checkpoint);
        const raw = switch (entry) {
            .raw_bytes => |value| value,
            else => continue,
        };
        if (raw.class != .turn_summary or projection.entry_actions.items[entry_index] != .keep) continue;
        if (!transcript_blocks.isEntryVisibleInCompactPresentation(entry)) continue;
        const recapped = try recapTurnSummary(alloc, entries, details, detail_indices, entry_index, cols) orelse continue;
        try projection.setOwnedOverride(alloc, entry_index, .turn_summary, recapped);
    }
}

/// The subagent calls of "repeated bare subagent waits share one row of
/// their own", with a report and a failed message, for agent color tests.
const AgentColorFixture = struct {
    entries: [7]TranscriptEntry,
    details: [7]ToolDetailRecord,

    fn init() AgentColorFixture {
        const statuses = [_][]const u8{
            "● sent to reviewer · review the change\n",
            "● sent to tester · run the tests\n",
            "● waited for reviewer, tester\n",
            "● checked reviewer, tester\n",
            "● waited for subagents\n",
            "● tester failed · the token expired\n",
            "● reviewer busy; message not sent · again\n",
        };
        const args = [_][]const u8{
            "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"review the change\"}",
            "{\"action\":\"message\",\"agent\":\"tester\",\"message\":\"run the tests\"}",
            "{\"action\":\"wait\"}",
            "{\"action\":\"status\"}",
            "{\"action\":\"wait\"}",
            "{}",
            "{\"action\":\"message\",\"agent\":\"reviewer\",\"message\":\"again\"}",
        };
        var fixture: AgentColorFixture = undefined;
        for (&fixture.entries, &fixture.details, statuses, args, 0..) |*entry, *detail, status, arguments_json, index| {
            entry.* = .{ .raw_bytes = .{ .id = @intCast(index + 1), .bytes = status, .class = .tool_status } };
            detail.* = .{
                .entry_id = @intCast(index + 1),
                .tool_name = @constCast("subagent"),
                .activity_kind = .subagent,
                .arguments_json = @constCast(arguments_json),
                .outcome = if (index >= 5) .failed else .completed,
            };
        }
        return fixture;
    }
};

/// Reads a fuzz input one choice at a time; past its end every byte is 0.
const StoryFuzzBytes = struct {
    bytes: []const u8,
    index: usize = 0,

    fn byte(self: *StoryFuzzBytes) u8 {
        if (self.index >= self.bytes.len) return 0;
        defer self.index += 1;
        return self.bytes[self.index];
    }
};
