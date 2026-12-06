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

pub const DispatchMode = enum {
    start,
    queue,
    steer,

    fn wireMode(self: DispatchMode) []const u8 {
        return if (self == .queue) "queue_after_active" else "start_immediately";
    }

    fn deliveryIntent(self: DispatchMode) []const u8 {
        return if (self == .steer) "steer" else "auto";
    }
};

pub const Session = struct {
    client: *std.http.Client,
    endpoint: protocol.Endpoint,
    thread_id: []const u8,

    pub fn create(self: Session, arena: std.mem.Allocator, command_id: []const u8, project_id: []const u8, title: []const u8, model: ModelSelection) !Value {
        return self.dispatch(arena, .{
            .type = "thread.create",
            .commandId = command_id,
            .createdBy = "user",
            .creationSource = "web",
            .threadId = self.thread_id,
            .projectId = project_id,
            .title = title,
            .modelSelection = model,
            .runtimeMode = "approval-required",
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

    pub fn send(self: Session, arena: std.mem.Allocator, command_id: []const u8, message_id: []const u8, text: []const u8, attachments: []const Value, mode: DispatchMode) !Value {
        if (std.mem.trim(u8, text, " \r\t\n").len == 0 and attachments.len == 0) return error.EmptyT3Message;
        return self.dispatch(arena, .{
            .type = "message.dispatch",
            .commandId = command_id,
            .createdBy = "user",
            .creationSource = "web",
            .threadId = self.thread_id,
            .messageId = message_id,
            .text = text,
            .attachments = attachments,
            .dispatchMode = .{ .type = mode.wireMode() },
            .deliveryIntent = mode.deliveryIntent(),
            .freshContext = false,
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
