const std = @import("std");
const debug_trace = @import("debug_trace.zig");
const display_width = @import("display_width.zig");
const ascii_case = @import("ascii_case.zig");

pub const containsIgnoreCase = ascii_case.containsIgnoreCase;
pub const hasMajorVersionAtLeast = ascii_case.hasMajorVersionAtLeast;
pub const hasWordIgnoreCase = ascii_case.hasWordIgnoreCase;

pub noinline fn writeJsonString(writer: *std.Io.Writer, value: []const u8) std.Io.Writer.Error!void {
    return std.json.Stringify.encodeJsonString(value, .{}, writer);
}

pub noinline fn writeJsonOptionalString(writer: *std.Io.Writer, value: ?[]const u8) std.Io.Writer.Error!void {
    if (value) |s| return writeJsonString(writer, s);
    return writer.writeAll("null");
}

fn isStringLiteralPtr(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer or info.pointer.size != .one) return false;
    const child = @typeInfo(info.pointer.child);
    return child == .array and child.array.child == u8;
}

pub fn writeJsonCompact(value: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const T = @TypeOf(value);
    if (comptime T == []const u8 or T == []u8 or T == [:0]const u8 or T == [:0]u8 or isStringLiteralPtr(T)) {
        return writeJsonString(writer, value);
    }
    if (comptime T == ?[]const u8 or T == ?[]u8 or T == ?[:0]const u8 or T == ?[:0]u8) {
        return writeJsonOptionalString(writer, value);
    }
    return std.json.Stringify.value(value, .{}, writer);
}

/// Returns `text` repeated `count` times as a comptime string literal.
pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        const units: [count][text.len]u8 = @splat(text[0..text.len].*);
        var bytes: [text.len * count:0]u8 = @splat(0);
        @memcpy(bytes[0 .. text.len * count], @as(*const [text.len * count]u8, @ptrCast(&units)));
        const final = bytes;
        break :blk &final;
    };
}

pub fn isModelSafeText(text: []const u8) bool {
    if (std.mem.findScalar(u8, text, 0) != null) return false;
    return std.unicode.utf8ValidateSlice(text);
}

pub fn utf8BackwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len > 0 and len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len -= 1;
    }
    return len;
}

pub fn utf8ForwardBoundary(text: []const u8, index: usize) usize {
    var len = @min(index, text.len);
    while (len < text.len and (text[len] & 0b1100_0000) == 0b1000_0000) {
        len += 1;
    }
    return len;
}

pub const HeadRounding = enum { down, up };

/// Writes text truncated to max_content_bytes as head + marker + tail with
/// rune-safe cut points. The caller chooses how the retained budget splits
/// between head and tail when it is odd.
pub fn writeHeadTailBounded(
    writer: *std.Io.Writer,
    text: []const u8,
    max_content_bytes: usize,
    marker: []const u8,
    head_rounding: HeadRounding,
) !void {
    if (text.len <= max_content_bytes) return writer.writeAll(text);
    if (max_content_bytes <= marker.len) {
        return writer.writeAll(marker[0..max_content_bytes]);
    }
    const retained_bytes = max_content_bytes - marker.len;
    const head_bytes = switch (head_rounding) {
        .down => retained_bytes / 2,
        .up => (retained_bytes + 1) / 2,
    };
    const tail_bytes = retained_bytes - head_bytes;
    const head_end = utf8BackwardBoundary(text, head_bytes);
    const tail_start = utf8ForwardBoundary(text, text.len - tail_bytes);
    try writer.writeAll(text[0..head_end]);
    try writer.writeAll(marker);
    try writer.writeAll(text[tail_start..]);
}

pub fn utf8PrefixByBytes(text: []const u8, max_bytes: usize) []const u8 {
    return text[0..utf8BackwardBoundary(text, max_bytes)];
}

pub fn normalizeLineEndingsInPlace(bytes: []u8) []u8 {
    var read: usize = 0;
    var write: usize = 0;
    while (read < bytes.len) {
        if (bytes[read] == '\r') {
            bytes[write] = '\n';
            write += 1;
            read += 1;
            if (read < bytes.len and bytes[read] == '\n') read += 1;
            continue;
        }
        bytes[write] = bytes[read];
        write += 1;
        read += 1;
    }
    return bytes[0..write];
}

pub const EncodedText = struct {
    bytes: []u8,
    truncated: bool,

    pub fn deinit(self: *EncodedText, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

/// Incrementally applies the same terminal-safe token policy as
/// `encodeTerminalSafe`. It retains at most one unfinished UTF-8 token so a
/// caller can process bounded file pages without exposing raw bytes.
pub const IncrementalTerminalSafeEncoder = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(
        self: *IncrementalTerminalSafeEncoder,
        writer: *std.Io.Writer,
        raw: []const u8,
    ) !void {
        var index: usize = 0;
        while (self.pending_len > 0) {
            if (try self.writePendingToken(writer)) continue;
            if (index == raw.len) return;
            self.pending[self.pending_len] = raw[index];
            self.pending_len += 1;
            index += 1;
        }

        while (index < raw.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch 1;
            if (raw.len - index < sequence_len) {
                const remaining = raw[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            try writeTerminalSafeToken(writer, raw, index);
            var token_buf: [12]u8 = undefined;
            index += terminalSafeToken(raw, index, &token_buf).source_len;
        }
    }

    pub fn finish(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        while (self.pending_len > 0) {
            try self.emitPendingToken(writer);
        }
    }

    fn writePendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !bool {
        const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch 1;
        if (self.pending_len < sequence_len) return false;

        try self.emitPendingToken(writer);
        return true;
    }

    fn emitPendingToken(self: *IncrementalTerminalSafeEncoder, writer: *std.Io.Writer) !void {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(self.pending[0..self.pending_len], 0, &token_buf);
        try writer.writeAll(token.bytes);
        const remaining = self.pending_len - token.source_len;
        if (remaining > 0) {
            @memmove(
                self.pending[0..remaining],
                self.pending[token.source_len..self.pending_len],
            );
        }
        self.pending_len = remaining;
    }
};

/// Validates UTF-8 across arbitrary chunks and rejects an incomplete final sequence.
pub const IncrementalUtf8Validator = struct {
    pending: [4]u8 = undefined,
    pending_len: usize = 0,

    pub fn append(self: *IncrementalUtf8Validator, bytes: []const u8) error{InvalidUtf8}!void {
        var index: usize = 0;
        if (self.pending_len > 0) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(self.pending[0]) catch return error.InvalidUtf8;
            const copied = @min(sequence_len - self.pending_len, bytes.len);
            @memcpy(self.pending[self.pending_len .. self.pending_len + copied], bytes[0..copied]);
            self.pending_len += copied;
            index += copied;
            if (self.pending_len < sequence_len) return;
            _ = display_width.decodeUtf8Sequence(self.pending[0..sequence_len]) catch return error.InvalidUtf8;
            self.pending_len = 0;
        }

        while (index < bytes.len) {
            const sequence_len = std.unicode.utf8ByteSequenceLength(bytes[index]) catch return error.InvalidUtf8;
            if (bytes.len - index < sequence_len) {
                const remaining = bytes[index..];
                @memcpy(self.pending[0..remaining.len], remaining);
                self.pending_len = remaining.len;
                return;
            }
            _ = display_width.decodeUtf8Sequence(bytes[index .. index + sequence_len]) catch return error.InvalidUtf8;
            index += sequence_len;
        }
    }

    pub fn finish(self: *IncrementalUtf8Validator) error{InvalidUtf8}!void {
        if (self.pending_len != 0) return error.InvalidUtf8;
    }
};

pub const EncodedPathTail = struct {
    bytes: []u8,
    basename_start: usize,
    source_truncated: bool,

    pub fn deinit(self: *EncodedPathTail, alloc: std.mem.Allocator) void {
        alloc.free(self.bytes);
    }
};

pub fn encodeTerminalSafePathTail(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{ OutOfMemory, PathBasenameTooLong }!EncodedPathTail {
    const basename = std.Io.Dir.path.basename(raw);
    if (basename.len == 0) return error.PathBasenameTooLong;
    const basename_source_start = raw.len - basename.len;

    var encoded: std.ArrayList(u8) = .empty;
    defer encoded.deinit(alloc);
    var boundaries: std.ArrayList(usize) = .empty;
    defer boundaries.deinit(alloc);
    try boundaries.append(alloc, 0);

    var encoded_basename_start: ?usize = null;
    var source_index: usize = 0;
    while (source_index < raw.len) {
        if (source_index == basename_source_start) {
            encoded_basename_start = encoded.items.len;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, source_index, &token_buf);
        try encoded.appendSlice(alloc, token.bytes);
        source_index += token.source_len;
        try boundaries.append(alloc, encoded.items.len);
    }
    const basename_start = encoded_basename_start orelse
        return error.PathBasenameTooLong;
    const basename_bytes = encoded.items.len - basename_start;
    if (basename_bytes > max_encoded_bytes) return error.PathBasenameTooLong;

    if (encoded.items.len <= max_encoded_bytes) {
        return .{
            .bytes = try encoded.toOwnedSlice(alloc),
            .basename_start = basename_start,
            .source_truncated = false,
        };
    }

    const marker = "…";
    if (marker.len + basename_bytes > max_encoded_bytes) {
        return error.PathBasenameTooLong;
    }
    const suffix_budget = max_encoded_bytes - marker.len;
    var suffix_start: ?usize = null;
    for (boundaries.items) |boundary| {
        if (encoded.items.len - boundary <= suffix_budget) {
            suffix_start = boundary;
            break;
        }
    }
    const start = suffix_start orelse return error.PathBasenameTooLong;
    if (start > basename_start) return error.PathBasenameTooLong;

    const output = try alloc.alloc(
        u8,
        marker.len + encoded.items.len - start,
    );
    @memcpy(output[0..marker.len], marker);
    @memcpy(output[marker.len..], encoded.items[start..]);
    return .{
        .bytes = output,
        .basename_start = marker.len + basename_start - start,
        .source_truncated = true,
    };
}

pub fn suffixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width = display_width.visibleWidth(encoded);
    if (width <= max_width) return encoded;

    var start: usize = 0;
    while (start < encoded.len and width > max_width) {
        const token_len = terminalSafeEncodedTokenLen(encoded[start..]);
        const token = encoded[start .. start + token_len];
        width -|= display_width.visibleWidth(token);
        start += token_len;
    }
    return encoded[start..];
}

pub fn prefixTerminalSafeByWidth(
    encoded: []const u8,
    max_width: usize,
) []const u8 {
    var width: usize = 0;
    var end: usize = 0;
    while (end < encoded.len) {
        const token_len = terminalSafeEncodedTokenLen(encoded[end..]);
        const token_end = @min(encoded.len, end + token_len);
        const token = encoded[end..token_end];
        const token_width = display_width.visibleWidth(token);
        if (width + token_width > max_width) break;
        width += token_width;
        end = token_end;
    }
    return encoded[0..end];
}

fn terminalSafeEncodedTokenLen(encoded: []const u8) usize {
    if (encoded.len >= 4 and
        encoded[0] == '\\' and
        encoded[1] == 'x' and
        std.ascii.isHex(encoded[2]) and
        std.ascii.isHex(encoded[3]))
    {
        return 4;
    }
    if (encoded.len >= 5 and
        encoded[0] == '\\' and
        encoded[1] == 'u' and
        encoded[2] == '{')
    {
        var index: usize = 3;
        var saw_hex = false;
        while (index < encoded.len and index < 12) : (index += 1) {
            if (encoded[index] == '}') {
                if (saw_hex) return index + 1;
                break;
            }
            if (!std.ascii.isHex(encoded[index])) break;
            saw_hex = true;
        }
    }
    return @min(
        encoded.len,
        std.unicode.utf8ByteSequenceLength(encoded[0]) catch 1,
    );
}

pub fn encodeTerminalSafe(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    const marker = "...";
    const marker_len = @min(marker.len, max_encoded_bytes);
    const content_limit = max_encoded_bytes - marker_len;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);

    var marker_boundary: usize = 0;
    var truncated = false;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        const next_len = std.math.add(usize, bytes.items.len, token.bytes.len) catch {
            truncated = true;
            break;
        };
        if (next_len > max_encoded_bytes) {
            truncated = true;
            break;
        }
        try bytes.appendSlice(alloc, token.bytes);
        index += token.source_len;
        if (next_len <= content_limit) marker_boundary = next_len;
    }
    if (truncated) {
        bytes.items.len = marker_boundary;
        try bytes.appendSlice(alloc, marker[0..marker_len]);
    }
    return .{
        .bytes = try bytes.toOwnedSlice(alloc),
        .truncated = truncated,
    };
}

