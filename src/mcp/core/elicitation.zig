//! Elicitation (2025 sessions): the server's `elicitation/create`
//! requests and the URL elicitations a -32042 error lists, as one state
//! machine. The
//! caller reads each request with `protocol/elicitation.zig`, keeps its id
//! and elicitationId by slot, and maps the server's cancels and completion
//! notifications to slots. 2026 rounds are `core/mrtr.zig`'s chains; the host's answers
//! there go through the same reader. Pure.
//!
//! TLA+ model: `tests/tla/mcp/Elicitation.tla`.

const std = @import("std");
const trace = @import("../io/trace.zig");

/// Elicitations the host holds or that wait for their completion.
pub const max_pending = 16;

pub const Mode = enum { form, url };
/// A request is answered with a JSON-RPC response; one a -32042 error lists
/// is not answered at all.
pub const Origin = enum { request, required };
pub const Action = enum { accept, decline, cancel };
pub const Phase = enum { shown, waiting };

/// The modes the client declared.
pub const Config = struct { form: bool = false, url: bool = false };

/// One elicitation the host was shown: its slot, and its number. A freed
/// slot is used again, so an answer names both, and one to an elicitation
/// that is gone never reaches the next in its slot.
pub const Id = struct { slot: u8, n: u32 };

pub const Event = union(enum) {
    /// The server started an elicitation. `eid`: a url one carries an
    /// elicitationId. One a -32042 error lists is url mode with an id.
    asked: struct { origin: Origin, mode: Mode, eid: bool, readable: bool },
    /// The host's answer; `valid` is false when form content fails the schema.
    answered: struct { id: Id, action: Action, valid: bool },
    /// notifications/cancelled for the request in `slot`; null when no
    /// request the client holds has that id.
    server_cancelled: ?u8,
    /// A new initialize, a DELETE, or detection again.
    session_ended,
    /// notifications/elicitation/complete for the elicitationId in `slot`;
    /// null when none the client holds has it.
    completed: ?u8,
};

pub const Reject = enum { invalid_params, too_many };

pub const Effect = union(enum) {
    /// Hand the elicitation to the host.
    show: u8,
    /// Answer the request just asked with an error: -32602 for one the
    /// client can't read or didn't declare, -32603 when the
    /// host already holds `max_pending`.
    reject: Reject,
    /// Answer the request in `slot`; `content` with a form accept only.
    send: struct { slot: u8, action: Action, content: bool },
    /// Tell the host it no longer holds `slot`.
    withdraw: u8,
    /// Tell the host the out-of-band interaction of `slot` completed.
    complete: u8,
    /// `slot` is free; forget what was kept for it.
    release: u8,
};

/// What a step answered, for the trace.
pub const Sent = enum { none, @"error", content, accept, decline, cancel };

pub const Output = struct {
    effect_buffer: [2 * max_pending + 2]Effect = undefined,
    effect_count: usize = 0,
    /// The model action, "" for a step that is none (a session end with
    /// nothing pending).
    action: []const u8 = "",
    ignored: bool = false,
    /// The elicitation the step was about, numbered from 1; 0 for none.
    n: u32 = 0,
    slot: ?u8 = null,
    /// Form content failed the schema: nothing changed, the host hears why.
    refused: bool = false,
    sent: Sent = .none,

    pub fn effects(out: *const Output) []const Effect {
        return out.effect_buffer[0..out.effect_count];
    }

    fn emit(out: *Output, effect: Effect) void {
        out.effect_buffer[out.effect_count] = effect;
        out.effect_count += 1;
    }
};

pub const Slot = struct {
    used: bool = false,
    n: u32 = 0,
    origin: Origin = .request,
    mode: Mode = .form,
    eid: bool = false,
    phase: Phase = .shown,
    /// Its completion came while the host held it.
    early: bool = false,
};

