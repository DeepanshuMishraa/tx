//! Commands and subscriptions for a T3 thread. Thread and command IDs belong to
//! T3. The caller keeps the command ID until delivery is known.
const std = @import("std");
const protocol = @import("rpc.zig");

const Value = std.json.Value;
const reply_timeout: std.Io.Duration = .fromSeconds(30);

pub const ModelSelection = struct {
    instanceId: []const u8,
    model: []const u8,
    options: []const Option = &.{},

    pub const Option = struct { id: []const u8, value: Value };
};

/// How a message joins the thread's work. T3 ignores the requested dispatch
/// mode whenever `deliveryIntent` is present (`resolveDeliveryIntent` on the
/// server), so a queued message must omit it or the server steers it into the
/// active run on providers that support steering.
pub const DispatchMode = enum {
    start,
    queue,
    steer,

    fn wireMode(self: DispatchMode) []const u8 {
        return if (self == .queue) "queue_after_active" else "start_immediately";
    }

    fn deliveryIntent(self: DispatchMode) ?[]const u8 {
        return switch (self) {
            .start => "auto",
            .steer => "steer",
            .queue => null,
        };
    }

    fn explicitQueue(self: DispatchMode) ?bool {
        return if (self == .queue) true else null;
    }
};

/// The decisions T3 accepts for an approval request.
pub const ApprovalDecision = enum {
    accept,
    acceptForSession,
    acceptAlways,
    decline,
    cancel,
};

pub const RuntimeMode = enum {
    @"approval-required",
    @"auto-accept-edits",
    auto,
    @"full-access",

    pub fn parse(text: []const u8) ?RuntimeMode {
        return std.meta.stringToEnum(RuntimeMode, text);
    }
};

pub const InteractionMode = enum {
    default,
    plan,

    pub fn parse(text: []const u8) ?InteractionMode {
        return std.meta.stringToEnum(InteractionMode, text);
    }
};

/// An image for `assets.persistChatAttachments`. `dataUrl` holds the bytes.
pub const ImageUpload = struct {
    type: []const u8 = "image",
    name: []const u8,
    mimeType: []const u8,
    sizeBytes: u64,
    dataUrl: []const u8,
};