/// Like `encodeTerminalSafe`, but first flattens every run of ASCII
/// whitespace (including line breaks and tabs) into a single space and trims
/// the ends, so multi-line human-readable text stays readable inside a
/// one-line summary. Non-whitespace control bytes and invalid UTF-8 still get
/// visible `\xNN` escapes.
pub fn encodeTerminalSafeInline(
    alloc: std.mem.Allocator,
    raw: []const u8,
    max_encoded_bytes: usize,
) error{OutOfMemory}!EncodedText {
    var flattened: std.ArrayList(u8) = .empty;
    defer flattened.deinit(alloc);
    var pending_space = false;
    for (raw) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            pending_space = flattened.items.len > 0;
            continue;
        }
        if (pending_space) {
            try flattened.append(alloc, ' ');
            pending_space = false;
        }
        try flattened.append(alloc, byte);
    }
    return encodeTerminalSafe(alloc, flattened.items, max_encoded_bytes);
}

/// `raw` as a `{f}` format argument, written with the visible escapes
/// `encodeTerminalSafe` uses, without allocating or shortening it. Messages
/// use it to quote a word from the command line, the environment, or a file,
/// so the terminal shows the word instead of acting on its escape sequences.
pub fn terminalSafe(raw: []const u8) TerminalSafe {
    return .{ .raw = raw };
}

const TerminalSafe = struct {
    raw: []const u8,

    pub fn format(self: TerminalSafe, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        var index: usize = 0;
        while (index < self.raw.len) {
            var token_buf: [12]u8 = undefined;
            const token = terminalSafeToken(self.raw, index, &token_buf);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

/// Writes `raw` into `out` as `terminalSafe` does, in whole escapes only,
/// and stops before the first one that does not fit. Returns the written
/// part of `out`.
pub fn writeTerminalSafePrefix(out: []u8, raw: []const u8) []const u8 {
    var written: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.bytes.len > out.len - written) break;
        @memcpy(out[written..][0..token.bytes.len], token.bytes);
        written += token.bytes.len;
        index += token.source_len;
    }
    return out[0..written];
}

/// Appends one line of file text ready to draw. Tabs stay, since they only
/// move along the row, and a trailing carriage return from a CRLF line ending
/// is dropped. Every other control byte, C1 control, and invalid UTF-8 byte
/// becomes the visible escape `encodeTerminalSafe` writes, so the terminal
/// never acts on the file's own sequences.
pub fn appendTerminalSafeLine(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    const line = if (raw.len > 0 and raw[raw.len - 1] == '\r') raw[0 .. raw.len - 1] else raw;
    var index: usize = 0;
    while (index < line.len) {
        if (line[index] == '\t') {
            try out.append(alloc, '\t');
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(line, index, &token_buf);
        try out.appendSlice(alloc, token.bytes);
        index += token.source_len;
    }
}

/// A copy of `raw` that is valid UTF-8. Each byte outside a valid sequence
/// becomes the `\xNN` escape `encodeTerminalSafe` writes for it; everything
/// else, control bytes included, is kept for the renderer to handle. Caller
/// owns the result.
pub fn dupeValidUtf8(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    if (std.unicode.utf8ValidateSlice(raw)) return alloc.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (index < raw.len) {
        const sequence_len = validUtf8SequenceLength(raw, index) orelse {
            var buf: [12]u8 = undefined;
            try out.appendSlice(alloc, writeByteEscape(&buf, raw[index]));
            index += 1;
            continue;
        };
        try out.appendSlice(alloc, raw[index .. index + sequence_len]);
        index += sequence_len;
    }
    return out.toOwnedSlice(alloc);
}

/// The length of the valid UTF-8 sequence at `index`, or null when the byte
/// there does not start one, by the same rule `terminalSafeToken` applies.
fn validUtf8SequenceLength(raw: []const u8, index: usize) ?usize {
    if (raw[index] < 0x80) return 1;
    const sequence_len = std.unicode.utf8ByteSequenceLength(raw[index]) catch return null;
    if (index + sequence_len > raw.len) return null;
    _ = display_width.decodeUtf8Sequence(raw[index .. index + sequence_len]) catch return null;
    return sequence_len;
}

/// The most bytes of one UTF-8 sequence a buffer can end partway through. A
/// sequence is at most four bytes, so only the last three can start one that
/// the buffer cut short.
pub const max_incomplete_utf8_tail = 3;

/// Number of bytes at the end of `bytes` that start a UTF-8 sequence the buffer
/// cut short, at most `max_incomplete_utf8_tail`. A byte that never starts a
/// sequence, and a buffer that ends in continuation bytes alone, have none.
pub fn incompleteUtf8Tail(bytes: []const u8) usize {
    var back: usize = 1;
    while (back <= @min(max_incomplete_utf8_tail, bytes.len)) : (back += 1) {
        const byte = bytes[bytes.len - back];
        if (byte & 0b1100_0000 == 0b1000_0000) continue;
        const needed = std.unicode.utf8ByteSequenceLength(byte) catch return 0;
        return if (needed > back) back else 0;
    }
    return 0;
}

/// Returns true when `raw` is valid printable terminal text and
/// `encodeTerminalSafe` would preserve it byte-for-byte.
pub fn isTerminalSafe(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

/// Returns true when `raw` draws as it is under `appendTerminalSafeText`:
/// line breaks and tabs are its only control bytes, and the rest is valid
/// UTF-8 with no C1 control.
pub fn isTerminalSafeText(raw: []const u8) bool {
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] == '\n' or raw[index] == '\t') {
            index += 1;
            continue;
        }
        var token_buf: [12]u8 = undefined;
        const token = escapedToken(raw, index, &token_buf, .controls);
        if (token.source_len != token.bytes.len) return false;
        if (!std.mem.eql(u8, raw[index .. index + token.source_len], token.bytes)) return false;
        index += token.source_len;
    }
    return true;
}

/// Appends prose of any number of lines, such as a prompt or a model's reply,
/// ready to draw: line breaks and tabs stay, a carriage return before a line
/// break is dropped, and every other control byte, C1 control, and invalid
/// UTF-8 byte becomes the visible escape `encodeTerminalSafe` writes. Unlike
/// `appendTerminalSafeLine`, it keeps zero-width joiners, direction marks,
/// and other invisible format characters, which emoji sequences and some
/// scripts need.
pub fn appendTerminalSafeText(
    alloc: std.mem.Allocator,
    out: *std.ArrayList(u8),
    raw: []const u8,
) error{OutOfMemory}!void {
    out.print(alloc, "{f}", .{terminalSafeText(raw)}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// `appendTerminalSafeText` as an owned copy, for outside text that goes
/// into a notice, such as a saved session's title. Caller owns it.
pub fn dupeTerminalSafeText(alloc: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]u8 {
    return alloc.print("{f}", .{terminalSafeText(raw)});
}

/// `raw` as a `{f}` format argument, written as `appendTerminalSafeText`
/// appends it.
pub fn terminalSafeText(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = false };
}

/// As `terminalSafeText`, for a field of one line, such as a file name in a
/// report: a line break or tab shows as its escape too, so it cannot start a
/// line that looks like the report's own.
pub fn terminalSafeTextLine(raw: []const u8) TerminalSafeText {
    return .{ .raw = raw, .one_line = true };
}

const TerminalSafeText = struct {
    raw: []const u8,
    one_line: bool,

    pub fn format(self: TerminalSafeText, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const raw = self.raw;
        var index: usize = 0;
        while (index < raw.len) {
            const byte = raw[index];
            if (!self.one_line and (byte == '\n' or byte == '\t')) {
                try writer.writeByte(byte);
                index += 1;
                continue;
            }
            if (!self.one_line and byte == '\r' and index + 1 < raw.len and raw[index + 1] == '\n') {
                index += 1;
                continue;
            }
            var token_buf: [12]u8 = undefined;
            const token = escapedToken(raw, index, &token_buf, .controls);
            try writer.writeAll(token.bytes);
            index += token.source_len;
        }
    }
};

/// Returns true when `url` can be an OSC 8 link target as it is: printable
/// ASCII with no space, so nothing in it can end the sequence. Show any other
/// address as text instead.
pub fn isLinkTarget(url: []const u8) bool {
    if (url.len == 0) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

pub fn terminalSafeVisibleWidth(raw: []const u8) usize {
    var width: usize = 0;
    var index: usize = 0;
    while (index < raw.len) {
        var token_buf: [12]u8 = undefined;
        const token = terminalSafeToken(raw, index, &token_buf);
        width += display_width.visibleWidth(token.bytes);
        index += token.source_len;
    }
    return width;
}

pub fn clippedLabel(buf: []u8, text: []const u8, max_len: usize) []const u8 {
    if (buf.len == 0 or max_len == 0) return "";
    if (display_width.visibleWidth(text) <= max_len) return text;

    const keep_limit = if (max_len > 3) max_len - 3 else 0;
    const prefix = display_width.prefixByWidth(text, keep_limit);
    const keep = @min(prefix.len, buf.len);
    if (keep == 0) return display_width.prefixByWidth(text, max_len);

    @memcpy(buf[0..keep], prefix[0..keep]);
    if (keep + 3 <= buf.len) {
        @memcpy(buf[keep .. keep + 3], "...");
        return buf[0 .. keep + 3];
    }
    return buf[0..keep];
}

pub fn sanitizeModelText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (isModelSafeText(text)) return text;
    return arena.print("binary or non-utf8 tool output omitted ({d} bytes)", .{text.len});
}

/// Overwrites every occurrence of `secret` in `text` with `*`, in place, so
/// the text keeps its length. An empty secret masks nothing.
pub fn maskLiteral(text: []u8, secret: []const u8) void {
    if (secret.len == 0) return;
    var rest = text;
    while (std.mem.find(u8, rest, secret)) |at| {
        @memset(rest[at..][0..secret.len], '*');
        rest = rest[at + secret.len ..];
    }
}

pub fn maskSecrets(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskSecretsWith(arena, text, null);
}

/// `maskSecrets`, which also puts each secret value it masks in `values` when
/// one is given. The values are slices of `text`, not copies, so `text` must
/// outlive them.
fn maskSecretsWith(arena: std.mem.Allocator, text: []const u8, values: ?*SecretValues) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const modified = writeMaskedSecrets(&out.writer, arena, text, values) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    if (!modified) return text;
    return out.toOwnedSlice();
}

