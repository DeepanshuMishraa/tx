//! The reasoning effort of a session's requests for a model that takes effort
//! changes as messages. Every request names the session's first effort: a
//! change of the request's own effort drops the whole prompt cache. A turn
//! that asks for another one sends an update right before its message, and
//! saves that decision, so every later request sends the turn the same way
//! (D106, `tests/tla/prompt_context/PromptCache.tla` "effort",
//! `tests/tla/compaction/ProviderCompaction.tla` RunsAsAsked).

const std = @import("std");
const types = @import("../../shared/types.zig");
const compactor = @import("../../compactor/compactor.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const session = @import("../../session/session.zig");

const Allocator = std.mem.Allocator;

/// The first effort a turn of `history` saved. A provider block's saved
/// anchor takes its place, since the turns before the block are gone from the
/// history. fx's own summary, or a block without an anchor, clears it: the
/// request after it starts a new prefix. Null when none applies, so the
/// current turn's effort is the anchor. Reads summaries into `arena`.
pub fn sessionAnchor(arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?types.ReasoningEffort {
    var anchor: ?types.ReasoningEffort = null;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => |entry| {
                anchor = try blockAnchor(arena, entry.summary);
                continue;
            },
            .assistant => |entry| entry.execution.turn_effort,
            .interrupted => |entry| entry.execution.turn_effort,
        };
        if (anchor == null) anchor = saved;
    }
    return anchor;
}

pub const Decision = struct {
    /// The effort every request names: the session's first.
    anchor: types.ReasoningEffort,
    /// The update right before the turn's message, or null for none.
    update: ?types.ReasoningEffort,
};

/// What a turn that asks for `asked` sends after `history`, for a model that
/// lists `listed`. The model runs at the request's own effort plus the
/// updates sent after the newest checkpoint: measured live, a provider's
/// block does not keep the effort the turns it replaced had set. Reads
/// summaries into `arena`.
pub fn decide(arena: Allocator, history: []const types.HistoryTurn, listed: []const types.ReasoningEffort, asked: types.ReasoningEffort) Allocator.Error!Decision {
    const anchor = (try sessionAnchor(arena, history)) orelse asked;
    const runs_at = lastUpdate(history, listed) orelse model_capabilities.requestEffort(listed, anchor);
    return .{ .anchor = anchor, .update = model_capabilities.effortUpdate(listed, runs_at, asked) };
}

/// The newest update a turn after the newest checkpoint saved, of those the
/// model lists: the request writer leaves out any other, and every request
/// leaves out a resume a later one replaced.
fn lastUpdate(history: []const types.HistoryTurn, listed: []const types.ReasoningEffort) ?types.ReasoningEffort {
    var update: ?types.ReasoningEffort = null;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => {
                update = null;
                continue;
            },
            .assistant => |entry| entry.execution.effort_update,
            .interrupted => |entry| entry.execution.effort_update,
        };
        if (saved) |value| if (model_capabilities.listsEffort(listed, value)) {
            update = value;
        };
    }
    return update;
}

/// What `history` saved for its requests to send: the anchor, when it names
/// an effort, and the number of saved updates after the newest checkpoint.
pub const SavedState = struct {
    anchor: ?types.ReasoningEffort,
    updates: usize,
};

/// Null when `history` saved neither an anchor nor an update. Reads summaries
/// into `arena`.
pub fn savedState(arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?SavedState {
    const anchor = try sessionAnchor(arena, history);
    const named = if (anchor != null and !anchor.?.isDefault()) anchor else null;
    var updates: usize = 0;
    for (history, 0..) |turn, index| {
        if (session.isSupersededResume(history, index)) continue;
        const saved = switch (turn) {
            .compacted_summary => {
                updates = 0;
                continue;
            },
            .assistant => |entry| entry.execution.effort_update,
            .interrupted => |entry| entry.execution.effort_update,
        };
        if (saved != null) updates += 1;
    }
    if (named == null and updates == 0) return null;
    return .{ .anchor = named, .updates = updates };
}

fn blockAnchor(arena: Allocator, summary: []const u8) Allocator.Error!?types.ReasoningEffort {
    const block = (try compactor.providerBlock(arena, summary)) orelse return null;
    const label = block.reasoning_anchor orelse return null;
    return types.ReasoningEffort.parse(label);
}