pub const Session = struct {
    client: *std.http.Client,
    endpoint: protocol.Endpoint,
    thread_id: []const u8,

    pub fn create(self: Session, arena: std.mem.Allocator, command_id: []const u8, project_id: []const u8, title: []const u8, model: ModelSelection, runtime_mode: RuntimeMode) !Value {
        return self.dispatch(arena, .{
            .type = "thread.create",
            .commandId = command_id,
            .createdBy = "user",
            .creationSource = "web",
            .threadId = self.thread_id,
            .projectId = project_id,
            .title = title,
            .modelSelection = model,
            .runtimeMode = @tagName(runtime_mode),
            .interactionMode = "default",
            .branch = null,
            .worktreePath = null,
        });
    }

    pub fn subscribe(self: Session, after_sequence: ?u64) !protocol.Exchange {
        if (after_sequence) |sequence| {
            return protocol.Exchange.open(self.client, self.endpoint, .thread_updates, .{
                .threadId = self.thread_id,
                .afterSequence = sequence,
                .requestCompletionMarker = true,
                .acceptBoundedSnapshot = true,
            });
        }
        return protocol.Exchange.open(self.client, self.endpoint, .thread_updates, .{
            .threadId = self.thread_id,
            .requestCompletionMarker = true,
            .acceptBoundedSnapshot = true,
        });
    }

    pub fn projection(self: Session, arena: std.mem.Allocator) !Value {
        return call(self.client, self.endpoint, arena, .thread, .{ .threadId = self.thread_id });
    }

    pub fn send(self: Session, arena: std.mem.Allocator, command_id: []const u8, message_id: []const u8, message: Outgoing) !Value {
        if (std.mem.trim(u8, message.text, " \r\t\n").len == 0 and message.attachments.len == 0) return error.EmptyT3Message;
        return self.dispatch(arena, messagePayload(self.thread_id, command_id, message_id, message));
    }

    /// Stores images on the server for `message_id` and returns the
    /// attachment records `send` references.
    pub fn persistAttachments(self: Session, arena: std.mem.Allocator, message_id: []const u8, uploads: []const ImageUpload) ![]const Value {
        const result = try call(self.client, self.endpoint, arena, .persist_attachments, .{
            .threadId = self.thread_id,
            .messageId = message_id,
            .attachments = uploads,
        });
        const records = if (result == .object) result.object.get("attachments") orelse return error.InvalidT3Reply else return error.InvalidT3Reply;
        if (records != .array or records.array.items.len != uploads.len) return error.InvalidT3Reply;
        return records.array.items;
    }

    pub fn approve(self: Session, arena: std.mem.Allocator, command_id: []const u8, request_id: []const u8, decision: ApprovalDecision) !Value {
        return self.dispatch(arena, .{
            .type = "runtime-request.respond",
            .commandId = command_id,
            .threadId = self.thread_id,
            .requestId = request_id,
            .decision = @tagName(decision),
        });
    }

    /// `answers` maps question IDs to the chosen labels or typed text.
    pub fn answer(self: Session, arena: std.mem.Allocator, command_id: []const u8, request_id: []const u8, answers: Value) !Value {
        return self.dispatch(arena, .{
            .type = "runtime-request.respond",
            .commandId = command_id,
            .threadId = self.thread_id,
            .requestId = request_id,
            .answers = answers,
        });
    }

    pub fn rename(self: Session, arena: std.mem.Allocator, command_id: []const u8, title: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "thread.metadata.update",
            .commandId = command_id,
            .threadId = self.thread_id,
            .title = title,
        });
    }

    pub fn archive(self: Session, arena: std.mem.Allocator, command_id: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "thread.archive",
            .commandId = command_id,
            .threadId = self.thread_id,
        });
    }

    pub fn setRuntimeMode(self: Session, arena: std.mem.Allocator, command_id: []const u8, mode: RuntimeMode) !Value {
        return self.dispatch(arena, .{
            .type = "thread.runtime-mode.set",
            .commandId = command_id,
            .threadId = self.thread_id,
            .runtimeMode = @tagName(mode),
        });
    }

    pub fn setInteractionMode(self: Session, arena: std.mem.Allocator, command_id: []const u8, mode: InteractionMode) !Value {
        return self.dispatch(arena, .{
            .type = "thread.interaction-mode.set",
            .commandId = command_id,
            .threadId = self.thread_id,
            .interactionMode = @tagName(mode),
        });
    }

    pub fn stopSubagent(self: Session, arena: std.mem.Allocator, command_id: []const u8, run_id: []const u8, subagent_id: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "subagent.stop",
            .commandId = command_id,
            .threadId = self.thread_id,
            .runId = run_id,
            .subagentId = subagent_id,
        });
    }

    pub fn stop(self: Session, arena: std.mem.Allocator, command_id: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "thread.stop",
            .commandId = command_id,
            .threadId = self.thread_id,
        });
    }

    pub fn settle(self: Session, arena: std.mem.Allocator, command_id: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "thread.settle",
            .commandId = command_id,
            .threadId = self.thread_id,
        });
    }

    pub fn unsettle(self: Session, arena: std.mem.Allocator, command_id: []const u8) !Value {
        return self.dispatch(arena, .{
            .type = "thread.unsettle",
            .commandId = command_id,
            .threadId = self.thread_id,
            .reason = "user",
        });
    }

    pub fn selectModel(self: Session, arena: std.mem.Allocator, command_id: []const u8, model: ModelSelection) !Value {
        return self.dispatch(arena, .{
            .type = "thread.model-selection.set",
            .commandId = command_id,
            .threadId = self.thread_id,
            .modelSelection = model,
        });
    }

    fn dispatch(self: Session, arena: std.mem.Allocator, command: anytype) !Value {
        return call(self.client, self.endpoint, arena, .command, command);
    }
};