fn writeMaskedSecrets(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    text: []const u8,
    values: ?*SecretValues,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!bool {
    var spans: SecretSpans = .{ .text = text };
    var written: usize = 0;
    var modified = false;
    while (spans.next()) |span| {
        modified = true;
        if (values) |collected| try collected.put(arena, text[span.prefix_end..][0..span.value_len]);
        try writer.writeAll(text[written..span.prefix_end]);
        try writer.writeAll(redaction_marker);
        debug_trace.logf("core", "secret redacted kind={s} bytes={d}", .{ span.kind, span.value_len });
        written = span.prefix_end + span.value_len;
    }
    if (!modified) return false;
    try writer.writeAll(text[written..]);
    return true;
}

/// The text that replaces each secret span in masked output.
const redaction_marker = "[redacted]";

/// `maskSecrets` for the crash handler. It writes the masked `text` into `out`
/// and returns the part that was written. It allocates nothing, takes no lock,
/// and logs nothing, so the crash handler may call it.
///
/// The result is always a prefix of what `maskSecrets` returns. A marker is
/// written whole or not at all, so none is cut, and no secret byte is written.
/// Only the start of a new secret is limited: one that starts past the room left
/// in `out` could never be written, so it is not searched for. `findSecretSpan`
/// still reads all of `text`, so a secret that starts inside `out` and runs past
/// its end is matched whole.
pub fn maskSecretsInto(out: []u8, text: []const u8) []const u8 {
    return maskSecretsIntoScan(out, text).masked;
}

/// What `maskSecretsIntoScan` wrote, and how far its span search read in `text`.
const IntoScan = struct { masked: []const u8, searched_to: usize };

/// `maskSecretsInto`, which also reports how far the span search read. A test
/// uses `searched_to` to pin the bound: the search never reads past the room
/// left in `out` for a new secret.
fn maskSecretsIntoScan(out: []u8, text: []const u8) IntoScan {
    var spans: SecretSpans = .{ .text = text };
    var used: usize = 0;
    var written: usize = 0;
    while (out.len > used) {
        const limit = written + (out.len - used);
        const span = spans.nextBefore(limit) orelse {
            _ = copyPrefixInto(out, &used, text[written..]);
            break;
        };
        if (!copyPrefixInto(out, &used, text[written..span.prefix_end])) break;
        if (out.len - used < redaction_marker.len) break;
        @memcpy(out[used..][0..redaction_marker.len], redaction_marker);
        used += redaction_marker.len;
        written = span.prefix_end + span.value_len;
    }
    return .{ .masked = out[0..used], .searched_to = spans.at };
}

/// Copies as much of `bytes` as fits in `out` after `used`, and returns whether
/// all of it fit.
fn copyPrefixInto(out: []u8, used: *usize, bytes: []const u8) bool {
    const n = @min(bytes.len, out.len - used.*);
    @memcpy(out[used.*..][0..n], bytes[0..n]);
    used.* += n;
    return n == bytes.len;
}

/// Whether `c` can be part of a run of secret bytes. Keys and tokens are
/// runs of letters, digits, `-`, `_`, and `.`, and an assignment's value
/// can also hold symbols such as `/`, `+`, and `=`. Whitespace, quotes, and
/// the brackets and separators of JSON and shell text end every such run,
/// and so do bytes that are not ASCII, which no key or token holds.
fn inSecretRun(c: u8) bool {
    return secret_run_bytes[c];
}

/// `inSecretRun` for each byte, looked up rather than tested, since masking
/// asks it for every byte of a long run.
const secret_run_bytes: [256]bool = blk: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*entry, byte| {
        const c: u8 = @intCast(byte);
        entry.* = c < 0x80 and !std.ascii.isWhitespace(c) and switch (c) {
            '"', '\'', '`', '\\', ',', ';', '(', ')', '[', ']', '{', '}', '<', '>', '|' => false,
            else => true,
        };
    }
    break :blk table;
};

/// The secret spans of a text in order, as `findSecretSpan` finds them. The
/// masking walk and `SecretValues.collect` both use it, so they find the same
/// secrets. A caller writes or keeps the bytes between spans itself.
const SecretSpans = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *SecretSpans) ?SecretSpan {
        return self.nextBefore(self.text.len);
    }

    /// The next span whose secret starts before `limit`. Only the starts are
    /// limited: `findSecretSpan` reads the whole text, so a span that starts
    /// before `limit` and runs past it is returned whole.
    fn nextBefore(self: *SecretSpans, limit: usize) ?SecretSpan {
        const end = @min(limit, self.text.len);
        while (self.at < end) {
            if (findSecretSpan(self.text, self.at)) |span| {
                self.at = span.prefix_end + span.value_len;
                return span;
            }
            self.at += 1;
        }
        return null;
    }
};

/// The public prefix of a `Bearer` token, which holds a space.
const bearer_prefix = "Bearer ";

/// The whole secret values that `maskSecretsCutShortCollect` masks, each kept
/// once, so a later pass can mask the pieces that a wrap leaves of them. A
/// value is a slice of the text it was found in, not a copy, and `arena` holds
/// only the set's own storage, so that text must outlive the set.
pub const SecretValues = struct {
    /// Past this many distinct values, `overflow` is set and no more are
    /// kept, so a transcript full of keys cannot make masking slow.
    pub const max_values = 1024;

    values: std.ArrayList([]const u8) = .empty,
    seen: std.array_hash_map.String(void) = .empty,
    overflow: bool = false,

    /// Keeps `value` once. A distinct value past `max_values` sets `overflow`
    /// and is not kept. A `Bearer` value also keeps its token, the part after
    /// the prefix: a row that wraps at the space holds the token alone, which
    /// the whole value would never match.
    fn put(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        try self.keep(arena, value);
        if (value.len > bearer_prefix.len and std.mem.startsWith(u8, value, bearer_prefix)) {
            try self.keep(arena, value[bearer_prefix.len..]);
        }
    }

    /// `put` without the `Bearer` split.
    fn keep(self: *SecretValues, arena: std.mem.Allocator, value: []const u8) !void {
        // `[redacted]` is what masking writes, and a bare `Bearer` is a word, not
        // a token: `TOKEN=Bearer xoxb-...` collects it. Keeping either would make
        // every occurrence of it a piece of a secret.
        if (std.mem.eql(u8, value, "[redacted]") or std.mem.eql(u8, value, "Bearer")) return;
        if (self.overflow or self.seen.contains(value)) return;
        if (self.values.items.len == max_values) {
            self.overflow = true;
            return;
        }
        try self.seen.put(arena, value, {});
        try self.values.append(arena, value);
    }

    /// Puts every secret value that `maskSecretsWith` would mask in `text`, and
    /// masks nothing. A caller uses it for text it shows in pieces, where the
    /// masked copy would be thrown away. Like `put`, the values are slices of
    /// `text`.
    pub fn collect(self: *SecretValues, arena: std.mem.Allocator, text: []const u8) !void {
        var spans: SecretSpans = .{ .text = text };
        while (spans.next()) |span| try self.put(arena, text[span.prefix_end..][0..span.value_len]);
    }
};

/// The fewest bytes of a secret value that `maskSecretPieces` masks at the start
/// or the end of a row. A piece of one to three bytes is a documented limit at
/// those edges: an overlap that short occurs in too many ordinary words, so the
/// row keeps it.
const min_secret_piece_bytes = 4;

/// The fewest bytes of a lone run that `maskSecretPieces` masks as a piece of a
/// secret. A table column can shrink to the narrowest width, `table_min_column_width`
/// in transcript_blocks.zig, which is three cells, so one row of a narrow cell can
/// show three bytes of a token. A lone run wholly inside the value's public prefix
/// is still common text, whatever its length.
pub const min_secret_cell_piece_bytes = 3;

/// The most bytes that `maskSecretPieces` may compare across one trace. A crafted
/// set of values or a long row would otherwise make the comparison slow. A trace
/// shares one budget over all of its rows. At about five nanoseconds a byte,
/// this bounds the comparison work of a trace to about 20 milliseconds.
pub const max_piece_compare_bytes = 4 * 1024 * 1024;

/// `row` with each piece of a known secret value replaced by `[redacted]`.
/// A row splits into segments at bytes that are not ASCII, such as box-drawing
/// borders and CJK text, at `|`, and at a gap of `column_gap_spaces` or more
/// spaces, which a borderless table grid puts between its columns. A wrap cuts
/// a value where a line of a segment ends, so its pieces sit at the edges of a
/// segment: the last run of secret bytes, when the run's end is the value's
/// start; the first run, when the run's start is the value's end; and a
/// segment's only run, when a value holds all of it. A
/// whole value in the middle of a segment is left to `maskSecrets`. A start or
/// end piece must be at least `min_secret_piece_bytes` long, and a lone run at
/// least `min_secret_cell_piece_bytes`. A lone run is a piece only where
/// it runs past the value's public prefix, such as `sk-` or `Bearer `, since a
/// run wholly inside that prefix is common text. A start piece is that case at
/// the value's start. The first run's end piece is the value's own tail, so it
/// has no such rule.
/// Every comparison is charged to `budget`, the bytes that a trace may still
/// compare. When the budget would go below zero, the call returns
/// `error.SecretPieceBudgetSpent` and masks nothing: the caller decides what to
/// show in its place.
/// Returns `row` itself when nothing is masked or `values` is empty; otherwise
/// the result is allocated in `arena`.
pub fn maskSecretPieces(arena: std.mem.Allocator, row: []const u8, values: []const []const u8, budget: *usize) ![]const u8 {
    if (values.len == 0) return row;
    var marks: ?[]bool = null;
    var segments: RowSegments = .{ .row = row };
    while (segments.next()) |segment| {
        try markSegmentPieces(arena, row, segment.start, segment.end, values, &marks, budget);
    }

    const masked = marks orelse return row;
    var out: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (index < row.len) {
        const is_masked = masked[index];
        var end = index + 1;
        while (end < row.len and masked[end] == is_masked) end += 1;
        if (is_masked) {
            try out.appendSlice(arena, "[redacted]");
        } else {
            try out.appendSlice(arena, row[index..end]);
        }
        index = end;
    }
    return out.items;
}

/// Whether `byte` ends a segment for `maskSecretPieces`. A byte that is not
/// ASCII belongs to a glyph such as a border or CJK text, which no secret
/// holds, and `|` is the ASCII table border.
fn isSegmentBreak(byte: u8) bool {
    return byte >= 0x80 or byte == '|';
}

/// The fewest spaces in a row that end a segment for `maskSecretPieces`: no
/// more than the gap between the columns of a borderless table grid
/// (`table_layout.borderless_gap_cells`). Words in prose and in one cell are
/// one space apart, so they stay in one segment. The trace_report.zig test
/// "trace masks every piece of a secret that a table wraps, in every layout and
/// width" pins it.
pub const column_gap_spaces = 2;

/// A half-open byte range of a row.
const ByteRange = struct {
    start: usize,
    end: usize,
};

