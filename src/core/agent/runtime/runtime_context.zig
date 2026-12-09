//! The runtime context is what a host adds to every request ahead of the
//! history (`append_runtime_context`): the turn context with its date and git
//! branch, the permission mode and the other runtime notes. A session sends
//! one copy of it, unchanged, on every request, resumed ones included, so the
//! cached history stays intact. The turn that captures the copy saves it
//! with its execution memory. When the current runtime context differs from
//! what the model last saw, an update note with the whole current context
//! joins the conversation at the step boundary where tx noticed it: on that
//! turn's user message, or on the tool result of the step that changed it
//! (D94, `tests/tla/prompt_context/PromptCache.tla` "outside" and "switch").

const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_context_encoding = @import("../../shared/model_context_encoding.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// Opens an update note. Tool output cannot open one: the request escapes
/// the tag there (`model_context_encoding.writeCarriedEscaped`).
pub const update_open_tag = "<" ++ model_context_encoding.context_update_tag ++ ">";
const update_close_tag = "</" ++ model_context_encoding.context_update_tag ++ ">";
const update_preface =
    "The runtime context changed during this session. These blocks replace the turn context and runtime notes in the instructions above, and any earlier update:\n";

pub const State = struct {
    /// Sent ahead of the history on every request of the turn; null until
    /// the first step captures it, when no retained turn saved one.
    frozen: ?[]const ChatMessage,
    /// The texts this turn captured, which every save of the turn records;
    /// null when an earlier turn's copy applies or there is nothing to save.
    captured: ?[][]u8 = null,
    /// The newest update note the conversation holds, or null when the model
    /// has seen only `frozen`.
    known_update: ?[]const u8,

    /// Restores the copy the newest retained turn saved, with the newest
    /// update after it. A compaction summary ends the search: the turns before
    /// it are not sent. `checkpoint` is this turn's own earlier attempt, when
    /// it is being recovered. Without a saved copy, the first `refresh`
    /// captures one. Everything the result holds is allocated in `arena`.
    pub fn init(
        arena: Allocator,
        history: []const types.HistoryTurn,
        checkpoint: ?types.ExecutionMemory,
    ) Allocator.Error!State {
        var known_update: ?[]const u8 = null;
        if (checkpoint) |execution| {
            known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                // This turn captured it before it was interrupted, so its
                // saves keep it.
                const captured = try types.dupeRuntimeContext(arena, texts);
                return .{ .frozen = try messagesFrom(arena, captured), .captured = captured, .known_update = known_update };
            }
        }
        var index = history.len;
        while (index > 0) {
            index -= 1;
            const execution = switch (history[index]) {
                // A provider's compaction block keeps the copy the turns after
                // it were sent with, so nothing before them changes; tx's own
                // summary keeps the new copy the turn that wrote it started,
                // or none, and then the next turn starts one.
                .compacted_summary => |entry| {
                    const saved = try compactor.savedRuntimeContext(arena, entry.summary);
                    if (saved.len == 0) break;
                    return .{ .frozen = try messagesFrom(arena, saved), .known_update = known_update };
                },
                .assistant => |entry| entry.execution,
                .interrupted => |entry| entry.execution,
            };
            if (known_update == null) known_update = newestUpdate(execution);
            if (execution.runtime_context) |texts| {
                return .{ .frozen = try messagesFrom(arena, texts), .known_update = known_update };
            }
        }
        return .{ .frozen = null, .known_update = known_update };
    }

    /// The runtime context to send ahead of the history. Valid after the
    /// first `refresh`.
    pub fn messages(self: State) []const ChatMessage {
        return self.frozen orelse &.{};
    }

    /// Captures `current` on the turn's first step when no retained turn
    /// saved a copy, then compares it with what the model last saw. Returns
    /// the update note to add at this boundary, allocated in `arena` for the
    /// rest of the turn, or null when the model already has the current
    /// context. The comparison uses `scratch`.
    pub fn refresh(self: *State, arena: Allocator, scratch: Allocator, current: []const ChatMessage) Allocator.Error!?[]const u8 {
        if (self.frozen == null) {
            const texts = try scratch.alloc([]const u8, current.len);
            defer scratch.free(texts);
            for (current, texts) |message, *text| text.* = message.content orelse "";
            const captured = try types.dupeRuntimeContext(arena, texts);
            self.frozen = try messagesFrom(arena, captured);
            if (captured.len > 0) self.captured = captured;
        }
        if (self.known_update) |known| {
            if (try matchesUpdate(scratch, current, known)) return null;
        } else if (sameTexts(current, self.frozen.?)) {
            return null;
        }
        const note = try renderUpdate(arena, current);
        self.known_update = note;
        return note;
    }

    /// Sends what later turns will send after tx's own summary, written in
    /// this turn: the copy `init` finds after it, which is a kept turn's own
    /// copy when one holds it, or else the current runtime context the
    /// summary saved (D94, `compactor.Request.summary_runtime_context`). The
    /// turn's own record does not change, so nothing it already saved is
    /// written again. An update the cut removed no longer counts as seen; one
    /// kept after the summary, in a kept turn or in `kept`, the running
    /// turn's messages after the cut, still does. A provider's block keeps
    /// the copy it was sent with, a turn that captured its own copy keeps it,
    /// and a summary that saved none changes nothing. `history` is the
    /// history after the summary, the summary first. Returns null when the
    /// copy stays; otherwise the update note to add at this boundary, as
    /// `refresh` returns it.
    pub fn restartAfterSummary(
        self: *State,
        arena: Allocator,
        scratch: Allocator,
        history: []const types.HistoryTurn,
        kept: []const ChatMessage,
        current: []const ChatMessage,
    ) Allocator.Error!?Restart {
        if (self.captured != null) return null;
        if (history.len == 0) return null;
        const summary = switch (history[0]) {
            .compacted_summary => |entry| entry.summary,
            .assistant, .interrupted => return null,
        };
        if (try compactor.providerBlock(arena, summary)) |block| {
            if (block.runtime_context.len > 0) return null;
        }
        var next = try State.init(arena, history, null);
        if (next.frozen == null) return null;
        if (newestUpdateIn(kept)) |note| next.known_update = note;
        self.* = next;
        return .{ .update = try self.refresh(arena, scratch, current) };
    }
};