/// A message for `Session.send`.
pub const Outgoing = struct {
    text: []const u8,
    attachments: []const Value = &.{},
    mode: DispatchMode,
    /// Set on a thread's first message. T3 names a thread from its first
    /// message only when the message carries a seed (`seedsUntitledThread`
    /// on the server); the seed is the title until the generated one lands.
    first_message: bool = false,
};

/// The longest title seed, in bytes, cut at a character boundary.
const max_title_seed_bytes = 80;

fn titleSeed(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const line_end = std.mem.indexOfScalar(u8, trimmed, '\n') orelse trimmed.len;
    var end = @min(line_end, max_title_seed_bytes);
    while (end != 0 and end < trimmed.len and trimmed[end] & 0xc0 == 0x80) end -= 1;
    const seed = std.mem.trim(u8, trimmed[0..end], " \t\r");
    return if (seed.len == 0) null else seed;
}

fn messagePayload(thread_id: []const u8, command_id: []const u8, message_id: []const u8, message: Outgoing) MessagePayload {
    return .{
        .commandId = command_id,
        .threadId = thread_id,
        .messageId = message_id,
        .text = message.text,
        .attachments = message.attachments,
        .titleSeed = if (message.first_message) titleSeed(message.text) orelse "New thread" else null,
        .dispatchMode = .{ .type = message.mode.wireMode() },
        .deliveryIntent = message.mode.deliveryIntent(),
        .explicitQueue = message.mode.explicitQueue(),
    };
}

const MessagePayload = struct {
    type: []const u8 = "message.dispatch",
    commandId: []const u8,
    createdBy: []const u8 = "user",
    creationSource: []const u8 = "web",
    threadId: []const u8,
    messageId: []const u8,
    text: []const u8,
    attachments: []const Value,
    titleSeed: ?[]const u8,
    dispatchMode: struct { type: []const u8 },
    deliveryIntent: ?[]const u8,
    explicitQueue: ?bool,
};

test "a queued follow-up omits the delivery intent so T3 cannot steer it" {
    const alloc = std.testing.allocator;
    const options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    const queued = try std.json.Stringify.valueAlloc(alloc, messagePayload("t", "c", "m", .{ .text = "next", .mode = .queue }), options);
    defer alloc.free(queued);
    try std.testing.expect(std.mem.indexOf(u8, queued, "deliveryIntent") == null);
    try std.testing.expect(std.mem.indexOf(u8, queued, "\"explicitQueue\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, queued, "\"queue_after_active\"") != null);

    const steered = try std.json.Stringify.valueAlloc(alloc, messagePayload("t", "c", "m", .{ .text = "now", .mode = .steer }), options);
    defer alloc.free(steered);
    try std.testing.expect(std.mem.indexOf(u8, steered, "\"deliveryIntent\":\"steer\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, steered, "explicitQueue") == null);
    try std.testing.expect(std.mem.indexOf(u8, steered, "titleSeed") == null);
}

test "a thread's first message seeds its title from the first line" {
    const alloc = std.testing.allocator;
    const first = try std.json.Stringify.valueAlloc(alloc, messagePayload("t", "c", "m", .{
        .text = "  Fix the login redirect\nand add a test",
        .mode = .start,
        .first_message = true,
    }), .{ .emit_null_optional_fields = false });
    defer alloc.free(first);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"titleSeed\":\"Fix the login redirect\"") != null);
    try std.testing.expectEqualStrings("é", titleSeed("é").?);
    try std.testing.expect(titleSeed(" \n") == null);
}

pub fn call(
    client: *std.http.Client,
    endpoint: protocol.Endpoint,
    arena: std.mem.Allocator,
    method: protocol.Method,
    payload: anytype,
) !Value {
    var exchange = try protocol.Exchange.open(client, endpoint, method, payload);
    defer exchange.deinit();
    const reply = try exchange.next(arena, reply_timeout) orelse return error.MissingT3Reply;
    return switch (reply) {
        .result => |value| value,
        .rejected => error.T3CommandRejected,
        .events => error.UnexpectedT3Subscription,
    };
}