/// The segments of a row in order, as `maskSecretPieces` describes them. The
/// bytes that split them belong to no segment. Each byte is read once, so a
/// long run of spaces costs no more than its length.
const RowSegments = struct {
    row: []const u8,
    /// Where the next segment starts, or past the row's end once the last
    /// segment is out.
    at: usize = 0,

    fn next(self: *RowSegments) ?ByteRange {
        if (self.at > self.row.len) return null;
        const start = self.at;
        var index = start;
        while (index < self.row.len) {
            if (isSegmentBreak(self.row[index])) {
                self.at = index + 1;
                return .{ .start = start, .end = index };
            }
            if (self.row[index] != ' ') {
                index += 1;
                continue;
            }
            var spaces_end = index + 1;
            while (spaces_end < self.row.len and self.row[spaces_end] == ' ') spaces_end += 1;
            if (spaces_end - index >= column_gap_spaces) {
                self.at = spaces_end;
                return .{ .start = start, .end = index };
            }
            index = spaces_end;
        }
        self.at = self.row.len + 1;
        return .{ .start = start, .end = self.row.len };
    }
};

/// The first and the last run of secret bytes in a segment.
const SegmentRunEdges = struct {
    first: ByteRange,
    last: ByteRange,
};

/// The first and the last runs of `inSecretRun` bytes in `row[start..end]`, or
/// null when the segment has none.
fn secretRunEdges(row: []const u8, start: usize, end: usize) ?SegmentRunEdges {
    var edges: ?SegmentRunEdges = null;
    var index = start;
    while (index < end) {
        if (!inSecretRun(row[index])) {
            index += 1;
            continue;
        }
        const run_start = index;
        while (index < end and inSecretRun(row[index])) index += 1;
        const run: ByteRange = .{ .start = run_start, .end = index };
        if (edges) |*found| {
            found.last = run;
        } else {
            edges = .{ .first = run, .last = run };
        }
    }
    return edges;
}

/// The length of the longest public prefix that `value` starts with: the longest
/// key or token start that `maskSecrets` finds, such as `sk-`, `ghp_`, or
/// `Bearer `. Such a prefix is common text, so a run that lies wholly inside it
/// is not masked.
fn publicPrefixLen(value: []const u8) usize {
    var longest: usize = 0;
    for (token_prefixes ++ [_][]const u8{bearer_prefix}) |prefix| {
        if (prefix.len > longest and std.mem.startsWith(u8, value, prefix)) longest = prefix.len;
    }
    return longest;
}

/// The number of leading bytes that `a` and `b` share.
fn commonPrefixLen(a: []const u8, b: []const u8) usize {
    const limit = @min(a.len, b.len);
    var index: usize = 0;
    while (index < limit and a[index] == b[index]) index += 1;
    return index;
}

/// Charges `budget` for one comparison of `a` with `b`: the bytes they share,
/// plus one for the step that decides the comparison. When the budget cannot pay
/// for it, the call fails with `error.SecretPieceBudgetSpent` and leaves zero.
fn chargeComparison(budget: *usize, a: []const u8, b: []const u8) !void {
    const cost = commonPrefixLen(a, b) + 1;
    if (cost > budget.*) {
        budget.* = 0;
        return error.SecretPieceBudgetSpent;
    }
    budget.* -= cost;
}

/// Whether `piece` occurs in `value` at a position where it runs past the first
/// `public_len` bytes, the value's public prefix. A piece wholly inside that
/// prefix is common text, so the search starts at the first position where the
/// piece reaches past it. Each position it tries is a comparison that the
/// budget pays for, so a long value cannot make the search unbounded.
fn containsPastPrefix(value: []const u8, piece: []const u8, public_len: usize, budget: *usize) !bool {
    // A piece at `at` runs past the prefix once `at + piece.len > public_len`.
    var at: usize = (public_len + 1) -| piece.len;
    while (at + piece.len <= value.len) : (at += 1) {
        try chargeComparison(budget, piece, value[at..]);
        if (std.mem.startsWith(u8, value[at..], piece)) return true;
    }
    return false;
}

/// The offset of the longest suffix of `run` that is a prefix of `value`, when
/// that suffix is longer than the value's public prefix and at least
/// `min_secret_piece_bytes` long. The last run of a row ends in a value's start
/// when a wrap cut the value there.
fn lastRunPieceStart(run: []const u8, value: []const u8, budget: *usize) !?usize {
    const shortest = @max(min_secret_piece_bytes, publicPrefixLen(value) + 1);
    // A piece longer than the value cannot start it, so the search begins at the
    // first offset whose piece fits.
    var offset: usize = run.len -| value.len;
    while (run.len - offset >= shortest) : (offset += 1) {
        const piece = run[offset..];
        try chargeComparison(budget, piece, value);
        if (std.mem.startsWith(u8, value, piece)) return offset;
    }
    return null;
}

/// The length of the longest prefix of `run` that is a suffix of `value`, when
/// that prefix is at least `min_secret_piece_bytes` long. The first run of a
/// row starts with a value's end when a wrap cut the value there.
fn firstRunPieceLen(run: []const u8, value: []const u8, budget: *usize) !?usize {
    var len = @min(run.len, value.len);
    while (len >= min_secret_piece_bytes) : (len -= 1) {
        const piece = run[0..len];
        const tail = value[value.len - len ..];
        try chargeComparison(budget, piece, tail);
        if (std.mem.eql(u8, piece, tail)) return len;
    }
    return null;
}

/// Marks in `marks` the pieces of `values` that `row[start..end]` holds, as
/// `maskSecretPieces` describes. Runs between the first and the last are not
/// looked at, so `maskSecrets` keeps the job of masking a whole value there.
fn markSegmentPieces(
    arena: std.mem.Allocator,
    row: []const u8,
    start: usize,
    end: usize,
    values: []const []const u8,
    marks: *?[]bool,
    budget: *usize,
) !void {
    const edges = secretRunEdges(row, start, end) orelse return;
    const first = edges.first;
    const last = edges.last;
    const only_run = first.start == last.start;
    const first_len = first.end - first.start;
    for (values) |value| {
        // A lone run is a piece of the value where it runs past the value's
        // public prefix. Where it lies wholly inside the prefix, it is common text.
        const only_run_in_value = only_run and
            first_len >= min_secret_cell_piece_bytes and
            (try containsPastPrefix(value, row[first.start..first.end], publicPrefixLen(value), budget));
        if (only_run_in_value) {
            try markRange(arena, row.len, marks, first.start, first.end);
            continue;
        }
        if (try lastRunPieceStart(row[last.start..last.end], value, budget)) |offset| {
            try markRange(arena, row.len, marks, last.start + offset, last.end);
        }
        if (try firstRunPieceLen(row[first.start..first.end], value, budget)) |len| {
            try markRange(arena, row.len, marks, first.start, first.start + len);
        }
    }
}

/// Marks `row[from..to]` in `marks`. The marks are allocated on the first mark,
/// so a row that holds no piece costs no memory.
fn markRange(arena: std.mem.Allocator, row_len: usize, marks: *?[]bool, from: usize, to: usize) !void {
    if (marks.* == null) {
        const fresh = try arena.alloc(bool, row_len);
        @memset(fresh, false);
        marks.* = fresh;
    }
    @memset(marks.*.?[from..to], true);
}

