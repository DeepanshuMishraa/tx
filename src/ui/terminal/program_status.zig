//! Program Status Protocol (OSC 7501) reports for the interactive shell.
//!
//! tx tells the terminal whether it is idle, working, waiting on the user,
//! finished, or failed. Terminals that do not implement the protocol ignore
//! the sequence, so reports need no feature detection. Specification:
//! https://www.superlogical.com/rex/docs/build/program-status

const std = @import("std");
const display_width = @import("../../core/shared/display_width.zig");
const compaction_activity = @import("../../core/output/compaction_activity.zig");
const debug_trace = @import("../../core/shared/debug_trace.zig");
const question_prompt = @import("../../core/agent/question_prompt.zig");
const text_utils = @import("../../core/shared/text_utils.zig");
const types = @import("../../core/shared/types.zig");

/// Removes every record on the terminal, not only tx's. tx reports on the
/// root record and on one record for each subagent while it owns the
/// terminal, and writes this when it exits or suspends.
pub const clear_sequence = prefix ++ "state=clear" ++ terminator;

const prefix = "\x1b]7501;";
const terminator = "\x1b\\";
const app_name = "tx";
/// The protocol's limits: a terminal discards a report that breaks one.
const protocol_max_message_bytes = 2048;
const protocol_max_encoded_message_bytes = 2732;
const protocol_max_report_bytes = 4096;
const max_message_bytes = protocol_max_message_bytes;
const base64 = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=');
const max_report_bytes = prefix.len +
    "state=blocked:kind=permission:app=".len + app_name.len + ":msg=".len +
    base64.calcSize(max_message_bytes) + terminator.len;
/// Ends text that was cut to fit.
pub const cut_marker = "...";
const protocol_max_title_bytes = 192;
const protocol_max_id_segment_bytes = 32;
const subagent_id_prefix = "subagent/";
const max_subagent_report_bytes = prefix.len +
    "state=blocked:kind=permission:id=".len + subagent_id_prefix.len + protocol_max_id_segment_bytes +
    ":app=".len + app_name.len + ":title=".len + base64.calcSize(protocol_max_title_bytes) +
    ":msg=".len + base64.calcSize(max_message_bytes) + terminator.len;

comptime {
    std.debug.assert(base64.calcSize(max_message_bytes) <= protocol_max_encoded_message_bytes);
    std.debug.assert(max_report_bytes <= protocol_max_report_bytes);
    std.debug.assert(max_subagent_report_bytes <= protocol_max_report_bytes);
}

const BlockedKind = enum { permission, question };

pub const Activity = union(enum) {
    /// Waiting on the user. `message` borrows untrusted text for this call
    /// and is reduced to one line without control characters before encoding.
    blocked: struct { kind: BlockedKind, message: []const u8 },
    working,
    /// Nothing is running; the last finished turn decides what to report.
    settled,
};

const Settled = enum { idle, done, @"error" };

