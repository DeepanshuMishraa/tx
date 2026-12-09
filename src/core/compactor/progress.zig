//! How much of its notes the model has written, counted from the reply as it
//! streams in. The request asks for one line per tool call, starting with
//! its ID (`T12:`, or `T3–T7:` for calls that share a line), then the
//! sections Rules, Facts, Decisions, Status and Open, and Earlier when a
//! compaction folds the one before it (`ledger.writeRequest`). Each call
//! noted and each section begun moves the count, read with the notes
//! reader's own line rules (`ledger.lineStart`). A call's line is short and
//! a section holds many entries, so in a large compaction the sections
//! together weigh a third of the calls (`Counter.percent`). Only the start
//! of each line is read, so a chunk can end anywhere, even inside an ID.

const std = @import("std");
const ledger = @import("ledger.zig");

/// Receives every chunk of a reply as it arrives.
pub const TextSink = struct {
    context: *anyopaque,
    write_fn: *const fn (context: *anyopaque, chunk: []const u8) void,
    /// Told when a request is about to be sent, before any of its reply.
    asked_fn: ?*const fn (context: *anyopaque) void = null,

    pub fn write(self: TextSink, chunk: []const u8) void {
        self.write_fn(self.context, chunk);
    }

    pub fn asked(self: TextSink) void {
        if (self.asked_fn) |tell| tell(self.context);
    }
};

/// Receives the share of the notes written, from 1 to 100, each time it
/// goes up. The row that shows it holds it below 100% until tx has saved
/// the notes.
pub const Sink = struct {
    context: *anyopaque,
    written_fn: *const fn (context: *anyopaque, percent: u8) void,
    /// Told when a summary request is about to be sent: the first one, a
    /// follow-up for turns the notes left out, another model after a
    /// failure, and each part of a conversation too large for one request.
    asked_fn: ?*const fn (context: *anyopaque) void = null,
};

/// The sections every request asks for, and Earlier.
const section_count = @typeInfo(ledger.Section).@"enum".field_names.len;

/// The start of a line kept to read it. A tool ID range with its tool's name,
/// or a section heading, with Markdown around them, fits.
const line_start_bytes = 64;

/// A tool call's weight in the count; see `Counter.percent`.
const call_weight = 3;