/// Length of the longest prefix of `value` no longer than `limit` bytes that
/// ends on a UTF-8 boundary and keeps no part of a secret the cut splits.
/// `maskSecrets` finds a secret only whole, so a cut inside one would leave
/// its kept part unmasked. A cut inside a run of secret bytes leaves out the
/// whole run, or in a run longer than `max_split_secret_run` only a key or
/// token that starts near the cut, and when what is left ends inside a URL's
/// authority, which can hold a credential in any bytes before its `@`, the
/// URL is left out from its scheme. Assignments and quoted values need
/// neither: `maskSecrets` masks them even when they are cut short.
pub fn secretSafePrefixLen(value: []const u8, limit: usize) usize {
    if (value.len <= limit) return value.len;
    var end = withoutSplitSecretRun(value, utf8PrefixByBytes(value, limit).len);
    var word_start = end;
    while (word_start > 0 and !std.ascii.isWhitespace(value[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, value[word_start..end], "://")) |relative| {
        const scheme_end = word_start + relative;
        if (std.mem.findAny(u8, value[scheme_end + 3 .. end], "/?#@") == null) {
            var scheme_start = scheme_end;
            while (scheme_start > word_start and std.ascii.isAlphabetic(value[scheme_start - 1])) scheme_start -= 1;
            end = withoutSplitSecretRun(value, scheme_start);
        }
    }
    return end;
}

/// Longest run of secret bytes that a cut leaves out whole. A key or token
/// in a longer run keeps its start, which `maskSecrets` matches on, and
/// enough of itself to match, unless it starts in the last
/// `secret_prefix_window` bytes before the cut; then it is left out from
/// its start.
const max_split_secret_run = 512;
const secret_prefix_window = 64;
/// The starts of the keys and tokens `maskSecrets` finds without a space.
const token_prefixes = inline_key_prefixes ++ github_token_prefixes ++ aws_key_prefixes;

/// `end`, moved back past the run of secret bytes it splits, if any; in a
/// run longer than `max_split_secret_run`, only past a key or token that
/// starts within `secret_prefix_window` bytes of it.
fn withoutSplitSecretRun(value: []const u8, end: usize) usize {
    if (end == 0 or end >= value.len or !inSecretRun(value[end]) or !inSecretRun(value[end - 1])) return end;
    var start = end;
    while (start > 0 and inSecretRun(value[start - 1])) : (start -= 1) {
        if (end - start == max_split_secret_run) break;
    }
    if (start == 0 or !inSecretRun(value[start - 1])) return start;
    const window_start = end - secret_prefix_window;
    var cut = end;
    for (token_prefixes) |prefix| {
        if (std.mem.findLast(u8, value[window_start..end], prefix)) |relative| cut = @min(cut, window_start + relative);
    }
    return cut;
}

/// How far back `secretSafeSuffixStart` walks for a secret the start falls
/// inside: longer than a private key or a service account's JSON.
const max_secret_lookback = 16 * 1024;

/// Where a tail of `value` that would start at `start`, a UTF-8 boundary,
/// starts instead so it holds no part of a secret the start splits: past the
/// rest of a run of secret bytes it splits, and then past the `@` of a URL
/// credential whose scheme the tail no longer holds. `maskSecrets` could find
/// neither, because each lacks the start it matches on. A token after
/// `Bearer `, which `maskSecrets` finds only with that prefix, is left out
/// when the tail does not hold all of the prefix. A start inside a secret
/// that `maskSecrets` finds in the whole value moves past that secret first.
/// It applies its rules again wherever a step ends, until the start stays put.
pub fn secretSafeSuffixStart(value: []const u8, start: usize) usize {
    var at = start;
    while (true) {
        const next = suffixStartStep(value, at);
        if (next <= at) return at;
        at = next;
    }
}

/// `secretSafeSuffixStart`'s rules, applied once.
fn suffixStartStep(value: []const u8, start: usize) usize {
    if (start == 0 or start >= value.len) return start;
    // Walk the start's line the way `maskSecrets` does, from at most
    // `max_secret_lookback` bytes back: a start inside a secret it would find
    // in the whole value moves past that secret, because the tail alone lacks
    // the start the mask matches on, such as an assignment's key or a quoted
    // value's opening quote. No secret crosses a line break. Inside a word,
    // only a URL credential can start, so the walk skips the rest.
    const window = start -| max_secret_lookback;
    var at = if (std.mem.findScalarLast(u8, value[window..start], '\n')) |line_break| window + line_break + 1 else window;
    while (at < start) {
        if (at > 0 and isAssignmentKeyChar(value[at - 1]) and !std.mem.startsWith(u8, value[at..], "https://")) {
            at += 1;
            continue;
        }
        const span = findSecretSpan(value, at) orelse {
            at += 1;
            continue;
        };
        const span_end = span.prefix_end + span.value_len;
        if (span_end > start) return @min(span_end, value.len);
        at = @max(span_end, at + 1);
    }
    var begin = start;
    if (!std.ascii.isWhitespace(value[start - 1])) {
        if (inSecretRun(value[start - 1]) and inSecretRun(value[start])) {
            while (begin < value.len and inSecretRun(value[begin])) begin += 1;
        }
        var i = begin;
        while (i < value.len and !std.ascii.isWhitespace(value[i]) and value[i] != '/' and value[i] != '?' and value[i] != '#') : (i += 1) {
            if (value[i] == '@') {
                begin = i + 1;
                break;
            }
        }
    }
    var token = begin;
    while (token < value.len and std.ascii.isWhitespace(value[token])) token += 1;
    const bearer = "Bearer ";
    if (token >= bearer.len and begin > token - bearer.len and std.mem.eql(u8, value[token - bearer.len .. token], bearer)) {
        begin = token;
        while (begin < value.len and inSecretRun(value[begin])) begin += 1;
    }
    return begin;
}

/// `text` with each line break taken out that splits a secret: one where a
/// secret that masking finds in the line ends at the line's end and the next
/// line starts, after its indent, with a byte a secret can hold and not with a
/// secret of its own, whose prefix masking needs. The break and the indent go. A key or token that a typed or pasted line break splits then
/// reads whole again, also where a display indents the next line, and a break
/// before a key that starts its own line stays, so the key is still found. It
/// is for collecting secret values, not for display. A secret whose part
/// before the break is too short to be found is not joined. Returns `text` when
/// it takes nothing out, with no copy; otherwise the result is allocated in
/// `arena`.
pub fn joinLinesInsideSecrets(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    // Until the first join `out` stays empty and the current line is read from
    // `text`; from then on it is read from `out`. Both index the same bytes up
    // to that join, so `line_start` serves either.
    var out: std.ArrayList(u8) = .empty;
    var joined = false;
    var line_start: usize = 0;
    // Where the first join in the current line put its line's start, if any.
    var first_join: ?usize = null;
    var copied: usize = 0;
    for (text, 0..) |byte, at| {
        if (byte != '\n') continue;
        const line_end = if (at > 0 and text[at - 1] == '\r') at - 1 else at;
        const next = indentEnd(text, at + 1);
        if (joined) {
            try out.appendSlice(arena, text[copied..line_end]);
            copied = line_end;
        }
        const line = if (joined) out.items[line_start..] else text[line_start..line_end];
        const chain_bytes = if (first_join) |start| out.items.len - start else 0;
        if (next < text.len and inSecretRun(text[next]) and chain_bytes <= max_cut_short_secret_len and
            secretEndsLine(line) and !startsOwnSecret(text, next))
        {
            if (!joined) {
                try out.appendSlice(arena, text[0..line_end]);
                joined = true;
            }
            if (first_join == null) first_join = out.items.len;
            copied = next;
            continue;
        }
        line_start = if (joined) out.items.len + (at + 1 - line_end) else at + 1;
        first_join = null;
    }
    if (!joined) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// How many bytes at the end of a line `secretEndsLine` reads at least: room
/// for the longest secret masking needs whole, joined from a line that ends
/// with one that long.
const secret_line_end_window_bytes = 2 * max_cut_short_secret_len;

/// How many bytes before a run of secret bytes `secretEndsLine` also reads, for
/// the part of a secret that the run does not hold, such as `Bearer ` or an
/// assignment's key and quote.
const secret_prefix_room_bytes = 64;

/// Whether the last secret that masking finds near the end of `line` ends at
/// its end. It reads the last `secret_line_end_window_bytes` of the line. When
/// none ends there and the run of secret bytes that ends the line starts
/// before that window, as a long OIDC token after `Bearer ` or a long
/// `?access_token=` value in a URL can, it also looks for the secret that
/// holds the run, up to `max_secret_lookback` bytes back: once, from
/// `secret_prefix_room_bytes` before the run's start, and inside the run only
/// where a key can start. So a long run costs one walk over it, not a search
/// at each of its bytes.
fn secretEndsLine(line: []const u8) bool {
    const window_start = line.len -| secret_line_end_window_bytes;
    const tail = line[window_start..];
    var spans: SecretSpans = .{ .text = tail };
    var last_end: ?usize = null;
    while (spans.next()) |span| last_end = span.prefix_end + span.value_len;
    if (last_end == tail.len) return true;
    // A line no longer than the window was read whole.
    if (window_start == 0) return false;
    var run_start = line.len;
    const lowest = line.len -| max_secret_lookback;
    // Whether the run holds a byte that ends a key's name, after which a key
    // can start inside the run.
    var key_break_in_run = false;
    while (run_start > lowest and inSecretRun(line[run_start - 1])) {
        run_start -= 1;
        if (!isAssignmentKeyChar(line[run_start])) key_break_in_run = true;
    }
    if (run_start >= window_start + secret_prefix_room_bytes) return false;
    // From room for a prefix such as `Bearer ` before the run, through the
    // run up to the window. Inside the run a secret can start only after a
    // byte that cannot be part of a key's name, such as `?`, `&`, `/`, or `.`:
    // every match rejects a start right after one that can.
    const walk_end = @min(line.len, if (key_break_in_run) window_start + secret_prefix_room_bytes else run_start + 1);
    var at = run_start -| secret_prefix_room_bytes;
    while (at < walk_end) : (at += 1) {
        if (at > run_start and isAssignmentKeyChar(line[at - 1])) continue;
        const span = findSecretSpan(line, at) orelse continue;
        if (span.prefix_end + span.value_len == line.len) return true;
    }
    return false;
}

/// `text` with the parts of secrets that start a line after a break masked. A
/// break is a line feed, with or without a carriage return, or its JSON escape
/// (`\n`, `\r\n`), since tool payloads keep JSON text. After a break and the
/// next line's indent:
///
/// - A secret of its own reads `[redacted]` here, because `maskSecrets`, which
///   looks at the byte before a secret, misses one after the `n` of an escaped
///   break.
/// - Otherwise, where a secret that masking finds before the break ends at it,
///   the run of secret bytes that starts the next line reads `[redacted]`, and
///   so does each further line the run reaches whole, up to
///   `max_cut_short_secret_len` bytes.
///
/// The part before the break is left to `maskSecrets`, and a secret whose part
/// before the break is too short to be found is not masked here. Returns
/// `text` when it masks nothing; otherwise the result is allocated in `arena`.
pub fn maskSecretTailsAfterBreaks(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var line_start: usize = 0;
    // Where the last secret value masked here ended, when that was at a
    // line break: such a value can go on in the next line, as a secret that
    // ends its line can.
    var value_end_break: ?usize = null;
    var line_ends: RealLineEnds = .{ .text = text, .json = try std.json.validate(arena, text) };
    var i: usize = 0;
    while (i < text.len) {
        const break_len = lineBreakLen(text, i);
        if (break_len == 0) {
            i += 1;
            continue;
        }
        const next = indentEnd(text, i + break_len);
        if (next >= text.len or !inSecretRun(text[next])) {
            i += break_len;
            line_start = i;
            continue;
        }
        // A line that starts with a secret is that secret's own. One whose
        // key starts later in its first run, after the `.` or `:` of a name,
        // can also be the tail of a secret that ends the line before; then
        // the tail is masked with that secret in it.
        const ends_secret = value_end_break == i or secretEndsLine(text[line_start..i]);
        if (try maskSecretsFrom(arena, &out, &copied, &line_ends, next)) {
            value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
            i = copied;
            // The secret's own line, so a split tail after it is masked too.
            line_start = next;
            continue;
        }
        if (!ends_secret) {
            i += break_len;
            line_start = i;
            continue;
        }
        // The split tail: the run that starts the next line, with every
        // secret that starts in it, and each further line the run reaches
        // whole and that starts no secret of its own.
        var run_start = next;
        var masked_bytes: usize = 0;
        while (true) {
            const run_end = secretRunEnd(text, run_start);
            const extent = maskedExtent(&line_ends, run_start, run_end, null);
            try out.appendSlice(arena, text[copied..run_start]);
            try writeMask(arena, &out, text, run_start, extent.end, false);
            masked_bytes += extent.end - run_start;
            copied = extent.end;
            if (extent.end > run_end) {
                try maskWordAfterQuote(arena, &out, &copied, &line_ends, extent.closing_quote);
                value_end_break = if (lineBreakLen(text, copied) > 0) copied else null;
                break;
            }
            const chain_break = lineBreakLen(text, run_end);
            if (chain_break == 0 or masked_bytes > max_cut_short_secret_len) break;
            const chain_next = indentEnd(text, run_end + chain_break);
            if (chain_next >= text.len or !inSecretRun(text[chain_next]) or
                secretValueAt(text, chain_next, line_ends.of(chain_next), line_ends.json) != null) break;
            run_start = chain_next;
        }
        i = copied;
        line_start = copied;
    }
    if (copied == 0) return text;
    try out.appendSlice(arena, text[copied..]);
    return out.items;
}

/// Writes to `out`, from `copied.*`, the text up to and with the value of the
/// secret that `lineStartSecretValue` finds at `at` masked, and the shell
/// word after its closing quote. Returns false when no secret starts at `at`.
fn maskSecretsFrom(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    at: usize,
) !bool {
    const text = line_ends.text;
    const value = lineStartSecretValue(line_ends, at) orelse return false;
    try out.appendSlice(arena, text[copied.*..value.start]);
    try writeMask(arena, out, text, value.start, value.end, value.start > 0 and text[value.start - 1] == '\'');
    copied.* = value.end;
    try maskWordAfterQuote(arena, out, copied, line_ends, value.closing_quote);
    return true;
}

/// Writes to `out`, from `copied.*`, the rest of the shell word after the
/// `closing` quote at `copied.*` masked: a shell word goes on after its
/// closing quote, as `KEY='a'b'c'` is `abc`, through each unquoted run and
/// each part in the same quotes, with every secret that starts in them
/// (`maskedExtent`). A part in the other quotes is left: in a tool payload a
/// `"` ends the JSON string.
fn maskWordAfterQuote(
    arena: std.mem.Allocator,
    out: *std.ArrayList(u8),
    copied: *usize,
    line_ends: *RealLineEnds,
    closing: ?u8,
) !void {
    const text = line_ends.text;
    const json = line_ends.json;
    var quote = Quote.at(text, copied.*, closing orelse return, json) orelse return;
    var at = copied.* + quote.len();
    while (at < text.len) {
        const in_quotes = quote.isAt(text, at);
        if (!in_quotes and !inSecretRun(text[at])) return;
        const part_start = if (in_quotes) at + quote.len() else at;
        const part_end = if (in_quotes) quote.partEnd(text, part_start, json) else secretRunEnd(text, at);
        const extent = maskedExtent(line_ends, part_start, part_end, if (in_quotes) quote.byte else null);
        if (extent.end > part_start) {
            try out.appendSlice(arena, text[copied.*..part_start]);
            try writeMask(arena, out, text, part_start, extent.end, in_quotes and quote.byte == '\'');
            copied.* = extent.end;
        }
        if (extent.end > part_end) {
            quote = Quote.at(text, copied.*, extent.closing_quote orelse return, json) orelse return;
            at = copied.* + quote.len();
        } else if (in_quotes) {
            if (!quote.isAt(text, part_end)) return;
            at = part_end + quote.len();
        } else at = part_end;
    }
}

/// A shell quote in a tool payload: the byte itself, or, in a JSON payload, a
/// `"` written as the escape `\"`. There a bare `"` ends the JSON string, not
/// a part of the word.
const Quote = struct {
    byte: u8,
    escaped: bool,

    /// The quote `byte` at `index` in `text`, bare or as the escape `\"`,
    /// or null. In a `json` payload a `"` is only its escape.
    fn at(text: []const u8, index: usize, byte: u8, json: bool) ?Quote {
        if (byte == '"' and isEscapedQuote(text, index)) return .{ .byte = byte, .escaped = true };
        if (json and byte == '"') return null;
        if (index < text.len and text[index] == byte) return .{ .byte = byte, .escaped = false };
        return null;
    }

    fn len(self: Quote) usize {
        return if (self.escaped) 2 else 1;
    }

    fn isAt(self: Quote, text: []const u8, index: usize) bool {
        if (self.escaped) return isEscapedQuote(text, index);
        return index < text.len and text[index] == self.byte;
    }

    /// Where the part that starts at `index`, after this opening quote,
    /// ends: before its closing quote, at a real line break, or at the end.
    fn partEnd(self: Quote, text: []const u8, index: usize, json: bool) usize {
        if (self.escaped) return beforeQuoteEscape(text, index, quotedPartEnd(text, index, self.byte));
        if (!json or self.byte != '\'') return quotedPartEnd(text, index, self.byte);
        // In a JSON payload a bare `"` ends the JSON string, so a part in
        // `'` does not read past it.
        var end = index;
        while (end < text.len and text[end] != '\'' and text[end] != '\n' and text[end] != '\r' and
            !(text[end] == '"' and !escapesQuote(text, index, end))) end += 1;
        return end;
    }
};

/// Whether the `"` at `end` in `text` is escaped: an odd run of backslashes
/// in `text[start..end]` comes right before it.
fn escapesQuote(text: []const u8, start: usize, end: usize) bool {
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return (end - at) % 2 == 1;
}

/// Where a value in `text[start..end]` ends when a bare `"`, the end of the
/// JSON string, comes inside it: at that `"`, or at `end`.
fn beforeBareQuote(text: []const u8, start: usize, end: usize) usize {
    var at = start;
    while (std.mem.findScalarPos(u8, text[0..end], at, '"')) |quote| : (at = quote + 1) {
        if (!escapesQuote(text, start, quote)) return quote;
    }
    return end;
}

/// Whether the JSON escape `\"` starts at `at` in `text`.
fn isEscapedQuote(text: []const u8, at: usize) bool {
    return at + 1 < text.len and text[at] == '\\' and text[at + 1] == '"';
}

/// Writes `[redacted]` to `out` for `text[from..to]`, and after it one `'`
/// when the masked value `opened` with `'` or the masked bytes hold a `'`,
/// unless a `'` comes right after them. `maskSecretsCutShort` reads the
/// masked text again and reads a value in `'` up to the next `'`: the one
/// written here stands where the first hidden one was, or closes a value
/// that the end of its JSON string or line cut. Without it the second pass
/// reads on into the next field or line and hides the key of the secret
/// there, which then shows in plain text.
fn writeMask(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8, from: usize, to: usize, opened: bool) !void {
    try out.appendSlice(arena, redaction_marker);
    if (to < text.len and text[to] == '\'') return;
    if (opened or std.mem.findScalar(u8, text[from..to], '\'') != null) try out.append(arena, '\'');
}

/// Where the quoted part that starts at `at` in `text`, after its opening
/// `quote`, ends: at its closing quote, at a real line break, or at the end
/// of `text`, as `assignmentValueSpan` reads a quoted value.
fn quotedPartEnd(text: []const u8, at: usize, quote: u8) usize {
    var end = at;
    while (end < text.len and text[end] != quote and text[end] != '\n' and text[end] != '\r') end += 1;
    return end;
}

/// Where the run of secret bytes that starts at `at` in `text` ends.
fn secretRunEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len and inSecretRun(text[end])) end += 1;
    return end;
}