const Restart = struct {
    /// The update note to add at the boundary, or null.
    update: ?[]const u8,
};

/// The update note for `current`: every runtime context message, in order.
/// Caller owns the result.
pub fn renderUpdate(alloc: Allocator, current: []const ChatMessage) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    renderUpdateTo(&out.writer, current) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn renderUpdateTo(writer: *std.Io.Writer, current: []const ChatMessage) std.Io.Writer.Error!void {
    try writer.writeAll(update_open_tag ++ "\n" ++ update_preface);
    for (current) |message| {
        try writer.writeByte('\n');
        try writer.writeAll(message.content orelse "");
        try writer.writeByte('\n');
    }
    try writer.writeAll(update_close_tag);
}

fn matchesUpdate(scratch: Allocator, current: []const ChatMessage, known: []const u8) Allocator.Error!bool {
    const rendered = try renderUpdate(scratch, current);
    defer scratch.free(rendered);
    return std.mem.eql(u8, rendered, known);
}

fn sameTexts(current: []const ChatMessage, frozen: []const ChatMessage) bool {
    if (current.len != frozen.len) return false;
    for (current, frozen) |a, b| {
        if (!std.mem.eql(u8, a.content orelse "", b.content orelse "")) return false;
    }
    return true;
}

fn newestUpdate(execution: types.ExecutionMemory) ?[]const u8 {
    var index = execution.context_notes.len;
    while (index > 0) {
        index -= 1;
        const text = execution.context_notes[index].text;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

/// The newest update note among `messages`, the running turn's messages a
/// compaction kept.
fn newestUpdateIn(messages: []const ChatMessage) ?[]const u8 {
    var index = messages.len;
    while (index > 0) {
        index -= 1;
        if (!messages[index].context_note) continue;
        const text = messages[index].content orelse continue;
        if (std.mem.startsWith(u8, text, update_open_tag)) return text;
    }
    return null;
}

fn messagesFrom(arena: Allocator, texts: []const []const u8) Allocator.Error![]ChatMessage {
    const messages = try arena.alloc(ChatMessage, texts.len);
    for (texts, messages) |text, *message| message.* = .{ .role = .system, .content = text };
    return messages;
}