pub const Table = struct {
    config: Config,
    slots: [max_pending]Slot = @splat(.{}),
    /// The number of the last elicitation asked.
    last: u32 = 0,

    pub fn init(config: Config) Table {
        return .{ .config = config };
    }

    pub fn step(t: *Table, event: Event, out: *Output) void {
        switch (event) {
            .asked => |a| {
                // The model's Ask: only url ones carry an id, and a -32042
                // error lists only those.
                std.debug.assert(a.mode == .url or !a.eid);
                std.debug.assert(a.origin == .request or (a.mode == .url and a.eid));
                t.last += 1;
                out.action = "ask";
                out.n = t.last;
                const declared = switch (a.mode) {
                    .form => t.config.form,
                    .url => t.config.url,
                };
                const open = for (&t.slots, 0..) |*s, i| {
                    if (!s.used) break i;
                } else null;
                if (a.readable and declared and open != null) {
                    const slot: u8 = @intCast(open.?);
                    t.slots[slot] = .{ .used = true, .n = t.last, .origin = a.origin, .mode = a.mode, .eid = a.eid };
                    out.slot = slot;
                    out.emit(.{ .show = slot });
                } else if (a.origin == .request) {
                    out.sent = .@"error";
                    out.emit(.{ .reject = if (a.readable and declared) .too_many else .invalid_params });
                }
            },
            .answered => |a| {
                out.action = "answer";
                // The one the host answered, even when it is gone.
                out.n = a.id.n;
                const s = t.find(a.id) orelse return ignore(out);
                out.slot = a.id.slot;
                if (s.phase != .shown) return ignore(out);
                const content = a.action == .accept and s.mode == .form;
                if (content and !a.valid) {
                    out.refused = true;
                    return;
                }
                if (s.origin == .request) {
                    out.sent = if (content) .content else switch (a.action) {
                        .accept => .accept,
                        .decline => .decline,
                        .cancel => .cancel,
                    };
                    out.emit(.{ .send = .{ .slot = a.id.slot, .action = a.action, .content = content } });
                }
                if (a.action == .accept and s.mode == .url and s.eid) {
                    if (!s.early) {
                        s.phase = .waiting;
                        return;
                    }
                    // Its completion came first, so the host hears it now.
                    out.emit(.{ .complete = a.id.slot });
                }
                t.free(a.id.slot, out);
            },
            .server_cancelled => |maybe| {
                out.action = "cancel";
                const slot = maybe orelse return ignore(out);
                const s = t.held(slot) orelse return ignore(out);
                out.n = s.n;
                out.slot = slot;
                if (s.phase != .shown or s.origin != .request) return ignore(out);
                out.emit(.{ .withdraw = slot });
                t.free(slot, out);
            },
            .session_ended => {
                var any = false;
                for (&t.slots, 0..) |*s, i| if (s.used) {
                    any = true;
                    if (s.phase == .shown) out.emit(.{ .withdraw = @intCast(i) });
                    t.free(@intCast(i), out);
                };
                if (any) out.action = "end";
            },
            .completed => |maybe| {
                out.action = "complete";
                const slot = maybe orelse return ignore(out);
                const s = t.held(slot) orelse return ignore(out);
                out.n = s.n;
                out.slot = slot;
                if (s.phase == .shown and s.mode == .url and s.eid) {
                    // Kept for the host's acceptance.
                    s.early = true;
                    return;
                }
                if (s.phase != .waiting) return ignore(out);
                out.emit(.{ .complete = slot });
                t.free(slot, out);
            },
        }
    }

    pub fn held(t: *Table, slot: u8) ?*Slot {
        if (slot >= max_pending or !t.slots[slot].used) return null;
        return &t.slots[slot];
    }

    /// The elicitation `id` names, if its slot still holds it.
    pub fn find(t: *Table, id: Id) ?*Slot {
        const s = t.held(id.slot) orelse return null;
        return if (s.n == id.n) s else null;
    }

    fn free(t: *Table, slot: u8, out: *Output) void {
        t.slots[slot] = .{};
        out.emit(.{ .release = slot });
    }

    fn ignore(out: *Output) void {
        out.ignored = true;
    }
};

/// One trace record per model action. `phase` is the elicitation's after
/// the step: 0 idle, 1 shown, 2 waiting, 3 done.
pub fn writeTrace(writer: *trace.Writer, instance: []const u8, t: *const Table, event: Event, out: *const Output) std.Io.Writer.Error!void {
    if (out.action.len == 0) return;
    const phase: i64 = if (out.n == 0) 0 else for (t.slots) |s| {
        if (s.used and s.n == out.n) break @as(i64, @backingInt(s.phase)) + 1;
    } else 3;
    const asked = if (event == .asked) event.asked else null;
    const answered = if (event == .answered) event.answered else null;
    try writer.write(.{
        .machine = "elicitation",
        .instance = instance,
        .event = out.action,
        .from = "",
        .to = "",
        .data = &.{
            .{ .name = "ignored", .value = .{ .boolean = out.ignored } },
            // TLC's integers are 32-bit; elicitations stay far below.
            .{ .name = "n", .value = .{ .int = @min(out.n, 1 << 30) } },
            .{ .name = "required", .value = .{ .boolean = if (asked) |a| a.origin == .required else false } },
            .{ .name = "url", .value = .{ .boolean = if (asked) |a| a.mode == .url else false } },
            .{ .name = "eid", .value = .{ .boolean = if (asked) |a| a.eid else false } },
            .{ .name = "readable", .value = .{ .boolean = if (asked) |a| a.readable else false } },
            .{ .name = "act", .value = .{ .int = if (answered) |a| @backingInt(a.action) else 0 } },
            .{ .name = "valid", .value = .{ .boolean = if (answered) |a| a.valid else false } },
            .{ .name = "phase", .value = .{ .int = phase } },
            .{ .name = "sent", .value = .{ .int = @backingInt(out.sent) } },
            .{ .name = "declared", .value = .{ .int = @as(i64, @intFromBool(t.config.form)) | @as(i64, @intFromBool(t.config.url)) << 1 } },
        },
    });
}

// ---- tests ----
