const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const collections = @import("../core/shared/collections.zig");
const types = @import("../core/shared/types.zig");
const json_comparison = @import("../core/shared/json_comparison.zig");
const tool_args = @import("../core/tooling/tool_args.zig");
const json_depth = @import("../core/shared/json_depth.zig");

const max_id_bytes = 64;

/// Request-local wire IDs. Source IDs remain borrowed and unchanged; generated
/// IDs are owned until deinit. Portable requests allocate nothing.
pub const Projection = struct {
    const Entry = struct { wire: []const u8, protected: bool };

    ids: collections.StringArrayMap(Entry) = .empty,
    owned: std.ArrayList([]u8) = .empty,

    pub fn init(alloc: std.mem.Allocator, messages: []const types.ChatMessage) !Projection {
        var needed = false;
        var opaque_history = false;
        for (messages) |message| {
            if (message.role == .tool) {
                const id = message.tool_call_id orelse return error.InvalidToolCallId;
                if (id.len == 0) return error.InvalidToolCallId;
                needed = needed or !portable(id);
            }
            if (message.role != .assistant) continue;
            opaque_history = opaque_history or message.provider_replay != null;
            for (message.tool_calls) |call| {
                if (call.id.len == 0) return error.InvalidToolCallId;
                if (portable(call.id)) continue;
                needed = true;
            }
        }
        if (!needed) return .{};

        var self: Projection = .{};
        errdefer self.deinit(alloc);
        for (messages) |message| {
            if (message.role == .assistant) {
                for (message.tool_calls) |call| {
                    const entry = try self.ids.getOrPut(alloc, call.id);
                    const protected = call.provenance == .provider_executed or message.provider_replay != null;
                    if (!entry.found_existing) entry.value_ptr.* = .{ .wire = call.id, .protected = false };
                    entry.value_ptr.protected = entry.value_ptr.protected or protected;
                }
            }
            if (message.role == .tool) {
                const id = message.tool_call_id.?;
                const entry = try self.ids.getOrPut(alloc, id);
                if (!entry.found_existing) entry.value_ptr.* = .{ .wire = id, .protected = false };
            }
        }
        for (messages) |message| {
            if (message.role != .assistant) continue;
            for (message.tool_calls) |call| {
                if (portable(self.resolve(call.id))) continue;
                if (call.provenance == .provider_executed or message.provider_replay != null) continue;
                if (self.ids.get(call.id).?.protected) return error.ProtectedToolCallId;
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(call.id, &digest, .{});
                const hex = std.fmt.bytesToHex(digest[0..20].*, .lower);
                const attempts = try std.math.add(usize, self.ids.count(), 1);
                for (0..attempts) |attempt| {
                    var buffer: [max_id_bytes]u8 = undefined;
                    const candidate = try fmt_rt.bufPrint(&buffer, "tx_{s}_{d}", .{ &hex, attempt });
                    if (self.ids.contains(candidate)) {
                        // Opaque state may refer to an alias from an earlier request.
                        if (opaque_history) return error.ProtectedToolCallId;
                        continue;
                    }
                    const alias = try alloc.dupe(u8, candidate);
                    errdefer alloc.free(alias);
                    try self.ids.ensureUnusedCapacity(alloc, 1);
                    try self.owned.ensureUnusedCapacity(alloc, 1);
                    self.ids.putAssumeCapacity(alias, .{ .wire = alias, .protected = false });
                    self.ids.getPtr(call.id).?.wire = alias;
                    self.owned.appendAssumeCapacity(alias);
                    break;
                } else return error.ToolCallIdMappingExhausted;
            }
        }
        for (messages) |message| {
            if (message.role == .tool) {
                const entry = self.ids.get(message.tool_call_id.?).?;
                if (!entry.protected and !portable(entry.wire)) return error.InvalidToolCallId;
            }
        }
        return self;
    }

    pub fn deinit(self: *Projection, alloc: std.mem.Allocator) void {
        self.ids.deinit(alloc);
        for (self.owned.items) |id| alloc.free(id);
        self.owned.deinit(alloc);
    }

    /// The result borrows either source or this projection's storage.
    pub fn resolve(self: *const Projection, source: []const u8) []const u8 {
        return if (self.ids.get(source)) |entry| entry.wire else source;
    }
};