/// Where a masked part of `text` ends, and the quote that closes it there.
const MaskedExtent = struct {
    end: usize,
    closing_quote: ?u8,
};

/// How far masking `text[from..to]`, a value or a tail that `closing`
/// closes, if anything, must reach: past `to` to the end of each secret that
/// starts in it and ends later, and so on from there. Masking a secret's
/// start without its value would hide its key or prefix from `maskSecrets`
/// and leave the value in plain text. Secrets are found as `maskSecrets`
/// finds them, at every byte, and right after the `n` of an escaped break
/// the text is read from there, as a line's start. A secret's value ends as
/// in shell text: an unquoted one at whitespace or a line break, a quoted
/// one at its closing quote.
///
/// A byte inside an assignment value found here is read only when a secret
/// that starts there can end after that value (`mayLeaveValue`). Any other
/// secret that starts there ends at or before the byte that ends the value,
/// so it cannot reach further, and skipping it keeps each byte read about
/// once, not once for each key in a run like `TOKEN=TOKEN=...`.
fn maskedExtent(line_ends: *RealLineEnds, from: usize, to: usize, closing: ?u8) MaskedExtent {
    const text = line_ends.text;
    var extent: MaskedExtent = .{ .end = to, .closing_quote = closing };
    var cover: ?SecretValue = null;
    var at = from;
    while (at < extent.end) : (at += 1) {
        if (cover) |value| {
            if (at >= value.start and at < value.end and !mayLeaveValue(text, at)) continue;
        }
        const value = secretValueAt(text, at, line_ends.of(at), line_ends.json) orelse continue;
        if (value.end > extent.end) extent = .{ .end = value.end, .closing_quote = value.quote };
        if (value.assignment and (cover == null or value.end > cover.?.end)) cover = value;
    }
    return extent;
}

/// Whether a secret that starts at `at` in `text`, inside an assignment's
/// value, can end after that value. Such a value ends at whitespace, a line
/// break, or a quote, and only three secrets read on past those: a URL's
/// credentials, which end at their `@`, a `Bearer ` token, whose prefix
/// holds a space, and an assignment whose value is in quotes, which ends at
/// its own quote. Its key starts where `findSecretSpan` lets one start: not
/// right after a key's own byte, but right after an escaped break, as
/// `secretValueAt` reads one, and after a `"`, whose assignment reads its
/// value to the next `"`.
fn mayLeaveValue(text: []const u8, at: usize) bool {
    if (std.mem.startsWith(u8, text[at..], "https://") or std.mem.startsWith(u8, text[at..], "Bearer ")) return true;
    if (at > 0 and isAssignmentKeyChar(text[at - 1]) and !afterEscape(text, at)) return false;
    var eq = at;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) eq += 1;
    if (eq == at or eq + 1 >= text.len or text[eq] != '=') return false;
    return text[eq + 1] == '\'' or text[eq + 1] == '"' or (at > 0 and text[at - 1] == '"');
}

/// Whether `at` in `text` comes right after the JSON escape of a line feed,
/// a carriage return, or a tab.
fn afterEscape(text: []const u8, at: usize) bool {
    return at >= 2 and text[at - 2] == '\\' and
        (text[at - 1] == 'n' or text[at - 1] == 'r' or text[at - 1] == 't');
}

/// The value of a secret that starts at `at` in `text`: `text[start..end]`,
/// the quote that ends it, if it is an assignment value that a quote ends
/// (`AssignmentValueSpan.quote`), and whether it is an assignment's value at
/// all.
const SecretValue = struct {
    start: usize,
    end: usize,
    quote: ?u8,
    assignment: bool,
};

/// The value of the secret that masking finds at `at` in `text`, whose line
/// ends at `line_end` (`realLineEnd`). It is found as `maskSecrets` finds
/// it, except that right after a JSON escape, such as the `n` of an escaped
/// break, the text is read from `at`, as a line's start. Its value ends as
/// in shell text: an unquoted one at whitespace or the line's end, one that
/// a quote ends at that quote, over line breaks, and a URL's credentials at
/// their `@`. A quote ends a value in quotes and the value of a `"KEY=value"`
/// assignment, which runs to the next `"`. So the line is read to its end,
/// and past it only for such a value that reaches it or opens at it, or a
/// URL that starts at `at`; that value then ends at the next quote of its
/// kind and a URL at the next `/`, so each byte is read about twice.
fn secretValueAt(text: []const u8, at: usize, line_end: usize, json: bool) ?SecretValue {
    // No secret starts at a line break.
    if (at >= line_end) return null;
    const view_start = if (afterEscape(text, at)) at else 0;
    const in_line = findSecretSpan(text[view_start..line_end], at - view_start);
    var span = in_line;
    const read_on = if (in_line) |found|
        view_start + found.prefix_end + found.value_len == line_end and found.quote != null
    else
        (line_end > at and (text[line_end - 1] == '\'' or text[line_end - 1] == '"')) or
            std.mem.startsWith(u8, text[at..], "https://") or
            // A `"KEY=` that ends its line: its value starts on the next.
            (at > view_start and text[at - 1] == '"' and text[line_end - 1] == '=');
    if (read_on) {
        if (findSecretSpan(text[view_start..], at - view_start)) |whole| {
            if (whole.quote != null or std.mem.eql(u8, whole.kind, "url_credentials")) span = whole;
        }
    }
    const found = span orelse return null;
    const start = view_start + found.prefix_end;
    var end = start + found.value_len;
    // The value of a `"KEY=value"` assignment ends at a `"`, which in a tool
    // payload is the JSON escape `\"`; its backslash is part of the escape.
    if (found.quote == '"' and text[start - 1] != '"') end = beforeQuoteEscape(text, start, end);
    if (json) {
        // A value that a bare `"` opens starts after the end of the JSON string.
        if (found.quote == '"' and text[start - 1] == '"' and !escapesQuote(text, view_start, start - 1)) return null;
        // A bare `"` ends the JSON string, so no value reads past it.
        end = beforeBareQuote(text, start, end);
    }
    return .{
        .start = start,
        .end = end,
        .quote = found.quote,
        .assignment = std.mem.eql(u8, found.kind, "assignment"),
    };
}

/// `realLineEnd` for each place `maskSecretTailsAfterBreaks` asks about, which
/// only moves forward, so a text with no line break is read once, not once
/// for each place.
const RealLineEnds = struct {
    text: []const u8,
    /// Whether `text` is a whole JSON document, as tool arguments and the
    /// shell's results are. There a shell `"` is the escape `\"` and a bare
    /// `"` ends a JSON string. A cut piece or other text keeps the rules
    /// that read a bare `"` as a shell quote.
    json: bool = false,
    from: usize = 1,
    end: usize = 0,

    fn of(self: *RealLineEnds, at: usize) usize {
        if (at < self.from or at > self.end) {
            self.from = at;
            self.end = realLineEnd(self.text, at);
        }
        return self.end;
    }
};