/// Owned by the UI thread. Keeps the last report so unchanged activity is
/// not written to the terminal again on every loop iteration.
pub const Reporter = struct {
    settled: Settled = .idle,
    /// Set once a settled report carried `settled`. Work that starts no turn,
    /// such as `/compact`, then settles as idle instead of repeating a result
    /// the user already saw.
    settled_reported: bool = false,
    /// The activity snapshot keeps a settled `/compact` until the footer
    /// dismisses it, so each operation's result is noted once.
    noted_compaction: ?compaction_activity.OperationId = null,
    last: [max_report_bytes]u8 = undefined,
    last_len: usize = 0,

    /// A new turn must not report an earlier turn's result once it settles.
    pub fn noteTurnStarted(self: *Reporter) void {
        self.settle(.idle);
    }

    pub fn noteTurnFinished(self: *Reporter, outcome: types.TurnPresentationOutcome) void {
        self.settle(switch (outcome) {
            .completed => .done,
            .failed => .@"error",
            // A cancelled or paused turn, usually paused by the user during a
            // recovery, waits for the next instruction. The protocol reports
            // that as idle.
            .interrupted, .paused => .idle,
        });
    }

    /// Records a request failure that ended without a turn outcome.
    pub fn noteFailure(self: *Reporter) void {
        self.settle(.@"error");
    }

    /// Records the result of a manual `/compact`, which runs without a turn.
    /// Compaction inside a turn is part of that turn's outcome.
    pub fn noteCompaction(self: *Reporter, snapshot: compaction_activity.Snapshot) void {
        const operation = snapshot.operation orelse return;
        if (operation.origin != .manual) return;
        const feedback = switch (operation.phase) {
            .terminal => |value| value,
            .preparing, .running, .stopping => return,
        };
        if (self.noted_compaction == operation.id) return;
        self.noted_compaction = operation.id;
        switch (feedback.outcome) {
            .succeeded => self.settle(.done),
            .failed => self.settle(.@"error"),
            .cancelled => self.settle(.idle),
            // Nothing ran, so there is no result to report.
            .no_op, .busy => {},
        }
    }

    /// Sends the next report even when it matches the last one, for example
    /// after the terminal dropped tx's record while tx was suspended. A
    /// result that was already reported comes back as idle.
    pub fn invalidate(self: *Reporter) void {
        self.last_len = 0;
        if (self.settled_reported) self.settle(.idle);
    }

    /// Returns the report to write when it differs from the last one. The
    /// slice borrows `self` until the next call.
    pub fn update(self: *Reporter, activity: Activity) ?[]const u8 {
        // A new result is news even when it matches the last report, such as
        // a second failure in a row.
        var new_result = false;
        switch (activity) {
            .settled => {
                new_result = !self.settled_reported and self.settled != .idle;
                self.settled_reported = true;
            },
            .working, .blocked => if (self.settled_reported) self.settle(.idle),
        }
        var buffer: [max_report_bytes]u8 = undefined;
        const report = encode(&buffer, activity, self.settled) orelse {
            debug_trace.logf("program_status", "report dropped activity={s} reason=too_long", .{@tagName(activity)});
            return null;
        };
        if (!new_result and std.mem.eql(u8, self.last[0..self.last_len], report)) return null;
        @memcpy(self.last[0..report.len], report);
        self.last_len = report.len;
        return self.last[0..self.last_len];
    }

    fn settle(self: *Reporter, next: Settled) void {
        self.settled = next;
        self.settled_reported = false;
    }
};

pub const SubagentReportBuffer = [max_subagent_report_bytes]u8;

/// Terminals keep at least 64 records and drop the one updated least
/// recently to make room, so tx holds at most 63 subagent records and the
/// root record is never the one dropped.
pub const max_subagent_records = 63;

/// A subagent's own record, `id=subagent/<session id>`, beside the root
/// record, which follows the agent on screen. The id is flat, because
/// clearing a parent id would clear its children's records too. Owned by
/// the UI thread.
pub const SubagentRecord = struct {
    /// The last report written, so unchanged activity is not written again;
    /// null while the terminal holds no record for the subagent.
    last_hash: ?u64 = null,

    /// Returns the report to write when `activity` changes the record: the
    /// subagent's state while it works or waits on the user, and a clear
    /// once it does neither (`settled`). `id` and `title` are the
    /// subagent's session id and its name; an id that is not a valid record
    /// id segment gets no record. The slice borrows `buffer`.
    pub fn update(
        self: *SubagentRecord,
        buffer: *SubagentReportBuffer,
        id: []const u8,
        title: []const u8,
        activity: Activity,
    ) ?[]const u8 {
        if (activity == .settled) return self.clear(buffer, id);
        if (!validIdSegment(id)) return null;
        // A working report changes only with the title, so the main loop
        // finds an unchanged one without encoding it on every pass.
        const working_key: ?u64 = if (activity == .working) std.hash.Wyhash.hash(working_report_seed, title) else null;
        if (working_key != null and self.last_hash == working_key) return null;
        var writer: std.Io.Writer = .fixed(buffer);
        // `max_subagent_report_bytes` holds the largest report.
        writeRecord(&writer, activity, .idle, .{ .id = id, .title = title }) catch unreachable;
        const report = writer.buffered();
        const hash = working_key orelse std.hash.Wyhash.hash(0, report);
        if (self.last_hash == hash) return null;
        self.last_hash = hash;
        return report;
    }

    /// Returns the clear for a record the terminal still holds, such as when
    /// the subagent is closed; null when it holds none.
    pub fn clear(self: *SubagentRecord, buffer: *SubagentReportBuffer, id: []const u8) ?[]const u8 {
        if (self.last_hash == null or !validIdSegment(id)) return null;
        self.last_hash = null;
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print(prefix ++ "state=clear:id=" ++ subagent_id_prefix ++ "{s}" ++ terminator, .{id}) catch unreachable; // A valid id fits.
        return writer.buffered();
    }

    /// The terminal dropped every record, as when tx suspends, so the next
    /// report is written even when it matches the last one.
    pub fn invalidate(self: *SubagentRecord) void {
        self.last_hash = null;
    }
};

/// Keeps the key of a working report apart from the hash of a blocked one.
const working_report_seed = 1;