pub const Counter = struct {
    sink: ?Sink = null,
    /// Tool calls the whole compaction notes, in every part.
    total_tools: usize = 0,
    /// Sections the last part writes.
    total_sections: usize = section_count - 1,
    /// Calls noted in the parts before this one.
    tools_before: usize = 0,
    /// This part's calls are numbered from here, one after another.
    first_tool: usize = 0,
    /// Which of this part's calls a line has noted. Borrowed from the part.
    covered: []bool = &.{},
    covered_count: usize = 0,
    /// Only the last part's sections count: each part writes them.
    sections_count: bool = false,
    seen: [section_count]bool = @splat(false),
    seen_count: usize = 0,
    line: [line_start_bytes]u8 = undefined,
    line_len: usize = 0,
    /// The line's start was read; the rest of the line is skipped.
    line_read: bool = false,
    reported: u8 = 0,

    /// Sets what the compaction notes: `tools` calls across all its parts,
    /// and Earlier too when it folds the compaction before it.
    pub fn begin(self: *Counter, tools: usize, folds: bool) void {
        self.total_tools = tools;
        self.total_sections = if (folds) section_count else section_count - 1;
    }

    /// Starts a part whose `count` calls are numbered from `first_tool`.
    /// `covered` must hold `count` flags and outlive the part; `endPart`
    /// gives it back.
    pub fn startPart(self: *Counter, covered: []bool, first_tool: usize, last: bool) void {
        @memset(covered, false);
        self.covered = covered;
        self.covered_count = 0;
        self.first_tool = first_tool;
        self.sections_count = last;
        self.seen = @splat(false);
        self.seen_count = 0;
        // A part can number more calls than the turns showed before it was
        // prepared; the count never goes down for it.
        self.total_tools = @max(self.total_tools, self.tools_before + covered.len);
        self.endLine();
    }

    pub fn endPart(self: *Counter) void {
        self.tools_before += self.covered.len;
        self.covered = &.{};
        self.covered_count = 0;
        self.endLine();
    }

    pub fn textSink(self: *Counter) TextSink {
        return .{ .context = self, .write_fn = writeChunk, .asked_fn = requestAsked };
    }

    fn writeChunk(context: *anyopaque, chunk: []const u8) void {
        const self: *Counter = @ptrCast(@alignCast(context));
        self.feed(chunk);
    }

    fn requestAsked(context: *anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(context));
        if (self.sink) |sink| if (sink.asked_fn) |tell| tell(sink.context);
    }

    /// Reads one chunk of a reply and reports the count when it went up.
    pub fn feed(self: *Counter, chunk: []const u8) void {
        for (chunk) |byte| {
            if (byte == '\n') {
                self.endLine();
                continue;
            }
            if (self.line_read) continue;
            self.line[self.line_len] = byte;
            self.line_len += 1;
            if (self.line_len == self.line.len) {
                self.readLine(true);
            } else if (byte == ':') {
                self.readLine(false);
            }
        }
        const now = self.percent();
        if (now <= self.reported) return;
        self.reported = now;
        if (self.sink) |sink| sink.written_fn(sink.context, now);
    }

    /// The share of the notes written so far, from 0 to 100. A call's line is
    /// short and a section holds many entries: in a large compaction the
    /// sections are about a quarter of the notes. So a call weighs
    /// `call_weight`, and the sections together weigh as much as a third of
    /// the calls, and never less than a call each.
    pub fn percent(self: *const Counter) u8 {
        const calls = self.total_tools * call_weight;
        const sections = @max(self.total_sections * call_weight, self.total_tools);
        const done = (self.tools_before + self.covered_count) * call_weight + sections * self.seen_count / self.total_sections;
        return @intCast(done * 100 / (calls + sections));
    }

    fn endLine(self: *Counter) void {
        if (!self.line_read and self.line_len > 0) self.readLine(true);
        self.line_len = 0;
        self.line_read = false;
    }

    /// Reads the line's start when it names calls or begins a section. A `:`
    /// can end an ID or a heading, so the line is tried there too; a line
    /// that names nothing is given up once it ends or fills the buffer.
    fn readLine(self: *Counter, last_try: bool) void {
        var buffer: [line_start_bytes]u8 = undefined;
        var arena: std.heap.FixedBufferAllocator = .init(&buffer);
        const start = ledger.lineStart(arena.allocator(), self.line[0..self.line_len]) catch null;
        if (start == null and !last_try) return;
        self.line_read = true;
        switch (start orelse return) {
            .tools => |tools| self.cover(tools.first, tools.last),
            .section => |section| self.see(section),
        }
    }

    fn see(self: *Counter, section: ledger.Section) void {
        // Only the last part's sections count, and Earlier only in a fold.
        if (!self.sections_count) return;
        if (section == .earlier and self.total_sections < section_count) return;
        const index = @backingInt(section);
        if (self.seen[index]) return;
        self.seen[index] = true;
        self.seen_count += 1;
    }

    fn cover(self: *Counter, first: usize, last: usize) void {
        const len = self.covered.len;
        if (len == 0 or last < self.first_tool) return;
        const from = @max(first, self.first_tool) - self.first_tool;
        if (from >= len) return;
        const to = @min(last - self.first_tool, len - 1);
        for (self.covered[from .. to + 1]) |*flag| {
            if (flag.*) continue;
            flag.* = true;
            self.covered_count += 1;
        }
    }
};

// Tests

const Reports = struct {
    values: [128]u8 = undefined,
    len: usize = 0,

    fn sink(self: *Reports) Sink {
        return .{ .context = self, .written_fn = record };
    }

    fn record(context: *anyopaque, value: u8) void {
        const self: *Reports = @ptrCast(@alignCast(context));
        if (self.len < self.values.len) self.values[self.len] = value;
        self.len += 1;
    }
};