/// Where the line that holds `at` in `text` ends for a secret's value: at
/// the next line feed or JSON-escaped one, or at the end of `text`. An
/// escaped backslash before an `n`, as in `\\n`, is a backslash and an `n`.
fn realLineEnd(text: []const u8, at: usize) usize {
    var end = at;
    while (end < text.len) {
        if (text[end] == '\n' or (text[end] == '\r' and end + 1 < text.len and text[end + 1] == '\n')) return end;
        if (text[end] == '\\' and end + 1 < text.len) {
            if (text[end + 1] == 'n' or (text[end + 1] == 'r' and std.mem.startsWith(u8, text[end + 2 ..], "\\n"))) return end;
            end += 2;
        } else end += 1;
    }
    return text.len;
}

/// The length of the line break at `at` in `text`: a line feed, a carriage
/// return and line feed, or the JSON escape of either; 0 when none starts there.
fn lineBreakLen(text: []const u8, at: usize) usize {
    const rest = text[at..];
    if (std.mem.startsWith(u8, rest, "\n")) return 1;
    if (std.mem.startsWith(u8, rest, "\r\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\\n")) return 2;
    if (std.mem.startsWith(u8, rest, "\\r\\n")) return 4;
    return 0;
}

/// The first byte at or after `at` past a line's indent: spaces, tabs, the JSON
/// escape of a tab (`\t`), since tool payloads keep JSON text, and the rule
/// (`│`) a code block or a quote draws before each line.
fn indentEnd(text: []const u8, at: usize) usize {
    const rule = "\xe2\x94\x82";
    var end = at;
    while (end < text.len) {
        if (text[end] == ' ' or text[end] == '\t') {
            end += 1;
        } else if (std.mem.startsWith(u8, text[end..], "\\t")) {
            end += 2;
        } else if (std.mem.startsWith(u8, text[end..], rule)) {
            end += rule.len;
        } else break;
    }
    return end;
}

/// Whether the transcript line that starts at `at` in `text` starts a secret
/// of its own, as `lineSecretSpan` finds one. Transcript text breaks only at
/// real line feeds, where every secret ends, so it is read to its end.
fn startsOwnSecret(text: []const u8, at: usize) bool {
    return lineSecretSpan(text, at, text.len, max_cut_short_secret_len) != null;
}

/// The first secret that masking finds in `text[at..end]` that starts in its
/// first run of secret bytes, at most `starts` bytes in, with its offsets
/// counted from `at`. The text is read from `at`, so a byte before it, such
/// as the `n` of an escaped break, does not hide the secret. Inside the run a
/// secret starts only after a byte that cannot be part of a key's name, such
/// as the `.` of `CFG.API_KEY=` or the `:` of `Authorization:Bearer`.
/// `max_cut_short_secret_len` starts cover any real name's prefix, so a long
/// run costs no more than a short one.
fn lineSecretSpan(text: []const u8, at: usize, end: usize, starts: usize) ?SecretSpan {
    const line = text[at..end];
    const last_start = @min(line.len, starts);
    var start: usize = 0;
    while (start < last_start and inSecretRun(line[start])) : (start += 1) {
        if (start > 0 and isAssignmentKeyChar(line[start - 1])) continue;
        if (findSecretSpan(line, start)) |span| return span;
    }
    return null;
}

/// The part of a secret that `maskSecretTailsAfterBreaks` masks,
/// `text[start..end]`, and the quote that closes it at `end`, if any.
const MaskedValue = struct {
    start: usize,
    end: usize,
    closing_quote: ?u8,
};

/// The value of the secret that starts the tool payload line at `at` in
/// `text` (`secretValueAt`), with every secret that starts in it
/// (`maskedExtent`).
fn lineStartSecretValue(line_ends: *RealLineEnds, at: usize) ?MaskedValue {
    const value = secretValueAt(line_ends.text, at, line_ends.of(at), line_ends.json) orelse return null;
    const extent = maskedExtent(line_ends, value.start, value.end, value.quote);
    return .{ .start = value.start, .end = extent.end, .closing_quote = extent.closing_quote };
}

/// How far back from a cut marker `maskSecretsCutShort` looks for the start
/// of a secret: longer than any key or token `maskSecrets` needs whole.
const max_cut_short_secret_len = 512;

/// `text` with `maskSecrets` applied, and also with a key, a token, or a
/// URL credential masked when a cut marker (`...` or `…`) ends it. A
/// display that cuts text short marks the cut, and `maskSecrets` finds a
/// secret only whole, so it would leave the start of one that the cut
/// shortened unmasked. Returns `text` when nothing is masked; otherwise the
/// result is allocated in `arena`.
pub fn maskSecretsCutShort(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return maskCutShortMarkers(arena, try maskSecrets(arena, text));
}

/// `maskSecretsCutShort`, and each whole secret value it masks is put in
/// `values`, for `maskSecretPieces` to find the pieces a wrap leaves of them.
pub fn maskSecretsCutShortCollect(arena: std.mem.Allocator, text: []const u8, values: *SecretValues) std.mem.Allocator.Error![]const u8 {
    return maskCutShortMarkers(arena, try maskSecretsWith(arena, text, values));
}

/// The cut-marker pass of `maskSecretsCutShort`, over text that `maskSecrets`
/// has already masked. It is kept apart so the collecting entry point shares it.
fn maskCutShortMarkers(arena: std.mem.Allocator, masked: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var copied: usize = 0;
    var changed = false;
    var last_marker_end: usize = 0;
    var i: usize = 0;
    while (i < masked.len) {
        const marker_len: usize = if (std.mem.startsWith(u8, masked[i..], "...") or std.mem.startsWith(u8, masked[i..], "\u{2026}")) 3 else 0;
        if (marker_len == 0) {
            i += 1;
            continue;
        }
        if (cutShortSecretStart(masked, @max(@max(copied, last_marker_end), i -| max_cut_short_secret_len), i)) |start| {
            try out.appendSlice(arena, masked[copied..start]);
            try out.appendSlice(arena, "[redacted]");
            copied = i;
            changed = true;
        }
        i += marker_len;
        while (i < masked.len and masked[i] == '.') i += 1;
        last_marker_end = i;
    }
    if (!changed) return masked;
    try out.appendSlice(arena, masked[copied..]);
    return out.items;
}

/// Where a secret that a cut marker at `end` cut short starts, or null. It
/// looks no further back than `floor`.
fn cutShortSecretStart(text: []const u8, floor: usize, end: usize) ?usize {
    var word_start = end;
    while (word_start > floor and !std.ascii.isWhitespace(text[word_start - 1])) word_start -= 1;
    if (std.mem.findLast(u8, text[word_start..end], "://")) |relative| {
        const credential_start = word_start + relative + 3;
        const authority = text[credential_start..end];
        if (std.mem.findAny(u8, authority, "/?#@") == null and std.mem.findScalar(u8, authority, ':') != null) return credential_start;
    }
    var run_start = end;
    while (run_start > floor and inSecretRun(text[run_start - 1])) run_start -= 1;
    if (run_start == end) return null;
    const bearer = "Bearer ";
    if (run_start >= floor + bearer.len and std.mem.eql(u8, text[run_start - bearer.len .. run_start], bearer)) return run_start;
    var earliest: ?usize = null;
    for (token_prefixes) |prefix| {
        var search = run_start;
        while (std.mem.find(u8, text[search..end], prefix)) |relative| {
            const at = search + relative;
            if (at == run_start or !isTokenChar(text[at - 1])) {
                if (earliest == null or at < earliest.?) earliest = at;
                break;
            }
            search = at + 1;
        }
    }
    return earliest;
}

/// RFC 3986 section 3.1: scheme = ALPHA *( ALPHA / DIGIT / "+" / "-" / "." ).
pub fn isUriScheme(text: []const u8) bool {
    if (text.len == 0 or !std.ascii.isAlphabetic(text[0])) return false;
    for (text[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '+' and byte != '-' and byte != '.') return false;
    }
    return true;
}

pub fn sanitizeAssistantText(text: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, text, " \r\n\t");
    if (trimmed.len == 0) return trimmed;

    const first_break = std.mem.findScalar(u8, trimmed, '\n') orelse return trimmed;
    const first_line = std.mem.trim(u8, trimmed[0..first_break], " \r\n\t");

    const is_intro = containsIgnoreCase(first_line, "i'm fx") or
        containsIgnoreCase(first_line, "i am fx") or
        containsIgnoreCase(first_line, "local coding assistant");
    if (!is_intro) return trimmed;

    trimmed = std.mem.trimStart(u8, trimmed[first_break + 1 ..], " \r\n\t");
    return trimmed;
}

const SecretSpan = struct {
    prefix_end: usize,
    value_len: usize,
    kind: []const u8,
    /// The quote that ends an assignment's value, as `assignmentValueSpan`
    /// reads it, or null for an unquoted value and every other kind.
    quote: ?u8 = null,
};

const TerminalSafeToken = struct {
    source_len: usize,
    bytes: []const u8,
};

/// The code points a token writes as an escape: every non-printing one, or
/// only the C1 controls a terminal acts on.
const EscapedCodepoints = enum { non_printing, controls };

fn terminalSafeToken(raw: []const u8, index: usize, buf: *[12]u8) TerminalSafeToken {
    return escapedToken(raw, index, buf, .non_printing);
}

fn escapedToken(
    raw: []const u8,
    index: usize,
    buf: *[12]u8,
    comptime codepoints: EscapedCodepoints,
) TerminalSafeToken {
    const byte = raw[index];
    if (byte < 0x20 or byte == 0x7f) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }
    if (byte < 0x80) {
        return .{ .source_len = 1, .bytes = raw[index .. index + 1] };
    }

    const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    if (index + sequence_len > raw.len) {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    }

    const sequence = raw[index .. index + sequence_len];
    const codepoint = display_width.decodeUtf8Sequence(sequence) catch {
        return .{ .source_len = 1, .bytes = writeByteEscape(buf, byte) };
    };
    const escape = switch (codepoints) {
        .non_printing => isNonPrintingCodepoint(codepoint),
        .controls => codepoint >= 0x80 and codepoint <= 0x9f,
    };
    if (escape) {
        return .{ .source_len = sequence_len, .bytes = writeCodepointEscape(buf, codepoint) };
    }
    return .{ .source_len = sequence_len, .bytes = sequence };
}

fn writeTerminalSafeToken(writer: *std.Io.Writer, raw: []const u8, index: usize) !void {
    var token_buf: [12]u8 = undefined;
    const token = terminalSafeToken(raw, index, &token_buf);
    try writer.writeAll(token.bytes);
}

fn writeByteEscape(buf: *[12]u8, byte: u8) []const u8 {
    buf[0] = '\\';
    buf[1] = 'x';
    const end = 2 + std.fmt.printInt(
        buf[2..],
        byte,
        16,
        .lower,
        .{ .width = 2, .fill = '0' },
    );
    return buf[0..end];
}

fn writeCodepointEscape(buf: *[12]u8, codepoint: u21) []const u8 {
    buf[0] = '\\';
    buf[1] = 'u';
    buf[2] = '{';
    const digit_end = 3 + std.fmt.printInt(
        buf[3 .. buf.len - 1],
        codepoint,
        16,
        .lower,
        .{ .width = 4, .fill = '0' },
    );
    buf[digit_end] = '}';
    return buf[0 .. digit_end + 1];
}

