const std = @import("std");
const durable_model = @import("../../shared/durable_model.zig");
const types = @import("../../shared/types.zig");
const checkpoint_codec = @import("checkpoint.zig");
const session_codec = @import("../../session/session_codec.zig");
const runtime_prompt_context = @import("prompt_context.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const toolbox = @import("../../tooling/toolbox.zig");
const compactor = @import("../../compactor/compactor.zig");

const Allocator = std.mem.Allocator;

/// A rendered toolbox menu, heap-allocated on first use so `Agent`,
/// `SessionRuntime`, `ChildAgent`, and `App` do not embed 33 KiB inline.
/// Owned by `ToolboxMenu` and freed with the agent's allocator (`clear` / `Agent.deinit`).
pub const ToolboxMenu = struct {
    bytes: ?[]u8 = null,
    /// `toolbox.entriesHash` of what the menu lists, and of what the
    /// conversation was last told the toolbox holds.
    entries_hash: u64 = 0,
    noted_hash: u64 = 0,

    pub fn clear(self: *ToolboxMenu, alloc: Allocator) void {
        if (self.bytes) |buf| alloc.free(buf);
        self.* = .{};
    }

    pub fn get(self: *const ToolboxMenu) ?[]const u8 {
        return self.bytes;
    }

    /// Keeps `lead` and then `menu`, which `toolbox.renderBounded` keeps
    /// within the buffer, rendered from entries whose hash is `entries_hash`.
    /// A lead past `toolbox.max_lead_bytes` is left out.
    pub fn keep(self: *ToolboxMenu, alloc: Allocator, lead: []const u8, menu: []const u8, entries_hash: u64) Allocator.Error!void {
        std.debug.assert(menu.len <= toolbox.max_menu_bytes);
        const kept_lead = if (lead.len <= toolbox.max_lead_bytes) lead else "";
        const buf = try alloc.alloc(u8, kept_lead.len + menu.len);
        @memcpy(buf[0..kept_lead.len], kept_lead);
        @memcpy(buf[kept_lead.len..][0..menu.len], menu);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    /// Keeps `text`, a lead and a menu as `get` returned them, listing
    /// entries whose hash is `entries_hash`. Text larger than any menu fx
    /// renders, which only a damaged session holds, is left out and the menu
    /// stays unset.
    fn keepSaved(self: *ToolboxMenu, alloc: Allocator, text: []const u8, entries_hash: u64) Allocator.Error!void {
        if (text.len > toolbox.max_lead_bytes + toolbox.max_menu_bytes) {
            debug_trace.logf("toolbox", "saved menu dropped bytes={d}: larger than any menu; the next request renders one", .{text.len});
            self.clear(alloc);
            return;
        }
        const buf = try alloc.dupe(u8, text);
        if (self.bytes) |old| alloc.free(old);
        self.bytes = buf;
        self.entries_hash = entries_hash;
        self.noted_hash = entries_hash;
    }

    /// Applies what one saved turn recorded, with `compactions` compactions
    /// in the history before it (D103).
    fn restoreTurn(self: *ToolboxMenu, alloc: Allocator, execution: types.ExecutionMemory, compactions: usize) Allocator.Error!void {
        if (self.bytes == null) if (execution.toolbox_menu) |menu| try self.keepSaved(alloc, menu.text, menu.entries_hash);
        const noted = execution.toolbox_noted orelse return;
        // A note added before the newest compaction went with its summary.
        if (self.bytes != null and noted.compaction_count >= compactions) self.noted_hash = noted.entries_hash;
    }
};

/// The compaction count of the newest summary in `history` that stands for
/// the turns before it, or 0 when there is none. A toolbox change note
/// records it, so a resume knows a later summary replaced the note (D103).
pub fn compactionCount(history: []const types.HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| switch (turn) {
        .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
            count = entry.compaction_count;
        },
        .assistant, .interrupted => {},
    };
    return count;
}

/// The provider-neutral state for one conversation. Product session metadata,
/// persistence, permissions, credentials, and host effects live outside it.
pub const Agent = struct {
    history: std.ArrayList(types.HistoryTurn) = .empty,
    turn_usage: types.Usage = .{},
    fresh: bool = true,
    /// Last exact provider input-token usage paired with the measured request
    /// it came from. Carried across turns so the first request of a new turn
    /// calibrates from real usage instead of the raw serialization estimate.
    /// Plain value state: no allocation, no deinit work.
    request_token_calibration: ?RequestTokenCalibrationState = null,
    /// Estimated tokens of the last request's instructions and tool
    /// definitions, which compaction cannot shrink. Manual compaction sizes
    /// its result with it.
    request_fixed_tokens: ?usize = null,
    /// A request size limit learned from a provider rejection, kept for later
    /// requests to the same model in this conversation. Plain value state.
    request_byte_limit: ?RequestByteLimitState = null,
    /// `/compact` asked for a compaction the provider writes: the next
    /// request compacts first, as if it were due. Set and read it through
    /// `requestCompaction` and `compactionRequestedFor`. Plain value state.
    requested_compaction: ?RequestedCompaction = null,
    /// The toolbox menu this conversation sent first. Later requests send the
    /// same bytes until the conversation is cleared, compactions included,
    /// whatever the skills and MCP servers do meanwhile
    /// (`tests/tla/toolbox/Toolbox.tla` MenuFixed). Owned by the agent, freed
    /// with its allocator in `clearHistory`, `restoreHistory`, and `deinit`,
    /// and kept across `dropHistory`.
    toolbox_menu: ToolboxMenu = .{},

    pub fn deinit(self: *Agent, alloc: Allocator) void {
        self.clearHistory(alloc);
        self.history.deinit(alloc);
        self.* = undefined;
    }

    pub fn startTurn(self: *Agent) void {
        self.fresh = false;
        self.turn_usage = .{};
    }

    /// The history and usage as checkpoint bytes, recording `meta` about the
    /// agent that saves them. Caller owns the bytes.
    pub fn checkpoint(self: *const Agent, alloc: Allocator, meta: checkpoint_codec.Meta) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encode(alloc, self.history.items, self.turn_usage, meta);
    }

    /// Like `checkpoint`, but names the images a libfx host's store holds
    /// instead of holding their bytes.
    pub fn checkpointNamingImages(
        self: *const Agent,
        alloc: Allocator,
        meta: checkpoint_codec.Meta,
        stored: *const session_codec.StoredImages,
    ) checkpoint_codec.Error![]u8 {
        return checkpoint_codec.encodeNamingImages(alloc, self.history.items, self.turn_usage, meta, stored);
    }

    /// Restores `bytes` into this fresh agent. Returns what the checkpoint
    /// recorded about the agent that saved it, owned by `alloc`
    /// (`Meta.free`).
    pub fn restoreCheckpoint(
        self: *Agent,
        alloc: Allocator,
        bytes: []const u8,
    ) (checkpoint_codec.Error || error{AgentNotFresh})!checkpoint_codec.Meta {
        if (!self.fresh or self.history.items.len != 0) {
            return error.AgentNotFresh;
        }
        var decoded = try checkpoint_codec.decode(alloc, bytes);
        defer decoded.deinit(alloc);
        var previous = self.history;
        self.history = .fromOwnedSlice(decoded.history);
        decoded.history = &.{};
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        self.turn_usage = decoded.usage;
        self.fresh = false;
        const meta = decoded.meta;
        decoded.meta = .{};
        return meta;
    }

    pub fn observeUsage(self: *Agent, usage: types.Usage) void {
        self.turn_usage.add(usage);
    }

    pub fn appendHistoryEntry(
        self: *Agent,
        alloc: Allocator,
        turn: types.HistoryTurn,
    ) Allocator.Error!void {
        const copy = try types.dupeHistoryTurn(alloc, turn);
        errdefer types.freeHistoryTurn(alloc, copy);
        try self.history.append(alloc, copy);
        self.fresh = false;
    }

    /// A `/compact` on `model` now waits for the next message, in place of
    /// any that waited before.
    pub fn requestCompaction(self: *Agent, model: []const u8) void {
        var requested: RequestedCompaction = .{};
        if (model.len <= max_request_calibration_model_bytes) {
            @memcpy(requested.model[0..model.len], model);
            requested.model_len = model.len;
        }
        self.requested_compaction = requested;
    }

    /// Whether a `/compact` on `model` waits for the next message. A model id
    /// too long to keep never matches, so its `/compact` is never a repeat.
    pub fn compactionRequestedFor(self: *const Agent, model: []const u8) bool {
        const requested = self.requested_compaction orelse return false;
        return requested.model_len > 0 and std.mem.eql(u8, requested.modelSlice(), model);
    }

    /// Drops the `/compact` that waits for the next message. True when one waited.
    pub fn cancelRequestedCompaction(self: *Agent) bool {
        if (self.requested_compaction == null) return false;
        debug_trace.logf("agent", "dropping the requested compaction: the person cancelled it", .{});
        self.requested_compaction = null;
        return true;
    }

    pub fn clearHistory(self: *Agent, alloc: Allocator) void {
        self.dropHistory(alloc);
        // A new conversation lists what the toolbox holds now.
        self.toolbox_menu.clear(alloc);
        if (self.requested_compaction != null) debug_trace.logf("agent", "dropping the requested compaction: the conversation was cleared", .{});
        self.requested_compaction = null;
        // The new conversation's instructions and tools can differ, so its
        // first request measures its own fixed part.
        self.request_fixed_tokens = null;
    }

    /// Frees every saved turn so a compaction can put its checkpoint in their
    /// place. The conversation goes on, so it keeps its toolbox menu: later
    /// requests send the bytes the first one did, and the request a turn
    /// built before compacting still points at them
    /// (`tests/tla/toolbox/Toolbox.tla` MenuFixed).
    pub fn dropHistory(self: *Agent, alloc: Allocator) void {
        for (self.history.items) |turn| types.freeHistoryTurn(alloc, turn);
        self.history.clearRetainingCapacity();
        // Cleared history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        // The notes that told the conversation of toolbox changes may have
        // gone with the turns, so the next request notes any difference
        // from the menu again (`Toolbox.tla` Informed).
        self.toolbox_menu.noted_hash = self.toolbox_menu.entries_hash;
    }

    /// Restores the toolbox menu `history` saved when this conversation has
    /// none in memory, as after a resume: oldest to newest, a checkpoint sets
    /// the menu it kept, or none, and the notes before it went with its
    /// summary, as `dropHistory` has it; a turn that kept a menu sets it when
    /// none is set; and a turn's change note sets what the conversation was
    /// told, unless a compaction came after it (D103,
    /// `tests/tla/toolbox/Toolbox.tla` Resume). `attempt` is this turn's own
    /// earlier attempt, when it is being recovered. Checkpoints parse in
    /// `arena`.
    pub fn restoreToolboxMenu(
        self: *Agent,
        alloc: Allocator,
        arena: Allocator,
        history: []const types.HistoryTurn,
        attempt: ?types.ExecutionMemory,
    ) Allocator.Error!void {
        if (self.toolbox_menu.bytes != null) return;
        var compactions: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| {
                // An older summary that leaves the turns before it in place
                // changes nothing.
                if (!compactor.replacesPriorContext(entry.summary)) continue;
                self.toolbox_menu.clear(alloc);
                compactions = entry.compaction_count;
                const kept = (try compactor.toolboxMenu(arena, entry.summary)) orelse {
                    debug_trace.logf("toolbox", "checkpoint without a saved menu compaction={d}: the next request renders one unless a later turn saved one", .{entry.compaction_count});
                    continue;
                };
                try self.toolbox_menu.keepSaved(alloc, kept.text, kept.entries_hash);
            },
            .assistant => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
            .interrupted => |entry| try self.toolbox_menu.restoreTurn(alloc, entry.execution, compactions),
        };
        if (attempt) |execution| try self.toolbox_menu.restoreTurn(alloc, execution, compactions);
        if (self.toolbox_menu.bytes) |buf| debug_trace.logf("toolbox", "menu restored bytes={d} noted_changed={}", .{ buf.len, self.toolbox_menu.noted_hash != self.toolbox_menu.entries_hash });
    }

    /// The menu a compaction of `history` keeps with its summary (D103): this
    /// conversation's, restored first when this process has sent none. None
    /// in a build without the toolbox tool. Borrows the agent's bytes.
    pub fn compactionToolboxMenu(self: *Agent, alloc: Allocator, arena: Allocator, history: []const types.HistoryTurn) Allocator.Error!?compactor.ToolboxMenu {
        if (comptime !toolbox.built) return null;
        try self.restoreToolboxMenu(alloc, arena, history, null);
        const text = self.toolbox_menu.get() orelse return null;
        return .{ .text = text, .entries_hash = self.toolbox_menu.entries_hash };
    }

    /// Returns the learned request size limit for `model`, if any.
    pub fn requestByteLimit(self: *const Agent, model: []const u8) ?usize {
        const state = self.request_byte_limit orelse return null;
        if (!std.mem.eql(u8, state.modelSlice(), model)) return null;
        return state.bytes;
    }

    /// Lowers the learned limit for `model` to `bytes`. A limit learned for
    /// another model is replaced, and an unmatchable model id is ignored.
    pub fn lowerRequestByteLimit(self: *Agent, model: []const u8, bytes: usize) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            debug_trace.logf("agent", "request size limit not learned: unmatchable model id len={d}", .{model.len});
            return;
        }
        const limit = if (self.requestByteLimit(model)) |current| @min(current, bytes) else bytes;
        var state = RequestByteLimitState{ .model_len = model.len, .bytes = limit };
        @memcpy(state.model[0..model.len], model);
        self.request_byte_limit = state;
    }

    /// Records the calibration for later turns. An empty or oversized model
    /// id clears instead of storing a value that could never be matched.
    pub fn storeRequestTokenCalibration(
        self: *Agent,
        model: []const u8,
        cost: runtime_prompt_context.RequestTokenCalibration,
    ) void {
        if (model.len == 0 or model.len > max_request_calibration_model_bytes) {
            if (self.request_token_calibration != null)
                debug_trace.logf("agent", "dropping request token calibration: unmatchable model id len={d}", .{model.len});
            self.request_token_calibration = null;
            return;
        }
        var state = RequestTokenCalibrationState{ .model_len = model.len, .cost = cost };
        @memcpy(state.model[0..model.len], model);
        self.request_token_calibration = state;
    }

    /// Restores the calibration a resumed conversation saved, when this
    /// process has none in memory. Walks `history` oldest to newest: a turn
    /// request for `model` that reported its input tokens sets it, and a
    /// compaction clears it, as the request loop does when it installs one.
    /// A request made before that compaction sets nothing, even in a turn
    /// the compaction kept or in the turn it ran in.
    pub fn restoreRequestTokenCalibration(
        self: *Agent,
        history: []const types.HistoryTurn,
        model: []const u8,
    ) void {
        if (self.request_token_calibration != null) return;
        var compactions: usize = 0;
        // Turns the newest summary kept from before it, still to pass.
        var kept_left: usize = 0;
        for (history) |turn| switch (turn) {
            .compacted_summary => |entry| if (compactor.replacesPriorContext(entry.summary)) {
                self.request_token_calibration = null;
                compactions = entry.compaction_count;
                kept_left = entry.kept_turns;
            },
            .assistant => |entry| self.restoreCalibrationFromCalls(entry.execution.model_calls, model, nextCallPlace(compactions, &kept_left)),
            .interrupted => |entry| self.restoreCalibrationFromCalls(entry.execution.model_calls, model, nextCallPlace(compactions, &kept_left)),
        };
    }

    /// Where a saved turn's calls stand against the newest compaction.
    const CallPlace = struct {
        compactions: usize,
        /// The newest summary kept the turn, so its calls measured the
        /// conversation the summary replaced.
        kept: bool,
    };

    fn nextCallPlace(compactions: usize, kept_left: *usize) CallPlace {
        const kept = kept_left.* > 0;
        if (kept) kept_left.* -= 1;
        return .{ .compactions = compactions, .kept = kept };
    }

    /// Whether a saved estimate measured the conversation after the newest
    /// compaction. Its count says so exactly. One an older fx saved has no
    /// count, so its turn decides: a turn the summary kept was measured
    /// before it, and a compaction earlier in the same turn clears what came
    /// before it (`restoreCalibrationFromCalls`).
    fn measuredAfterNewestCompaction(estimate: types.RequestEstimate, place: CallPlace) bool {
        if (estimate.compaction_count) |count| return count == place.compactions;
        return !place.kept;
    }

    fn restoreCalibrationFromCalls(self: *Agent, calls: []const types.ModelCallRecord, model: []const u8, place: CallPlace) void {
        for (calls) |call| {
            if (call.purpose == .compaction) {
                if (call.outcome == .completed) self.request_token_calibration = null;
                continue;
            }
            if (!liveStoresCalibration(call, model)) continue;
            const exact_input_tokens = call.input_tokens orelse continue;
            const estimate = call.request_estimate orelse continue;
            if (!measuredAfterNewestCompaction(estimate, place)) continue;
            const request = runtime_prompt_context.costOfEstimate(estimate) orelse continue;
            self.storeRequestTokenCalibration(model, .{
                .request = request,
                .exact_input_tokens = std.math.cast(usize, exact_input_tokens) orelse continue,
            });
        }
    }

    /// Whether the live path stores a calibration after this call settled: a
    /// turn request for `model` that completed with usage. The finish reason
    /// gives the rest. No reason means the reply was interrupted, and a
    /// provider error or content filter fails the request; the live path
    /// stores neither. A reply with tool calls that the provider did not run
    /// is stored live as well, so the missing tool-call count does not matter.
    fn liveStoresCalibration(call: types.ModelCallRecord, model: []const u8) bool {
        if (call.purpose != .turn or call.outcome != .completed) return false;
        if (!std.mem.eql(u8, call.model, model)) return false;
        if (call.input_tokens == null or call.request_estimate == null) return false;
        const reason = std.meta.stringToEnum(types.ProviderFinishReason, call.finish orelse return false) orelse return false;
        return switch (reason) {
            .stop, .tool_calls, .other, .length => true,
            .content_filter, .provider_error => false,
        };
    }

    pub fn snapshotHistory(
        self: *const Agent,
        alloc: Allocator,
    ) Allocator.Error![]types.HistoryTurn {
        const copy = try alloc.alloc(types.HistoryTurn, self.history.items.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |turn| types.freeHistoryTurn(alloc, turn);
            alloc.free(copy);
        }
        for (self.history.items, 0..) |turn, index| {
            copy[index] = try types.dupeHistoryTurn(alloc, turn);
            copied += 1;
        }
        return copy;
    }

    pub fn restoreHistory(
        self: *Agent,
        alloc: Allocator,
        history: []const types.HistoryTurn,
    ) Allocator.Error!void {
        var replacement: std.ArrayList(types.HistoryTurn) = .empty;
        errdefer {
            for (replacement.items) |turn| types.freeHistoryTurn(alloc, turn);
            replacement.deinit(alloc);
        }
        try replacement.ensureTotalCapacity(alloc, history.len);
        for (history) |turn| {
            replacement.appendAssumeCapacity(try types.dupeHistoryTurn(alloc, turn));
        }

        var previous = self.history;
        self.history = replacement;
        for (previous.items) |turn| types.freeHistoryTurn(alloc, turn);
        previous.deinit(alloc);
        // Replaced history no longer resembles the calibrated request.
        self.request_token_calibration = null;
        self.request_byte_limit = null;
        // The replaced conversation's last request measured this; the next
        // request of `history` measures its own.
        self.request_fixed_tokens = null;
        // A `/compact` asked for the replaced conversation, not this one.
        if (self.requested_compaction != null) debug_trace.logf("agent", "dropping the requested compaction: the history was replaced turns={d}", .{history.len});
        self.requested_compaction = null;
        // The menu belonged to the history replaced here; the next request
        // restores the one `history` saved, or renders one
        // (`tests/tla/toolbox/Toolbox.tla` Resume).
        self.toolbox_menu.clear(alloc);
        self.fresh = false;
    }
};

/// A `/compact` that waits for the next message, and the model it was typed on.
pub const RequestedCompaction = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    /// 0 when the model id was too long to keep.
    model_len: usize = 0,

    pub fn modelSlice(self: *const RequestedCompaction) []const u8 {
        return self.model[0..self.model_len];
    }
};

pub const RequestByteLimitState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    bytes: usize = 0,

    pub fn modelSlice(self: *const RequestByteLimitState) []const u8 {
        return self.model[0..self.model_len];
    }
};

const max_request_calibration_model_bytes: usize = durable_model.max_bytes;

pub const RequestTokenCalibrationState = struct {
    model: [max_request_calibration_model_bytes]u8 = undefined,
    model_len: usize = 0,
    cost: runtime_prompt_context.RequestTokenCalibration = .{
        .request = .{ .serialized_bytes = 0, .text_tokens = 0, .estimated_input_tokens = 0 },
        .exact_input_tokens = 0,
    },

    pub fn modelSlice(self: *const RequestTokenCalibrationState) []const u8 {
        return self.model[0..self.model_len];
    }
};