/// The protocol's id segment: 1 to 32 bytes of `[A-Za-z0-9_.+-]`.
fn validIdSegment(id: []const u8) bool {
    if (id.len == 0 or id.len > protocol_max_id_segment_bytes) return false;
    for (id) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '.', '+', '-' => {},
        else => return false,
    };
    return true;
}

/// The question on screen of a question prompt's `projection`, with its
/// place in the batch and its choices, in `message`'s form.
pub fn questionMessage(projection: question_prompt.Projection, message: *MessageBuilder) []const u8 {
    const entry = projection.current_entry orelse return "";
    for (entry.options) |option| message.addChoice(option.label, option.is_freeform_slot);
    return message.finish(.{ .number = projection.current_index + 1, .count = projection.entry_count }, entry.question);
}

/// Returns null when the report does not fit `max_report_bytes`.
fn encode(buffer: *[max_report_bytes]u8, activity: Activity, settled: Settled) ?[]const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writeReport(&writer, activity, settled) catch return null;
    return writer.buffered();
}

fn writeReport(w: *std.Io.Writer, activity: Activity, settled: Settled) std.Io.Writer.Error!void {
    return writeRecord(w, activity, settled, null);
}

/// A subagent's record: its id under `subagent/` and its untrusted title.
const SubagentLabel = struct { id: []const u8, title: []const u8 };

/// Writes the root record's report, or `subagent`'s record's when given.
fn writeRecord(w: *std.Io.Writer, activity: Activity, settled: Settled, subagent: ?SubagentLabel) std.Io.Writer.Error!void {
    try w.writeAll(prefix ++ "state=");
    switch (activity) {
        .blocked => |blocked| try w.print("blocked:kind={s}", .{@tagName(blocked.kind)}),
        .working => try w.writeAll("working"),
        .settled => try w.writeAll(@tagName(settled)),
    }
    if (subagent) |label| try w.print(":id=" ++ subagent_id_prefix ++ "{s}", .{label.id});
    // Each report replaces its record, so every report repeats `app` and
    // `title`.
    try w.writeAll(":app=" ++ app_name);
    if (subagent) |label| {
        var title_buffer: [protocol_max_title_bytes]u8 = undefined;
        const title = oneLine(label.title, &title_buffer);
        if (title.len > 0) {
            var encoded: [base64.calcSize(protocol_max_title_bytes)]u8 = undefined;
            try w.writeAll(":title=");
            try w.writeAll(base64.encode(&encoded, title));
        }
    }
    if (activity == .blocked) {
        var message_buffer: [max_message_bytes]u8 = undefined;
        const message = oneLine(activity.blocked.message, &message_buffer);
        if (message.len > 0) {
            var encoded: [base64.calcSize(max_message_bytes)]u8 = undefined;
            try w.writeAll(":msg=");
            try w.writeAll(base64.encode(&encoded, message));
        }
    }
    try w.writeAll(terminator);
}

/// Where a question stands in its batch, counted from 1.
pub const Place = struct { number: usize, count: usize };

/// A longer choice label is shortened with "...", so a question with the
/// usual number of choices keeps every choice and most of its text.
pub const max_choice_label_bytes = 160;

/// Marks the choice where the user types an answer of their own.
const free_text_marker = " (free text)";