fn portable(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

/// What a reply's calls answer: the messages its request sent, and this
/// turn's messages so far, which compaction may have taken out of them.
/// Both are borrowed.
pub const Conversation = struct {
    messages: []const types.ChatMessage = &.{},
    current_turn_messages: []const types.ChatMessage = &.{},
};

const tx_id_prefix = "tx_call_";

/// Gives each call of one reply the id it keeps in tx. A call keeps the
/// provider's id when tx can store it and no call in the conversation, or
/// earlier in this reply, has it, or when it is a call from an earlier reply
/// sent again (`sameCallAgain`); any other call gets a new `tx_call_<n>`.
/// It borrows the conversation's messages until deinit, and owns every id it
/// returns until then.
pub const ReplyIds = struct {
    arena: std.heap.ArenaAllocator,
    taken: collections.StringArrayMap(void) = .empty,
    /// The conversation's calls, borrowed, for telling a call sent again.
    earlier_calls: std.ArrayList(types.ToolCall) = .empty,
    /// The ids this reply's calls kept as calls sent again.
    sent_again: collections.StringArrayMap(void) = .empty,
    next_number: usize = 1,

    /// Fails with `InvalidToolCallId` where the request builders' projection
    /// does, which no request that was sent can do.
    pub fn init(gpa: std.mem.Allocator, conversation: Conversation) error{ OutOfMemory, InvalidToolCallId }!ReplyIds {
        var self: ReplyIds = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        const alloc = self.arena.allocator();
        for (conversation.messages) |message| try self.takeIdsOf(message);
        for (conversation.current_turn_messages) |message| try self.takeIdsOf(message);
        // The request sends these aliases in place of non-portable ids.
        const projection = Projection.init(alloc, conversation.messages) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidToolCallId,
        };
        for (projection.owned.items) |alias| try self.taken.put(alloc, alias, {});
        return self;
    }

    pub fn deinit(self: *ReplyIds) void {
        self.arena.deinit();
    }

    /// The id of a call that tx runs. `source` is the id the provider sent,
    /// or null when it sent none.
    pub fn assign(self: *ReplyIds, source: ?[]const u8) std.mem.Allocator.Error![]const u8 {
        if (source) |id| {
            if (usable(id) and !self.taken.contains(id)) return self.take(id);
        }
        return self.newId();
    }

    /// Whether a call the provider sent with id `source` is a call from an
    /// earlier reply sent again: the same id, the same tool, and the same
    /// arguments (`sameArguments`). Such a call keeps its id, so work keyed
    /// by it, such as a subagent message, is not done twice; only one call
    /// per reply may.
    pub fn sameCallAgain(self: *ReplyIds, source: ?[]const u8, name: []const u8, arguments_json: []const u8) std.mem.Allocator.Error!bool {
        const id = source orelse return false;
        if (!usable(id) or self.sent_again.contains(id)) return false;
        const alloc = self.arena.allocator();
        for (self.earlier_calls.items) |call| {
            if (!std.mem.eql(u8, call.id, id) or !std.mem.eql(u8, call.name, name)) continue;
            if (!try sameArguments(alloc, call.arguments_json, arguments_json)) continue;
            try self.sent_again.put(alloc, try alloc.dupe(u8, id), {});
            return true;
        }
        return false;
    }

    /// Takes the id of a call the provider ran: its result comes back under
    /// that id, so it keeps it, and no later call may take it.
    pub fn keep(self: *ReplyIds, id: []const u8) std.mem.Allocator.Error!void {
        if (!usable(id) or self.taken.contains(id)) return;
        _ = try self.take(id);
    }

    fn takeIdsOf(self: *ReplyIds, message: types.ChatMessage) std.mem.Allocator.Error!void {
        const alloc = self.arena.allocator();
        switch (message.role) {
            .assistant => for (message.tool_calls) |call| {
                try self.taken.put(alloc, call.id, {});
                try self.earlier_calls.append(alloc, call);
            },
            .tool => if (message.tool_call_id) |id| try self.taken.put(alloc, id, {}),
            else => {},
        }
    }

    fn take(self: *ReplyIds, id: []const u8) std.mem.Allocator.Error![]const u8 {
        const alloc = self.arena.allocator();
        const owned = try alloc.dupe(u8, id);
        try self.taken.put(alloc, owned, {});
        return owned;
    }

    fn newId(self: *ReplyIds) std.mem.Allocator.Error![]const u8 {
        var buffer: [max_id_bytes]u8 = undefined;
        while (true) {
            // The buffer holds the prefix and the digits of any usize.
            const candidate = std.mem.print(&buffer, tx_id_prefix ++ "{d}", .{self.next_number}) catch unreachable;
            self.next_number += 1;
            if (!self.taken.contains(candidate)) return self.take(candidate);
        }
    }
};

/// Whether a stored call's arguments and a sent call's are the same: they
/// parse to the same JSON value (`json_comparison.serializedEqual`: any key
/// order and whitespace, equal escapes; text that is not JSON matches only
/// byte for byte), as sent or with an exact `{"request": ...}` wrapper taken
/// off, as tx takes it off before it stores some calls (`tool_args.unwrapRequest`).
fn sameArguments(arena: std.mem.Allocator, stored: []const u8, sent: []const u8) std.mem.Allocator.Error!bool {
    if (try json_comparison.serializedEqual(arena, stored, sent)) return true;
    const stored_request = try requestArguments(arena, stored);
    const sent_request = try requestArguments(arena, sent);
    if (stored_request == null and sent_request == null) return false;
    return json_comparison.serializedEqual(arena, stored_request orelse stored, sent_request orelse sent);
}

/// The arguments inside an exact `{"request": ...}` wrapper, as JSON, or
/// null when there is none or when the text nests past `json_depth.max_depth`,
/// which std.json.Stringify must never see. Allocated in `arena`.
fn requestArguments(arena: std.mem.Allocator, arguments_json: []const u8) std.mem.Allocator.Error!?[]const u8 {
    if (json_depth.exceeds(arguments_json)) return null;
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (parsed != .object or parsed.object.count() != 1 or parsed.object.get("request") == null) return null;
    const request = (try tool_args.unwrapRequest(arena, parsed.object)) orelse return null;
    return try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = request }, .{});
}

/// An id tx can store and admit as a call's own: the same rules
/// `types.authoritativeToolAdmission` checks.
fn usable(id: []const u8) bool {
    return types.ConversationIdentity.invalidReason(id) == null and
        !types.ConversationIdentity.isBlank(id);
}