fn isNonPrintingCodepoint(codepoint: u21) bool {
    return (codepoint >= 0x80 and codepoint <= 0x9f) or
        (codepoint >= 0x200b and codepoint <= 0x200f) or
        (codepoint >= 0x2028 and codepoint <= 0x202e) or
        (codepoint >= 0x2060 and codepoint <= 0x206f) or
        codepoint == 0xfeff;
}

const secret_prefixes = [_][]const u8{
    "OPENAI_API_KEY=",
    "ANTHROPIC_API_KEY=",
    "AI_GATEWAY_API_KEY=",
    "VERCEL_OIDC_TOKEN=",
    "GITHUB_TOKEN=",
    "AWS_SECRET_ACCESS_KEY=",
    "DATABASE_URL=",
    "SECRET_KEY=",
    "API_KEY=",
    "TOKEN=",
    "PASSWORD=",
    "PRIVATE_KEY=",
};

fn findSecretSpan(text: []const u8, start: usize) ?SecretSpan {
    if (matchesBasicAuthUrl(text, start)) |span| return span;
    if (matchesAwsAccessKey(text, start)) |span| return span;
    if (matchesSensitiveAssignment(text, start)) |span| return span;
    for (secret_prefixes) |prefix| {
        if ((start == 0 or !isAssignmentKeyChar(text[start - 1])) and
            start + prefix.len < text.len and
            eqlIgnoreCase(text[start .. start + prefix.len], prefix))
        {
            const value_start = start + prefix.len;
            if (secretAssignmentValueSpan(text, start, value_start)) |value| {
                return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote };
            }
        }
    }
    if (start + 3 < text.len) {
        if (matchesInlineKey(text, start)) |span| return span;
    }
    return null;
}

/// Whether `text` holds a credential token that `maskSecrets` masks on its
/// own, with no key in front: an AWS access key ID, an API key with a known
/// prefix, a Slack or GitHub token, or a `Bearer ` token. It uses the
/// matchers and prefix lists that `findSecretSpan` uses, so the token shapes
/// live in one place (R1.8).
pub fn hasSecretToken(text: []const u8) bool {
    for (0..text.len) |start| {
        if (matchesAwsAccessKey(text, start) != null) return true;
        if (start + 3 < text.len and matchesInlineKey(text, start) != null) return true;
    }
    return false;
}

/// The starts of the keys and tokens `matchesInlineKey` finds, without
/// `Bearer `, which holds a space.
const inline_key_prefixes = [_][]const u8{ "sk-", "sk_live_", "pk_live_", "github_pat_", "xoxb-", "xoxp-" };
const github_token_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_" };
const aws_key_prefixes = [_][]const u8{ "AKIA", "ASIA", "AIDA", "AGPA", "AROA", "ANPA" };

fn matchesInlineKey(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isTokenChar(text[start - 1])) return null;
    const prefixes = inline_key_prefixes ++ [_][]const u8{"Bearer "};
    for (prefixes) |prefix| {
        if (start + prefix.len < text.len and std.mem.startsWith(u8, text[start..], prefix)) {
            var end = start + prefix.len;
            while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
            const total = end - start;
            if (total >= 16) return .{ .prefix_end = start, .value_len = total, .kind = "token" };
        }
    }
    if (matchesGithubToken(text, start)) |span| return span;
    return null;
}

fn matchesGithubToken(text: []const u8, start: usize) ?SecretSpan {
    if (start + 40 > text.len) return null;
    var found = false;
    for (github_token_prefixes) |prefix| {
        if (std.mem.startsWith(u8, text[start..], prefix)) {
            found = true;
            break;
        }
    }
    if (!found) return null;
    var end = start + 4;
    while (end < text.len and isTokenChar(text[end])) : (end += 1) {}
    if (end - (start + 4) < 36) return null;
    return .{ .prefix_end = start, .value_len = end - start, .kind = "github_token" };
}

fn matchesAwsAccessKey(text: []const u8, start: usize) ?SecretSpan {
    for (aws_key_prefixes) |prefix| {
        if (start + 20 > text.len or !std.mem.startsWith(u8, text[start..], prefix)) continue;
        const candidate = text[start .. start + 20];
        for (candidate) |c| {
            if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c))) return null;
        }
        if (start > 0 and isTokenChar(text[start - 1])) return null;
        if (start + 20 < text.len and isTokenChar(text[start + 20])) return null;
        return .{ .prefix_end = start, .value_len = 20, .kind = "aws_access_key" };
    }
    return null;
}

fn matchesBasicAuthUrl(text: []const u8, start: usize) ?SecretSpan {
    const prefix = "https://";
    if (!std.mem.startsWith(u8, text[start..], prefix)) return null;
    const credential_start = start + prefix.len;
    var i = credential_start;
    var colon: ?usize = null;
    while (i < text.len and text[i] != '\n' and text[i] != '\r' and !std.ascii.isWhitespace(text[i])) : (i += 1) {
        if (text[i] == '/' or text[i] == '?' or text[i] == '#') return null;
        if (text[i] == ':' and colon == null) colon = i;
        if (text[i] == '@') {
            if (colon != null and i > credential_start) {
                return .{ .prefix_end = credential_start, .value_len = i - credential_start, .kind = "url_credentials" };
            }
            return null;
        }
    }
    return null;
}

fn matchesSensitiveAssignment(text: []const u8, start: usize) ?SecretSpan {
    if (start > 0 and isAssignmentKeyChar(text[start - 1])) return null;
    if (!isAssignmentKeyChar(text[start])) return null;

    var eq = start;
    while (eq < text.len and isAssignmentKeyChar(text[eq])) : (eq += 1) {}
    if (eq == start or eq >= text.len or text[eq] != '=') return null;
    const key = text[start..eq];
    if (!sensitiveAssignmentKey(key)) return null;

    const value_start = eq + 1;
    if (secretAssignmentValueSpan(text, start, value_start)) |value| {
        return .{ .prefix_end = value.prefix_end, .value_len = value.value_len, .kind = "assignment", .quote = value.quote };
    }
    return null;
}

const AssignmentValueSpan = struct {
    prefix_end: usize,
    value_len: usize,
    /// The quote that ends the value: its own opening quote, or the `"` of
    /// a `"KEY=value"` assignment; null when whitespace ends it.
    quote: ?u8 = null,
};

fn secretAssignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    const value = assignmentValueSpan(text, assignment_start, value_start) orelse return null;
    if (isPureSymbolicAssignment(text, assignment_start, value_start, value)) return null;
    return value;
}

fn isPureSymbolicAssignment(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
    value: AssignmentValueSpan,
) bool {
    if (text[value_start] == '\'') return false;
    if (!isPureShellVariableReference(
        text[value.prefix_end .. value.prefix_end + value.value_len],
    )) return false;
    const value_end = value.prefix_end + value.value_len;
    const outer_double_quoted = assignment_start > 0 and
        text[assignment_start - 1] == '"';
    if (text[value_start] != '"' and !outer_double_quoted) {
        return value_end == text.len or isShellWordBoundary(text, value_end);
    }

    const closing_quote = value_end;
    if (closing_quote >= text.len or text[closing_quote] != '"') return false;
    const next = closing_quote + 1;
    return next == text.len or isShellWordBoundary(text, next);
}

fn isShellWordBoundary(text: []const u8, index: usize) bool {
    return switch (text[index]) {
        ' ', '\t', '\n', ';', '&', '|', ')' => true,
        '<', '>' => index + 1 == text.len or text[index + 1] != '(',
        else => false,
    };
}

fn isPureShellVariableReference(value: []const u8) bool {
    if (value.len < 2 or value[0] != '$') return false;
    if (value[1] == '{') {
        if (value.len < 4 or value[value.len - 1] != '}') return false;
        return isShellVariableName(value[2 .. value.len - 1]);
    }
    return isShellVariableName(value[1..]);
}

fn isShellVariableName(value: []const u8) bool {
    if (value.len == 0 or !(std.ascii.isAlphabetic(value[0]) or value[0] == '_')) {
        return false;
    }
    for (value[1..]) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_')) return false;
    }
    return true;
}

fn assignmentValueSpan(
    text: []const u8,
    assignment_start: usize,
    value_start: usize,
) ?AssignmentValueSpan {
    if (value_start >= text.len) return null;

    if (text[value_start] == '"' or text[value_start] == '\'') {
        const quote = text[value_start];
        const content_start = value_start + 1;
        var end = content_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and text[end] != quote) : (end += 1) {}
        const value_len = end - content_start;
        if (value_len >= 1) return .{ .prefix_end = content_start, .value_len = value_len, .quote = quote };
        return null;
    }

    if (assignment_start > 0 and text[assignment_start - 1] == '"') {
        var end = value_start;
        while (end < text.len and text[end] != '\n' and text[end] != '\r' and
            text[end] != '"') : (end += 1)
        {}
        const value_len = end - value_start;
        if (value_len >= 1) return .{ .prefix_end = value_start, .value_len = value_len, .quote = '"' };
        return null;
    }

    var end = value_start;
    while (end < text.len and text[end] != '\n' and text[end] != '\r' and !std.ascii.isWhitespace(text[end]) and text[end] != '"' and text[end] != '\'') : (end += 1) {}
    if (end == value_start) return null;
    return .{ .prefix_end = value_start, .value_len = end - value_start };
}

/// Where a value in `text[start..end]` that a `"` at `end` closes really
/// ends. In a JSON string a shell `"` is the escape `\"`, and its backslash
/// belongs to the escape, not to the value: masking it would leave a bare
/// `"` that ends the JSON string. A backslash belongs to that escape when
/// the run of backslashes before the `"` is odd; an even run is the
/// value's own escaped backslashes.
fn beforeQuoteEscape(text: []const u8, start: usize, end: usize) usize {
    if (end >= text.len or text[end] != '"') return end;
    var at = end;
    while (at > start and text[at - 1] == '\\') at -= 1;
    return if ((end - at) % 2 == 1) end - 1 else end;
}

fn sensitiveAssignmentKey(key: []const u8) bool {
    const exact = [_][]const u8{
        "password",
        "passwd",
        "api_key",
        "apikey",
        "secret",
        "token",
        "private_key",
        "access_key",
    };
    for (exact) |needle| {
        if (eqlIgnoreCase(key, needle)) return true;
    }
    return containsIgnoreCase(key, "password") or
        containsIgnoreCase(key, "api_key") or
        containsIgnoreCase(key, "apikey") or
        containsIgnoreCase(key, "secret") or
        containsIgnoreCase(key, "token") or
        containsIgnoreCase(key, "private_key") or
        containsIgnoreCase(key, "access_key");
}

fn isAssignmentKeyChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isTokenChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

/// One fuzz input's bytes, read in order. A read past the end gives zero, so an
/// input of any length decides the whole fuzz test.
const PieceFuzzInput = struct {
    bytes: []const u8,
    at: usize = 0,

    fn next(self: *PieceFuzzInput) u8 {
        if (self.at == self.bytes.len) return 0;
        self.at += 1;
        return self.bytes[self.at - 1];
    }

    fn fill(self: *PieceFuzzInput, out: []u8) void {
        for (out) |*byte| byte.* = self.next();
    }
};