/// Builds a blocked report's message in one fixed form, so a reader of the
/// terminal's records can parse it: `Q1 of 3: Which branch? [1] main [2] dev
/// [3] Other (free text)` for a question, or `shell.run git push [1] Yes
/// [2] No` for a permission. Choices are numbered from 1 in the order they
/// are added. A message that is too long loses the end of its text first,
/// so the place and the choices stay whole while they fit.
pub const MessageBuilder = struct {
    choices: [max_message_bytes]u8 = undefined,
    choices_len: usize = 0,
    choice_count: usize = 0,
    choices_cut: bool = false,
    message: [max_message_bytes]u8 = undefined,

    /// `label` is untrusted and is reduced to one line.
    pub fn addChoice(self: *MessageBuilder, label: []const u8, free_text: bool) void {
        if (self.choices_cut) return;
        self.choice_count += 1;
        var number_buffer: [32]u8 = undefined;
        const separator: []const u8 = if (self.choices_len > 0) " " else "";
        const number = std.mem.print(&number_buffer, "{s}[{d}] ", .{ separator, self.choice_count }) catch unreachable; // 32 bytes hold any usize.
        var len = self.choices_len;
        if (appendBytes(&self.choices, &len, number)) {
            const label_room = @min(self.choices.len, len + max_choice_label_bytes);
            const cleaned = appendOneLine(self.choices[0..label_room], len, label);
            const label_cut = !cleaned.complete and label_room < self.choices.len;
            if (cleaned.complete or label_cut) {
                len = if (label_cut)
                    endWithMarker(self.choices[0..label_room], cleaned.len)
                else if (cleaned.len == len)
                    // An empty label leaves "[2]" without a trailing space.
                    len - 1
                else
                    cleaned.len;
                if (!free_text or appendBytes(&self.choices, &len, free_text_marker)) {
                    self.choices_len = len;
                    return;
                }
            } else len = cleaned.len;
        }
        self.choices_cut = true;
        self.choices_len = endWithMarker(&self.choices, len);
    }

    /// `text` is untrusted and is reduced to one line. The result borrows
    /// `self` until the next call.
    pub fn finish(self: *MessageBuilder, place: ?Place, text: []const u8) []const u8 {
        var len: usize = 0;
        if (place) |at| {
            const head = std.mem.print(&self.message, "Q{d} of {d}: ", .{ at.number, at.count }) catch unreachable; // Two numbers fit 2048 bytes.
            len = head.len;
        }
        const choices = self.choices[0..self.choices_len];
        const reserved = if (choices.len > 0) choices.len + 1 else 0;
        const text_end = self.message.len -| reserved;
        if (text_end > len + cut_marker.len) {
            const cleaned = appendOneLine(self.message[0..text_end], len, text);
            len = if (cleaned.complete) cleaned.len else endWithMarker(self.message[0..text_end], cleaned.len);
        }
        if (choices.len == 0) return std.mem.trimEnd(u8, self.message[0..len], " ");
        if (len > 0 and self.message[len - 1] != ' ') _ = appendBytes(&self.message, &len, " ");
        if (!appendBytes(&self.message, &len, choices)) {
            const room = self.message.len - len;
            @memcpy(self.message[len..][0..room], choices[0..room]);
            len = endWithMarker(&self.message, self.message.len);
        }
        return self.message[0..len];
    }
};

/// Terminals discard a report whose message or title contains a control
/// character, so whitespace and control runs collapse to one space and
/// invalid UTF-8 is dropped. Long text ends with "..." within `buffer`.
fn oneLine(raw: []const u8, buffer: []u8) []const u8 {
    const cleaned = appendOneLine(buffer, 0, raw);
    return buffer[0..if (cleaned.complete) cleaned.len else endWithMarker(buffer, cleaned.len)];
}

const Appended = struct { len: usize, complete: bool };

/// Appends `raw` to `buffer[start..]` as one line: whitespace and control
/// runs collapse to one space, leading and trailing ones are dropped, and
/// invalid UTF-8 is dropped. Stops before the first character that does not
/// fit, with `complete` false.
fn appendOneLine(buffer: []u8, start: usize, raw: []const u8) Appended {
    var written = start;
    var space_pending = false;
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len: usize = std.unicode.utf8ByteSequenceLength(raw[index]) catch {
            index += 1;
            continue;
        };
        if (raw.len - index < sequence_len) break;
        const sequence = raw[index .. index + sequence_len];
        const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
            index += 1;
            continue;
        };
        index += sequence_len;
        if (codepoint <= ' ' or (codepoint >= 0x7f and codepoint <= 0x9f)) {
            space_pending = written > start;
            continue;
        }
        const separator_len: usize = @intFromBool(space_pending);
        if (written + separator_len + sequence_len > buffer.len) return .{ .len = written, .complete = false };
        if (space_pending) {
            buffer[written] = ' ';
            written += 1;
            space_pending = false;
        }
        @memcpy(buffer[written .. written + sequence_len], sequence);
        written += sequence_len;
    }
    return .{ .len = written, .complete = true };
}

/// Returns false, writing nothing, when `bytes` does not fit.
fn appendBytes(buffer: []u8, len: *usize, bytes: []const u8) bool {
    if (buffer.len - len.* < bytes.len) return false;
    @memcpy(buffer[len.*..][0..bytes.len], bytes);
    len.* += bytes.len;
    return true;
}

/// Ends the first `len` bytes of `buffer` with "...", cutting them at a
/// UTF-8 boundary so the marker fits. Returns the new length.
fn endWithMarker(buffer: []u8, len: usize) usize {
    const end = text_utils.utf8BackwardBoundary(buffer[0..len], buffer.len - cut_marker.len);
    @memcpy(buffer[end..][0..cut_marker.len], cut_marker);
    return end + cut_marker.len;
}
