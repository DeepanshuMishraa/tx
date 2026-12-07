//! The agent loop's door to the user's hooks: builds hook events from the
//! turn's data and hands back what the hooks answered.

const std = @import("std");
const fmt_rt = @import("../../shared/fmt_rt.zig");
const hooks_engine = @import("../../../hooks/hooks.zig");
const text_utils = @import("../../shared/text_utils.zig");
const json_depth = @import("../../shared/json_depth.zig");
const runtime_lifecycle = @import("lifecycle.zig");
const deps_mod = @import("deps.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const host_target = @import("../../hosts/target.zig");
const io_mod = @import("../../shared/io.zig");
const permission_auto_classifier = @import("../../permissions/auto_classifier.zig");
const runtime_tool_batch = @import("tool_batch.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const context_contract = @import("../../workspace/context_contract.zig");
const hooks_host = @import("../../hooks_host/hooks_host.zig");

const AgentRuntimeDeps = deps_mod.AgentRuntimeDeps;

/// How many PermissionDenied retries a turn can take from its hooks. The cap bounds
/// how often a hook can make the model try a denied call again.
pub const max_denied_retries: u8 = 3;

/// What the user's PreCompact hooks decided about one compaction.
pub const PreCompactApplied = struct {
    /// Set when a hook blocked the compaction; the caller skips it and shows this notice.
    blocked_notice: ?[]const u8 = null,
    /// Set with `blocked_notice` when the hook that stopped it changed since it was trusted. That hook did
    /// not run, so the caller says fx stopped the compaction rather than that a hook blocked it.
    stopped_by_changed_hook: bool = false,
    /// Extra instructions for the summary, as the hook wrote them.
    instructions: ?[]const u8 = null,
};

/// What the user's UserPromptSubmit hooks decided about one prompt.
pub const PromptSubmitApplied = struct {
    /// Set when a hook blocked or stopped the prompt. Its text is the notice the person sees.
    blocked_notice: ?[]const u8 = null,
    /// A hook's replacement prompt, which the model sees in place of the person's text.
    prompt: ?[]const u8 = null,
    /// Framed context for this turn, sent as one fx message after the prompt.
    context: ?[]const u8 = null,
};

/// What the post-tool hooks changed about one tool result.
pub const PostToolApplied = struct {
    /// The output the model sees: the tool's own, or a hook's replacement.
    output: []const u8,
    replaced: bool = false,
};

pub const TurnHooks = struct {
    deps: *const AgentRuntimeDeps,
    runtime: ?*runtime_lifecycle.UserHooksRuntime,
    trust_required: bool,
    surface: hooks_engine.Surface,
    session_id: ?[]const u8,
    /// A subagent's chat and names, for its hooks (`LifecycleContext.program_identity`).
    chat_session_id: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    subagent_id: ?u64,
    workspace_root: []const u8,
    turn_id: ?u64,
    cancel: ?*const std.atomic.Value(bool),
    /// PreToolUse context waiting for the step's results; arena memory, never freed one by one.
    pending_notes: std.ArrayList([]const u8) = .empty,
    /// The permission mode the turn's hooks report; the orchestrator sets it at each step.
    mode: types.PermissionMode = .ask,
    /// How many PermissionDenied retries hooks gave in this turn; at most `max_denied_retries`.
    denied_retries: u8 = 0,
    /// The person's tool result limit. A hook's replacement output is cut to it, as a tool's own output is.
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,

    pub fn init(
        lifecycle: runtime_lifecycle.LifecycleContext,
        deps: *const AgentRuntimeDeps,
        turn_id: ?u64,
        cancel: ?*const std.atomic.Value(bool),
    ) TurnHooks {
        return .{
            .deps = deps,
            .runtime = lifecycle.user_hooks,
            .trust_required = lifecycle.trust_required,
            .surface = surfaceOf(lifecycle),
            .session_id = lifecycle.scope.session_id,
            .chat_session_id = chatOf(lifecycle),
            .agent = if (lifecycle.program_identity) |identity| identity.agent else null,
            .subagent_id = lifecycle.scope.subagent_id,
            .workspace_root = lifecycle.scope.workspace_root,
            .turn_id = turn_id,
            .cancel = cancel,
        };
    }

    /// Whether any user hook can run in this turn.
    pub fn active(self: *const TurnHooks) bool {
        if (comptime host_target.is_wasm) return false;
        return self.runtime != null;
    }

    pub fn scope(self: *const TurnHooks, mode: types.PermissionMode) hooks_engine.Scope {
        return .{
            .surface = self.surface,
            .session_id = self.session_id,
            .chat_session_id = self.chat_session_id,
            .agent = self.agent,
            .turn_id = self.turn_id,
            .subagent_id = self.subagent_id,
            .cwd = self.workspace_root,
            .project_dir = self.workspace_root,
            .permission_mode = mode.label(),
            .transcript_path = null,
        };
    }

    /// Whether a hook listens for this event (cheap; no process starts).
    pub fn wants(self: *const TurnHooks, name: hooks_engine.EventName, match_value: ?[]const u8) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active()) return false;
        const runtime = self.runtime.?;
        return runtime.wants(name, match_value, self.trust_required);
    }

    /// Runs the hooks for one event. Null when none listens. The outcome is
    /// allocated with `arena`; its notices are already shown.
    pub fn dispatch(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match_value: ?[]const u8,
        fields: []const hooks_engine.Field,
        mode: types.PermissionMode,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        return self.dispatchWithInputDepth(arena, name, match_value, fields, mode, json_depth.stringify_max_depth);
    }

    /// `dispatch` for an event whose hooks may answer `updatedInput`, nested at most `updated_input_max_depth` levels.
    fn dispatchWithInputDepth(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        name: hooks_engine.EventName,
        match_value: ?[]const u8,
        fields: []const hooks_engine.Field,
        mode: types.PermissionMode,
        updated_input_max_depth: usize,
    ) std.mem.Allocator.Error!?hooks_engine.Outcome {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const runtime = self.runtime.?;
        if (!runtime.wants(name, match_value, self.trust_required)) return null;

        const event = hooks_engine.Event{
            .name = name,
            .scope = self.scope(mode),
            .match_value = match_value,
            .fields = fields,
            .updated_input_max_depth = updated_input_max_depth,
        };
        const maybe = try runtime.dispatch(arena, event, self.trust_required, self.cancel);
        if (maybe) |held| {
            var outcome = held;
            self.applyNotices(arena, &outcome);
            return outcome;
        }
        return null;
    }

    /// Shows each notice of `outcome` as a system notice.
    pub fn applyNotices(self: *const TurnHooks, arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) void {
        if (comptime host_target.is_wasm) return;
        for (outcome.notices) |notice| {
            const text = noticeText(arena, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                continue;
            };
            self.deps.pushHookNotice(hookNoticeTone(notice.kind), text) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
        }
    }

    /// The callback that asks the user's PermissionRequest hooks before a person is asked, or null when no hook can run.
    pub fn permissionRequestHook(self: *TurnHooks) ?permission_auto_classifier.PermissionRequestHook {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        return .{ .context = self, .run = runPermissionRequest };
    }

    /// Runs the PermissionRequest hooks for one prompt. An allow or deny answer
    /// stands in for the person; no answer, or a failed hook, leaves the prompt to them.
    fn runPermissionRequest(
        context: *anyopaque,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        label: []const u8,
    ) ?permission_auto_classifier.PermissionRequestVerdict {
        const self: *TurnHooks = @ptrCast(@alignCast(context));
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "permission_label", .value = .{ .string = label } },
        };
        const outcome = (self.dispatch(arena, .permission_request, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PermissionRequest hooks: {s}; fx asks the person", .{@errorName(err)});
            return null;
        }) orelse return null;
        // A cancel wins over every answer: fx never prompts and never allows after a cancel.
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return .cancelled;
        }
        return switch (outcome.decision) {
            .allow => .allow,
            .deny => permissionRequestDenial(&outcome),
            .proceed, .ask => null,
        };
    }

    /// Runs the user's PermissionDenied hooks after the automatic reviewer denied `call`.
    /// True when a hook allows one retry and the turn still has retries left.
    pub fn permissionDenied(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        call: types.ToolCall,
        reason: []const u8,
    ) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active()) return false;
        // Checked before any hook starts, so a capped turn never runs the hooks again.
        if (self.denied_retries >= max_denied_retries) return false;
        if (!self.wants(.permission_denied, call.name)) return false;

        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "reason", .value = .{ .string = reason } },
        };
        const outcome = (self.dispatch(arena, .permission_denied, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PermissionDenied hooks: {s}", .{@errorName(err)});
            return false;
        }) orelse return false;
        if (!outcome.retry) return false;
        self.denied_retries += 1;
        return true;
    }

    /// Runs PostToolUse (`succeeded`) or PostToolUseFailure hooks for one tool result.
    /// Added context and a stop request go into `batch`; a replacement output replaces the model's copy.
    pub fn postToolResult(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        call: types.ToolCall,
        output: []const u8,
        succeeded: bool,
    ) PostToolApplied {
        if (comptime host_target.is_wasm) return .{ .output = output };
        if (!self.active()) return .{ .output = output };
        const event_name: hooks_engine.EventName = if (succeeded) .post_tool_use else .post_tool_use_failure;
        if (!self.wants(event_name, call.name)) return .{ .output = output };
        const outcome = self.postToolDispatch(arena, succeeded, call, output) orelse return .{ .output = output };

        var applied = PostToolApplied{ .output = output };
        if (succeeded) {
            if (outcome.updated_output) |updated| {
                applied = self.capReplacement(arena, call.name, updated, output);
            }
        }
        const framed_event: []const u8 = if (succeeded) "PostToolUse" else "PostToolUseFailure";
        if (outcome.additional_context) |text| appendPostToolNote(arena, batch, framed_event, call.name, text);
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second post-tool stop request for {s}; the first one stands", .{call.name});
            }
        }
        return applied;
    }

    /// Cuts a hook's replacement output to the tool result limit, with the marker a tool's own
    /// output gets, and shows the person a notice when it was cut. A failed cut keeps the tool's output.
    fn capReplacement(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        tool_name: []const u8,
        updated: []const u8,
        original: []const u8,
    ) PostToolApplied {
        const prepared = tool_result_limits.prepareModelOutputWithTruncation(arena, tool_name, updated, self.max_tool_result_bytes) catch |err| {
            debug_trace.logf("hooks", "dropped a post-tool replacement for {s}: {s}; the tool's own output is kept", .{ tool_name, @errorName(err) });
            return .{ .output = original };
        };
        if (prepared.truncated) {
            if (arena.print("Hook output for {f} was cut to {d} bytes, the tool result limit", .{ text_utils.terminalSafe(tool_name), self.max_tool_result_bytes })) |text| {
                self.deps.pushHookNotice(.neutral, text) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            } else |err| {
                debug_trace.logf("hooks", "dropped the cut notice for {s}: {s}", .{ tool_name, @errorName(err) });
            }
        }
        return .{ .output = prepared.model_output, .replaced = true };
    }

    /// Dispatches one post-tool event. A failed dispatch is traced and gives no answer.
    fn postToolDispatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        succeeded: bool,
        call: types.ToolCall,
        output: []const u8,
    ) ?hooks_engine.Outcome {
        const input_json = if (call.arguments_json.len > 0) call.arguments_json else "{}";
        if (succeeded) {
            const response_value = toolResponseValue(arena, output) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
            const fields = [_]hooks_engine.Field{
                .{ .key = "tool_name", .value = .{ .string = call.name } },
                .{ .key = "tool_input", .value = .{ .json = input_json } },
                .{ .key = "tool_use_id", .value = .{ .string = call.id } },
                .{ .key = "tool_response", .value = response_value },
            };
            return self.dispatch(arena, .post_tool_use, call.name, &fields, self.mode) catch |err| {
                debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
                return null;
            };
        }
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = call.name } },
            .{ .key = "tool_input", .value = .{ .json = input_json } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
            .{ .key = "error", .value = .{ .string = output } },
            .{ .key = "is_interrupt", .value = .{ .boolean = false } },
        };
        return self.dispatch(arena, .post_tool_use_failure, call.name, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped post-tool hooks for {s}: {s}; the tool's own output is kept", .{ call.name, @errorName(err) });
            return null;
        };
    }

    /// Runs the user's PostToolBatch hooks once, after every call of a step has its result.
    /// Added context and a stop request go into `batch`.
    pub fn postToolBatch(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        batch: *runtime_tool_batch.StepBatchState,
        calls: []const types.ToolCall,
    ) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (calls.len == 0) return;
        if (!self.wants(.post_tool_batch, null)) return;

        const tool_calls = toolCallsJson(arena, calls) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        };
        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_calls", .value = .{ .json = tool_calls } },
        };
        const outcome = (self.dispatch(arena, .post_tool_batch, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostToolBatch hooks: {s}", .{@errorName(err)});
            return;
        }) orelse return;

        if (outcome.additional_context) |text| {
            const framed = frameContext(arena, "PostToolBatch", null, text) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
                return;
            };
            runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
                debug_trace.logf("hooks", "dropped PostToolBatch context: {s}", .{@errorName(err)});
            };
        }
        if (outcome.stop_reason) |reason| {
            if (batch.stop_reason == null) {
                batch.stop_reason = reason;
            } else {
                debug_trace.logf("hooks", "dropped a second PostToolBatch stop request; the first one stands", .{});
            }
        }
    }

    /// Runs the user's Stop hooks (SubagentStop in a subagent turn) on a finished reply.
    /// Returns the model message that makes the agent continue, or null to let the turn end.
    pub fn stop(self: *TurnHooks, arena: std.mem.Allocator, last_reply: []const u8, continuations: u8) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        // Checked before any hook starts, so a capped turn never runs the hooks again.
        if (continuations >= self.stopCap()) return null;
        const event_name = self.stopEvent();
        if (!self.wants(event_name, null)) return null;

        const fields = [_]hooks_engine.Field{
            .{ .key = "stop_hook_active", .value = .{ .boolean = continuations > 0 } },
            .{ .key = "last_assistant_message", .value = .{ .string = last_reply } },
        };
        const outcome = (self.dispatch(arena, event_name, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped Stop hooks: {s}; the turn ends", .{@errorName(err)});
            return null;
        }) orelse return null;
        const reason = outcome.continue_reason orelse return null;
        return frameContext(arena, event_name.fileName(), null, reason) catch |err| {
            debug_trace.logf("hooks", "dropped Stop continuation: {s}; the turn ends", .{@errorName(err)});
            return null;
        };
    }

    /// Whether the user's Stop hooks still have to check this reply: they listen, the
    /// reply is not checked yet, and the cap has room. `stop` makes the same checks.
    pub fn stopPending(self: *const TurnHooks, continuations: u8, done: bool) bool {
        if (comptime host_target.is_wasm) return false;
        if (!self.active() or done) return false;
        if (continuations >= self.stopCap()) return false;
        return self.wants(self.stopEvent(), null);
    }

    /// Runs the user's SessionStart hooks (SubagentStart in a subagent turn) the first time this
    /// session has a turn in this process, and keeps their context for the session. A turn with no session
    /// (`--no-save`) runs none of them, but still tells the person about hooks that wait for trust.
    pub fn sessionStart(self: *TurnHooks, arena: std.mem.Allocator, resumed: bool) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        const session_id = self.session_id orelse {
            // The empty id is this turn's key for the trust notices (see `Runtime.heldNoticeDue`).
            self.noticeHeldHooks(arena, "");
            return;
        };
        const first = self.runtime.?.beginSession(.{
            .session_id = session_id,
            .surface = self.surface,
            .cwd = self.workspace_root,
            .permission_mode = self.mode.label(),
            .trust_required = self.trust_required,
        }) catch |err| {
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        self.noticeHeldHooks(arena, session_id);
        if (!first) return;

        if (self.surface == .subagent) {
            // The subagent's number reaches a SubagentStart hook as the scope's `agent_id`, which
            // protocol.zig writes, so the event adds no field of its own.
            const outcome = self.dispatch(arena, .subagent_start, null, &.{}, self.mode) catch |err| {
                debug_trace.logf("hooks", "dropped SubagentStart hooks: {s}", .{@errorName(err)});
                return;
            };
            self.keepStartContext(arena, session_id, "SubagentStart", outcome);
            return;
        }

        // The session's source is both the matcher value and a field, so a matcher can name it.
        const source: []const u8 = if (resumed) "resume" else "startup";
        const fields = [_]hooks_engine.Field{.{ .key = "source", .value = .{ .string = source } }};
        const outcome = self.dispatch(arena, .session_start, source, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped SessionStart hooks: {s}", .{@errorName(err)});
            return;
        };
        self.keepStartContext(arena, session_id, "SessionStart", outcome);
    }

    /// Tells the person, at the start of a turn, which hook files do not run here: those that wait for the folder's
    /// trust (or the person's approval of their own file), and those that changed since the person trusted them.
    /// A session is told again only when that changes. The interactive shell, fx ask, and an ACP session are told,
    /// each with the way to trust the folder there; a subagent's turns are not, since the person does not read them.
    fn noticeHeldHooks(self: *const TurnHooks, arena: std.mem.Allocator, session_id: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.trust_required) return;
        const hint = trustHint(self.surface) orelse return;
        const runtime = self.runtime orelse return;
        const notices = heldNotices(arena, runtime.heldHooks(arena) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        }, hint, self.workspace_root) catch |err| {
            debug_trace.logf("hooks", "dropped the held-hooks notice: {s}", .{@errorName(err)});
            return;
        };
        if (!runtime.heldNoticeDue(session_id, notices.key())) return;
        if (notices.waiting) |text| self.deps.pushHookNotice(.neutral, text) catch |err| {
            debug_trace.logf("hooks", "dropped the waiting-hooks notice: {s}", .{@errorName(err)});
        };
        if (notices.changed) |text| self.deps.pushHookNotice(.warning, text) catch |err| {
            debug_trace.logf("hooks", "dropped the changed-hooks notice: {s}", .{@errorName(err)});
        };
    }

    /// The session's start context, framed for the model, or null when no start hook added any.
    pub fn sessionContext(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.sessionContext(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped session context: {s}", .{@errorName(err)});
            return null;
        };
    }

    /// Keeps the context a start hook added, framed as the event's context, for the rest of the session.
    fn keepStartContext(
        self: *const TurnHooks,
        arena: std.mem.Allocator,
        session_id: []const u8,
        event: []const u8,
        outcome: ?hooks_engine.Outcome,
    ) void {
        const raw = (outcome orelse return).additional_context orelse return;
        // Room for the tags and the event name that frameContext adds. The raw text is cut before framing,
        // so the framed text fits the session limit and keeps its closing tag.
        const frame_reserve_chars: usize = 128;
        comptime std.debug.assert(hooks_engine.limits.text_chars > frame_reserve_chars);
        const room = hooks_engine.limits.text_chars - frame_reserve_chars;
        const cut = hooks_engine.limits.cutChars(raw, room);
        if (cut.was_cut) debug_trace.logf("hooks", "{s} context cut to {d} characters to fit the session limit", .{ event, room });
        const framed = frameContext(arena, event, null, cut.text) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
            return;
        };
        self.runtime.?.setSessionContext(session_id, framed) catch |err| {
            debug_trace.logf("hooks", "dropped {s} context: {s}", .{ event, @errorName(err) });
        };
    }

    /// The event a finished reply is checked with: SubagentStop in a subagent turn, else Stop.
    fn stopEvent(self: *const TurnHooks) hooks_engine.EventName {
        return if (self.surface == .subagent) .subagent_stop else .stop;
    }

    /// How many continuations this turn's checks may take: Stop and SubagentStop each have
    /// their own cap in the hooks limits. The caps stop a hook that always asks for more
    /// from holding the turn open.
    fn stopCap(self: *const TurnHooks) u8 {
        return switch (self.stopEvent()) {
            .subagent_stop => hooks_engine.limits.subagent_stop_continuations,
            else => hooks_engine.limits.stop_continuations_per_turn,
        };
    }

    /// Runs the user's UserPromptSubmit hooks on one prompt a person sent. A block or stop
    /// gives the notice the person sees; a rewrite gives the prompt the model sees instead;
    /// added context becomes the turn's fx message after the prompt (`turnStartContext`).
    pub fn userPromptSubmit(self: *TurnHooks, arena: std.mem.Allocator, prompt: []const u8) PromptSubmitApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (!self.wants(.user_prompt_submit, null)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "prompt", .value = .{ .string = prompt } },
        };
        const outcome = (self.dispatch(arena, .user_prompt_submit, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped UserPromptSubmit hooks: {s}; the prompt goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return .{};

        // A block never turns into a proceed: if the notice cannot be built, a fixed notice is used.
        if (outcome.decision == .deny or outcome.stop_reason != null) {
            return .{ .blocked_notice = promptBlockNotice(arena, &outcome) };
        }

        var applied: PromptSubmitApplied = .{ .prompt = outcome.updated_input };
        if (outcome.additional_context) |text| {
            applied.context = frameContext(arena, "UserPromptSubmit", null, text) catch |err| blk: {
                debug_trace.logf("hooks", "dropped UserPromptSubmit context: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        return applied;
    }

    /// Runs the user's PreCompact hooks before one compaction. A deny skips it. The hook's
    /// context is not framed: it goes to the summary model as instructions only.
    pub fn preCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8) PreCompactApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (!self.wants(.pre_compact, trigger)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "custom_instructions", .value = .null_value },
        };
        const outcome = (self.dispatch(arena, .pre_compact, trigger, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PreCompact hooks: {s}; the compaction goes on unchanged", .{@errorName(err)});
            return .{};
        }) orelse return .{};

        if (outcome.decision == .deny) return preCompactDenied(arena, &outcome);
        return .{ .instructions = outcome.additional_context };
    }

    /// Runs the user's PostCompact hooks after a compaction committed. The event only observes.
    pub fn postCompact(self: *TurnHooks, arena: std.mem.Allocator, trigger: []const u8, removed_turns: usize, summary_bytes: usize) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.post_compact, trigger)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "trigger", .value = .{ .string = trigger } },
            .{ .key = "removed_turns", .value = tokenValue(@as(u64, removed_turns)) },
            .{ .key = "summary_bytes", .value = tokenValue(@as(u64, summary_bytes)) },
        };
        _ = self.dispatch(arena, .post_compact, trigger, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostCompact hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// The notes queued for this turn's session, each already framed, joined; or null. Taking them
    /// empties the queue, so each note reaches exactly one turn.
    pub fn takeSessionNotes(self: *TurnHooks, arena: std.mem.Allocator) ?[]const u8 {
        if (comptime host_target.is_wasm) return null;
        if (!self.active()) return null;
        const session_id = self.session_id orelse return null;
        return self.runtime.?.takeSessionNotes(arena, session_id) catch |err| {
            debug_trace.logf("hooks", "dropped queued session notes: {s}", .{@errorName(err)});
            return null;
        };
    }

    /// Runs the user's Interrupt hooks once after the user stopped the turn.
    /// The event cannot change the turn, so only the hooks' notices are used.
    pub fn interrupt(self: *TurnHooks, arena: std.mem.Allocator) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.interrupt, null)) return;

        _ = self.dispatch(arena, .interrupt, null, &.{}, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped Interrupt hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's StopFailure hooks once when the turn ends on a failed model request.
    /// The event cannot change the turn, so only the hooks' notices are used; the answer is dropped.
    pub fn stopFailure(self: *TurnHooks, arena: std.mem.Allocator, status: u16, detail: []const u8) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.stop_failure, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "error", .value = .{ .string = detail } },
            .{ .key = "status", .value = .{ .integer = status } },
        };
        _ = self.dispatch(arena, .stop_failure, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped StopFailure hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's PreModelRequest hooks before one of the turn's model requests.
    pub fn preModelRequest(self: *TurnHooks, arena: std.mem.Allocator, model: []const u8, message_count: usize) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.pre_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "message_count", .value = .{ .integer = @intCast(message_count) } },
        };
        _ = self.dispatch(arena, .pre_model_request, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PreModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Runs the user's PostModelRequest hooks after one of the turn's model requests returned. The outcome
    /// is `completed`, `failed`, or the name of the error that ended the request.
    pub fn postModelRequest(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        model: []const u8,
        outcome: []const u8,
        input_tokens: ?u64,
        output_tokens: ?u64,
    ) void {
        if (comptime host_target.is_wasm) return;
        if (!self.active()) return;
        if (!self.wants(.post_model_request, null)) return;

        const fields = [_]hooks_engine.Field{
            .{ .key = "model", .value = .{ .string = model } },
            .{ .key = "outcome", .value = .{ .string = outcome } },
            .{ .key = "input_tokens", .value = tokenValue(input_tokens) },
            .{ .key = "output_tokens", .value = tokenValue(output_tokens) },
        };
        _ = self.dispatch(arena, .post_model_request, null, &fields, self.mode) catch |err| {
            debug_trace.logf("hooks", "dropped PostModelRequest hooks: {s}", .{@errorName(err)});
            return;
        };
    }

    /// A token count as a hook field. Null when the provider did not report it, or when it does not fit.
    fn tokenValue(count: ?u64) hooks_engine.Value {
        const value = count orelse return .null_value;
        const fits = std.math.cast(i64, value) orelse {
            debug_trace.logf("hooks", "token count {d} does not fit a hook field; sent as null", .{value});
            return .null_value;
        };
        return .{ .integer = fits };
    }

    /// Runs PreToolUse for one ready call and applies the answer to `prepared` and `subject`.
    pub fn preToolUse(
        self: *TurnHooks,
        arena: std.mem.Allocator,
        mode: types.PermissionMode,
        prepared: *runtime_lifecycle.PreparedToolCall,
        subject: *?types.ToolCall,
    ) std.mem.Allocator.Error!PreToolUseApplied {
        if (comptime host_target.is_wasm) return .{};
        if (!self.active()) return .{};
        if (prepared.* != .ready) return .{};

        const call = subject.* orelse prepared.call();
        const name = call.name;
        if (!self.wants(.pre_tool_use, name)) return .{};

        const fields = [_]hooks_engine.Field{
            .{ .key = "tool_name", .value = .{ .string = name } },
            .{ .key = "tool_input", .value = .{ .json = if (call.arguments_json.len > 0) call.arguments_json else "{}" } },
            .{ .key = "tool_use_id", .value = .{ .string = call.id } },
        };

        // A toolbox run wraps its input one level deeper, so the input it can take is one level shallower.
        const carried = subject.* != null and subject.*.?.carried_by != null;
        const updated_input_depth: usize = if (carried) json_depth.stringify_max_depth - 1 else json_depth.stringify_max_depth;
        const outcome = (try self.dispatchWithInputDepth(arena, .pre_tool_use, name, &fields, mode, updated_input_depth)) orelse return .{};
        // The cancel already shows where it happened, and the orchestrator ends the still-ready call as cancelled before it can run.
        if (self.cancel) |flag| {
            if (flag.load(.acquire)) return .{};
        }

        if (outcome.stop_reason) |stop_reason| {
            const reason = try fmt_rt.allocPrint(arena, "A hook ended the turn: {s}", .{stop_reason});
            prepared.* = try runtime_lifecycle.makePreparedBlocked(arena, prepared.call(), .lifecycle_block, reason);
            subject.* = null;
            return .{ .stop_reason = stop_reason };
        }

        if (outcome.decision == .deny) {
            const notice = try denyNoticeFor(arena, &outcome, name);
            self.deps.pushHookNotice(.warning, notice) catch |err| {
                debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            };
            prepared.* = try runtime_lifecycle.makePreparedBlocked(
                arena,
                prepared.call(),
                .lifecycle_block,
                outcome.reason orelse "A hook blocked this call.",
            );
            subject.* = null;
            return .{};
        }

        if (outcome.updated_input) |updated| {
            if (try isJsonObject(arena, updated)) {
                try applyUpdatedInput(arena, prepared, subject, updated);
            } else {
                const who = outcome.decided_by orelse "?";
                const notice = try arena.print("Hook {f} returned updated input that is not a JSON object; fx ignores it", .{text_utils.terminalSafe(who)});
                self.deps.pushHookNotice(.warning, notice) catch |err| {
                    debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
                };
            }
        }

        if (outcome.additional_context) |text| {
            try self.pending_notes.append(arena, try frameContext(arena, "PreToolUse", name, text));
        }

        return .{ .permission = switch (outcome.decision) {
            .allow => .allow,
            .ask => .ask,
            else => .none,
        } };
    }
};

/// The warning a PreToolUse deny shows on screen: the hook, the tool it stopped, and its reason
/// when it gave one. The model gets the bare reason separately, unescaped. The hook's id, its reason,
/// and the tool's name are outside text, so they are escaped here, where the person's text is built (R4.6).
fn denyNoticeText(arena: std.mem.Allocator, hook_id: []const u8, tool: []const u8, reason: ?[]const u8) std.mem.Allocator.Error![]u8 {
    if (reason) |text| {
        if (text.len > 0) return arena.print("Hook {f} blocked {f}: {f}", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
    }
    return arena.print("Hook {f} blocked {f}.", .{ text_utils.terminalSafe(hook_id), text_utils.terminalSafe(tool) });
}

/// The notice for a compaction that a PreCompact deny stopped. A changed hook did not run, so it did not
/// block anything: fx stopped the compaction, and the notice says how to trust the hook again. Any other
/// deny came from a hook that ran. Allocated with `arena`.
fn compactionStopNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("Compaction stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped compaction notice shortened: {s}", .{@errorName(err)});
            break :blk "Compaction stopped: a hook changed since you trusted this folder.";
        };
    }
    return arena.print("A hook blocked this compaction: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked compaction notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this compaction.";
    };
}

/// Whether the hook that decided an outcome changed since it was trusted: its notice has kind `.changed` and its id.
fn decidedByChangedHook(outcome: *const hooks_engine.Outcome) bool {
    const decider = outcome.decided_by orelse return false;
    for (outcome.notices) |notice| {
        if (notice.kind == .changed and std.mem.eql(u8, notice.hook_id, decider)) return true;
    }
    return false;
}

/// The notice for a UserPromptSubmit deny or stop. A changed hook did not run, so it did not block the prompt:
/// fx stopped it. Every other stop keeps the blocked wording. Allocated with `arena`; a notice that cannot be
/// built falls back to a fixed one.
fn promptBlockNotice(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) []const u8 {
    if (outcome.decision == .deny and decidedByChangedHook(outcome)) {
        const reason = outcome.reason orelse "no reason given";
        return arena.print("Prompt stopped: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
            debug_trace.logf("hooks", "stopped prompt notice shortened: {s}", .{@errorName(err)});
            break :blk "Prompt stopped: a hook changed since you trusted this folder.";
        };
    }
    const reason = if (outcome.decision == .deny) outcome.reason orelse "no reason given" else outcome.stop_reason orelse "no reason given";
    return arena.print("A hook blocked this prompt: {f}", .{text_utils.terminalSafe(reason)}) catch |err| blk: {
        debug_trace.logf("hooks", "blocked prompt notice shortened: {s}", .{@errorName(err)});
        break :blk "A hook blocked this prompt.";
    };
}

/// What a PreCompact deny becomes: its notice, and whether a changed hook stopped the compaction.
fn preCompactDenied(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome) PreCompactApplied {
    return .{
        .blocked_notice = compactionStopNotice(arena, outcome),
        .stopped_by_changed_hook = decidedByChangedHook(outcome),
    };
}

/// The refusal for a setting or model change that a deny stopped. A changed hook did not run, so it did not
/// refuse the change: fx stopped it. Allocated with `arena`; a refusal that cannot be built falls back to a fixed one.
fn changeRefusal(arena: std.mem.Allocator, kind: ChangeKind, outcome: *const hooks_engine.Outcome) []const u8 {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) {
        return arena.print("{s}: {f}", .{ kind.stoppedLabel(), text_utils.terminalSafe(reason) }) catch |err| blk: {
            debug_trace.logf("hooks", "stopped change notice shortened: {s}", .{@errorName(err)});
            break :blk kind.fallbackStopped();
        };
    }
    return arena.print("A hook refused {s}: {f}", .{ kind.subject(), text_utils.terminalSafe(reason) }) catch |err| blk: {
        debug_trace.logf("hooks", "refusal notice shortened: {s}", .{@errorName(err)});
        break :blk kind.fallbackRefusal();
    };
}

/// The PermissionRequest verdict for a hook's deny. A changed hook did not run, so fx stops the request
/// instead of denying it; tool admission words the two differently.
fn permissionRequestDenial(outcome: *const hooks_engine.Outcome) permission_auto_classifier.PermissionRequestVerdict {
    const reason = outcome.reason orelse "no reason given";
    if (decidedByChangedHook(outcome)) return .{ .stopped = reason };
    return .{ .deny = reason };
}

/// The warning for a PreToolUse deny. A changed hook did not run, so fx stopped the call rather than a hook
/// blocking it; its reason says how to trust the hook again. Allocated with `arena`.
fn denyNoticeFor(arena: std.mem.Allocator, outcome: *const hooks_engine.Outcome, tool: []const u8) std.mem.Allocator.Error![]u8 {
    if (decidedByChangedHook(outcome)) {
        if (outcome.reason) |text| {
            if (text.len > 0) return arena.print("Call to {f} stopped: {f}", .{ text_utils.terminalSafe(tool), text_utils.terminalSafe(text) });
        }
        return arena.print("Call to {f} stopped: a hook changed since you trusted this folder.", .{text_utils.terminalSafe(tool)});
    }
    return denyNoticeText(arena, outcome.decided_by orelse "?", tool, outcome.reason);
}

/// The notice a PreToolUse hook's stop shows the person: the reason the hook gave, escaped as the
/// other hook notices are (R4.6). The model's copy of the reason is a tool result, built elsewhere.
pub fn stopNoticeText(arena: std.mem.Allocator, reason: []const u8) std.mem.Allocator.Error![]u8 {
    return arena.print("A hook ended the turn: {f}", .{text_utils.terminalSafe(reason)});
}

/// What a PreToolUse hook asked of fx's permission check for one call.
pub const PermissionHint = permission_auto_classifier.HookPermission;

/// What PreToolUse changed beyond the call itself.
pub const PreToolUseApplied = struct { permission: PermissionHint = .none, stop_reason: ?[]const u8 = null };

/// Puts the hook's input on the call. A toolbox run's subject executes the input,
/// while the outer call keeps its `run` and takes the input as its arguments.
fn applyUpdatedInput(
    arena: std.mem.Allocator,
    prepared: *runtime_lifecycle.PreparedToolCall,
    subject: *?types.ToolCall,
    updated: []const u8,
) std.mem.Allocator.Error!void {
    switch (prepared.*) {
        .ready => |*ready| {
            if (subject.*) |*carried| {
                carried.arguments_json = updated;
                if (carried.carried_by != null) {
                    ready.arguments_json = try toolboxWithArguments(arena, ready.arguments_json, updated);
                } else {
                    ready.arguments_json = updated;
                }
            } else {
                ready.arguments_json = updated;
            }
            ready.argument_integrity = .valid;
            ready.argument_diagnostic = null;
        },
        else => {},
    }
}

fn isJsonObject(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return value == .object;
}

/// Frames hook context so the model can tell it came from a hook.
fn frameContext(arena: std.mem.Allocator, event: []const u8, tool: ?[]const u8, text: []const u8) std.mem.Allocator.Error![]u8 {
    if (tool) |name| {
        return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\" tool=\"{s}\">\n{s}\n</hook-context>", .{ event, name, text });
    }
    return fmt_rt.allocPrint(arena, "<hook-context event=\"{s}\">\n{s}\n</hook-context>", .{ event, text });
}

/// The step's calls as one JSON array, in order, for the PostToolBatch hook input.
fn toolCallsJson(arena: std.mem.Allocator, calls: []const types.ToolCall) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    errdefer out.deinit();
    writeToolCallsJson(&out.writer, arena, calls) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeToolCallsJson(
    writer: *std.Io.Writer,
    arena: std.mem.Allocator,
    calls: []const types.ToolCall,
) (std.mem.Allocator.Error || std.Io.Writer.Error)!void {
    try writer.writeAll("[");
    for (calls, 0..) |call, index| {
        if (index > 0) try writer.writeAll(",");
        try writer.writeAll("{\"tool_name\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, call.name, .{}));
        try writer.writeAll(",\"tool_use_id\":");
        try writer.writeAll(try std.json.Stringify.valueAlloc(arena, call.id, .{}));
        try writer.writeAll(",\"tool_input\":");
        try writer.writeAll(try batchToolInput(arena, call));
        try writer.writeAll("}");
    }
    try writer.writeAll("]");
}

/// A call's arguments when they are a JSON object, else `{}`, so the hook input stays valid JSON.
fn batchToolInput(arena: std.mem.Allocator, call: types.ToolCall) ![]const u8 {
    if (call.arguments_json.len == 0) return "{}";
    if (try isJsonObject(arena, call.arguments_json)) return call.arguments_json;
    debug_trace.logf("hooks", "PostToolBatch input for {s} is not a JSON object; sent as {{}}", .{call.name});
    return "{}";
}

/// Adds one hook context note to the step. A failure is traced and the note is dropped.
fn appendPostToolNote(
    arena: std.mem.Allocator,
    batch: *runtime_tool_batch.StepBatchState,
    event: []const u8,
    tool: []const u8,
    text: []const u8,
) void {
    const framed = frameContext(arena, event, tool, text) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
        return;
    };
    runtime_tool_batch.appendToolNotice(arena, batch, framed) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context for {s}: {s}", .{ event, tool, @errorName(err) });
    };
}

/// The tool's output as hook input: parsed JSON when it parses, else plain text.
fn toolResponseValue(arena: std.mem.Allocator, output: []const u8) std.mem.Allocator.Error!hooks_engine.Value {
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena, output, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .string = output },
    };
    return .{ .json = output };
}

/// Runs the user's Notification hooks in the background when fx needs the person: a permission
/// prompt, a question, or a route-recovery choice. The caller does not wait; the runtime's
/// `deinit` waits for the run.
pub fn notification(lifecycle: runtime_lifecycle.LifecycleContext, notification_type: []const u8, message: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const runtime = lifecycle.user_hooks orelse return;
    // A background event can arrive with no turn, so pick up an edited hook file first.
    runtime.refresh();

    const fields = [_]hooks_engine.Field{
        .{ .key = "notification_type", .value = .{ .string = notification_type } },
        .{ .key = "message", .value = .{ .string = message } },
    };
    const event: hooks_engine.Event = .{
        .name = .notification,
        .scope = noModeScope(lifecycle),
        .match_value = notification_type,
        .fields = &fields,
    };
    runtime.dispatchDetached(event, lifecycle.trust_required);
}

/// The chat a subagent's hooks name: its program identity's chat. A subagent
/// whose chat has none, as in `fx ask --no-save`, names the empty id, which
/// fx gives as no `FX_SESSION_ID`, not its own session. Null for an agent
/// whose own session is the chat.
fn chatOf(lifecycle: runtime_lifecycle.LifecycleContext) ?[]const u8 {
    const identity = lifecycle.program_identity orelse return null;
    return identity.session_id orelse "";
}

/// The scope of an event that fx raises outside a turn. Such an event has no permission mode,
/// so the scope reports an empty one.
fn noModeScope(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Scope {
    return .{
        .surface = surfaceOf(lifecycle),
        .session_id = lifecycle.scope.session_id,
        .chat_session_id = chatOf(lifecycle),
        .agent = if (lifecycle.program_identity) |identity| identity.agent else null,
        .subagent_id = lifecycle.scope.subagent_id,
        .cwd = lifecycle.scope.workspace_root,
        .project_dir = lifecycle.scope.workspace_root,
        .permission_mode = "",
    };
}

/// Holds the lifecycle that the instruction filter asks the user's InstructionsLoaded hooks with.
/// `filter` gives the context gather a pointer to this value, so it must outlive that gather.
/// Without a lifecycle, or one without user hooks, there is no filter and every file loads.
pub const InstructionFilterState = struct {
    lifecycle: ?runtime_lifecycle.LifecycleContext = null,

    /// The filter to pass into a context input, or null when no user hooks can run here. With no
    /// InstructionsLoaded hook for either reason, there is no filter, so the gather does no stat or hook work.
    /// The context gather runs before a turn's first refresh, so this refreshes the hook files first.
    pub fn filter(self: *InstructionFilterState) ?context_contract.InstructionFilter {
        if (comptime host_target.is_wasm) return null;
        const lifecycle = self.lifecycle orelse return null;
        const runtime = lifecycle.user_hooks orelse return null;
        runtime.refresh();
        const trust = lifecycle.trust_required;
        if (!runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.session_start), trust) and
            !runtime.wants(.instructions_loaded, @tagName(context_contract.InstructionLoadReason.nested_traversal), trust)) return null;
        return .{ .context = self, .allow = allowInstruction };
    }
};

/// Asks the user's InstructionsLoaded hooks whether an instruction file may load. A remembered answer
/// for this session, path, and stamp is reused, so each file is asked once per session and stamp. Only
/// a real allow or deny is remembered: a hook that fails leaves the file loading, and the next gather asks.
fn allowInstruction(context: *anyopaque, path: []const u8, reason: context_contract.InstructionLoadReason, stamp: u64) bool {
    const state: *InstructionFilterState = @ptrCast(@alignCast(context));
    const lifecycle = state.lifecycle orelse return true;
    const runtime = lifecycle.user_hooks orelse return true;
    const session_id = lifecycle.scope.session_id;
    if (session_id) |id| {
        if (runtime.instructionDecision(id, path, stamp)) |allow| return allow;
    }
    const reason_name = @tagName(reason);
    if (!runtime.wants(.instructions_loaded, reason_name, lifecycle.trust_required)) return true;

    // The runtime's own allocator, the one its owner passed in at init: no global allocator.
    var arena_state = std.heap.ArenaAllocator.init(runtime.alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fields = [_]hooks_engine.Field{
        .{ .key = "file_path", .value = .{ .string = path } },
        .{ .key = "load_reason", .value = .{ .string = reason_name } },
    };
    const event: hooks_engine.Event = .{
        .name = .instructions_loaded,
        .scope = noModeScope(lifecycle),
        .match_value = reason_name,
        .fields = &fields,
    };
    const outcome = (runtime.dispatch(arena, event, lifecycle.trust_required, null) catch |err| {
        debug_trace.logf("hooks", "dropped InstructionsLoaded hooks for {s}: {s}; the file loads", .{ path, @errorName(err) });
        return true;
    }) orelse return true;
    for (outcome.notices) |notice| debug_trace.logf("hooks", "InstructionsLoaded notice: kind={s} bytes={d}", .{ @tagName(notice.kind), notice.text.len });
    const allow = outcome.decision != .deny;
    if (session_id) |id| {
        runtime.rememberInstructionDecision(id, path, stamp, allow) catch |err| {
            debug_trace.logf("hooks", "InstructionsLoaded decision not remembered for {s}: {s}", .{ path, @errorName(err) });
        };
    }
    return allow;
}

/// Runs the user's ConfigChange hooks before a setting changes during a session. It runs them
/// synchronously, because a refusal must come back before the change. Returns the refusal to show
/// when a hook refused the change, with the notices of the hooks that ran. A null refusal lets the
/// change go ahead.
pub fn configChange(
    lifecycle: runtime_lifecycle.LifecycleContext,
    arena: std.mem.Allocator,
    source: []const u8,
    key: []const u8,
    old_value: ?[]const u8,
    new_value: []const u8,
) ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    // A setting can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.config_change, source, lifecycle.trust_required)) return .{};

    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = if (old_value) |text| hooks_engine.Value{ .string = text } else hooks_engine.Value.null_value },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .setting);
}

/// Runs the user's PreModelSwitch hooks before the active model changes. A deny refuses the
/// change, and the returned refusal says why; a null refusal lets the change go ahead. The
/// notices of the hooks that ran come back with it.
pub fn preModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    const runtime = lifecycle.user_hooks orelse return .{};
    // A model can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.pre_model_switch, null, lifecycle.trust_required)) return .{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .pre_model_switch, &fields);
    return decideChange(runtime, arena, event, lifecycle.trust_required, null, .model);
}

/// The two fields a model-switch event carries: the model before the change and the model it selects.
fn modelSwitchFields(old_model: []const u8, new_model: []const u8) [2]hooks_engine.Field {
    return .{
        .{ .key = "old_model", .value = .{ .string = old_model } },
        .{ .key = "new_model", .value = .{ .string = new_model } },
    };
}

/// A model-switch event over `fields`, which the caller keeps alive while the event is used.
fn modelSwitchEvent(lifecycle: runtime_lifecycle.LifecycleContext, name: hooks_engine.EventName, fields: []const hooks_engine.Field) hooks_engine.Event {
    return .{ .name = name, .scope = noModeScope(lifecycle), .fields = fields };
}

/// What a ChangeDecision is about: a refusal names it, and the fallback text uses it when the reason cannot be written.
/// `observed` is an observe-only event (PostModelSwitch): it never refuses, so its refusal texts are never shown.
pub const ChangeKind = enum {
    setting,
    model,
    observed,

    fn subject(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "this setting change",
            .model, .observed => "the model change",
        };
    }

    fn fallbackRefusal(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "A hook refused this setting change.",
            .model, .observed => "A hook refused the model change.",
        };
    }

    fn stoppedLabel(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped",
            .model, .observed => "Model change stopped",
        };
    }

    fn fallbackStopped(self: ChangeKind) []const u8 {
        return switch (self) {
            .setting => "Setting change stopped: a hook changed since you trusted this folder.",
            .model, .observed => "Model change stopped: a hook changed since you trusted this folder.",
        };
    }
};

/// The one decision for a ConfigChange or PreModelSwitch event (R1.8). It runs the hooks that listen for `event`
/// with `cancel` (null when nothing can cancel it), and returns the refusal (null when no hook refused) and the
/// notices. The synchronous callers and the HookGate thread both call it, so they decide alike. A dispatch error
/// lets the change go ahead.
fn decideChange(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
    kind: ChangeKind,
) ChangeDecision {
    if (kind == .observed) return observeEvent(runtime, arena, event, trust_required, cancel);
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        debug_trace.logf("hooks", "dropped {s} hooks: {s}; the change goes ahead", .{ label, @errorName(err) });
        return .{};
    }) orelse return .{};
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    if (outcome.decision != .deny) return .{ .notices = notices };

    return .{ .refusal = changeRefusal(arena, kind, &outcome), .notices = notices };
}

/// Whether an enabled hook the person trusted, or one that changed since, listens for this event, so the change must
/// wait for its answer. It picks up an edited hook file first, as the synchronous paths do. False means no such hook
/// runs: the change applies at once.
pub fn wouldRunFor(lifecycle: runtime_lifecycle.LifecycleContext, name: hooks_engine.EventName, match_value: ?[]const u8) bool {
    if (comptime host_target.is_wasm) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    runtime.refresh();
    return runtime.hasTrustedMatch(name, match_value) catch |err| blk: {
        debug_trace.logf("hooks", "could not check for a {s} hook: {s}; the change waits for its answer", .{ name.fileName(), @errorName(err) });
        break :blk true;
    };
}

/// Starts the ConfigChange check for a setting change on `gate`, when a trusted hook would run for it.
/// Returns false when none would: the caller applies the change now. The gate copies the event, so the
/// caller's strings may go away once this returns. Errors when the gate cannot start.
pub fn beginConfigChange(
    gate: *HookGate,
    lifecycle: runtime_lifecycle.LifecycleContext,
    source: []const u8,
    key: []const u8,
    old_value: []const u8,
    new_value: []const u8,
) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .config_change, source)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = [_]hooks_engine.Field{
        .{ .key = "source", .value = .{ .string = source } },
        .{ .key = "key", .value = .{ .string = key } },
        .{ .key = "old_value", .value = .{ .string = old_value } },
        .{ .key = "new_value", .value = .{ .string = new_value } },
    };
    const event: hooks_engine.Event = .{
        .name = .config_change,
        .scope = noModeScope(lifecycle),
        .match_value = source,
        .fields = &fields,
    };
    try gate.start(runtime, .setting, event, lifecycle.trust_required);
    return true;
}

/// Copies every string an event borrows into `arena`, so the copy does not depend on the caller's memory.
fn copyEvent(arena: std.mem.Allocator, event: hooks_engine.Event) std.mem.Allocator.Error!hooks_engine.Event {
    const fields = try arena.alloc(hooks_engine.Field, event.fields.len);
    for (event.fields, fields) |source, *target| {
        target.* = .{ .key = try arena.dupe(u8, source.key), .value = try copyValue(arena, source.value) };
    }
    var scope = event.scope;
    scope.session_id = try dupeOptional(arena, event.scope.session_id);
    scope.chat_session_id = try dupeOptional(arena, event.scope.chat_session_id);
    scope.agent = try dupeOptional(arena, event.scope.agent);
    scope.cwd = try arena.dupe(u8, event.scope.cwd);
    scope.project_dir = try arena.dupe(u8, event.scope.project_dir);
    scope.permission_mode = try arena.dupe(u8, event.scope.permission_mode);
    scope.transcript_path = try dupeOptional(arena, event.scope.transcript_path);
    return .{
        .name = event.name,
        .scope = scope,
        .match_value = try dupeOptional(arena, event.match_value),
        .fields = fields,
    };
}

fn copyValue(arena: std.mem.Allocator, value: hooks_engine.Value) std.mem.Allocator.Error!hooks_engine.Value {
    return switch (value) {
        .string => |text| .{ .string = try arena.dupe(u8, text) },
        .json => |text| .{ .json = try arena.dupe(u8, text) },
        .boolean, .integer, .null_value => value,
    };
}

fn dupeOptional(arena: std.mem.Allocator, text: ?[]const u8) std.mem.Allocator.Error!?[]const u8 {
    const value = text orelse return null;
    return try arena.dupe(u8, value);
}

/// Runs one ConfigChange or PreModelSwitch decision on a thread, so the UI thread never waits for a hook (R2.1).
/// The hook adapter owns it. `start` copies the event into the gate's own arena, so the caller may reuse its buffers.
/// `requestCancel` sets the flag the hooks poll (R2.4). `take` returns the result once the task has finished, and
/// never waits for it. A gate cancelled while its task still runs stays open until the task ends, and the next
/// `take` frees it. `deinit` cancels and awaits a gate that is still open, for exit (R3.9).
pub const HookGate = struct {
    alloc: std.mem.Allocator,
    current: ?*Job = null,

    pub const Outcome = enum { allowed, refused, cancelled };

    /// A finished gate: what it decided, and the text it owns. `deinit` frees that text.
    pub const Result = struct {
        outcome: Outcome,
        /// The refusal text when a hook refused the change; null otherwise.
        refusal: ?[]const u8 = null,
        /// The notices of the hooks that ran, in order.
        notices: []const deps_mod.HookNotice = &.{},
        /// The framed context of an observe-only event, for the session's next turn. Null otherwise, and when cancelled.
        context: ?[]const u8 = null,
        arena: std.heap.ArenaAllocator,

        pub fn deinit(self: *Result) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };

    const Job = struct {
        runtime: *runtime_lifecycle.UserHooksRuntime,
        kind: ChangeKind,
        trust_required: bool,
        /// The copied event and the decision text. It goes to the Result when `take` returns.
        arena: std.heap.ArenaAllocator,
        event: hooks_engine.Event = undefined,
        decision: ChangeDecision = .{},
        cancel: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        /// The task that runs `run`. `take` and `deinit` await it.
        future: ?std.Io.Future(void) = null,

        fn run(self: *Job) void {
            defer self.done.store(true, .release);
            self.decision = decideChange(self.runtime, self.arena.allocator(), self.event, self.trust_required, &self.cancel, self.kind);
        }
    };

    /// Starts the decision as an `std.Io` task. `runtime` must outlive the gate: `take` or `deinit` must run before the runtime
    /// is freed. Returns error.HookGateBusy while another gate is open.
    pub fn start(self: *HookGate, runtime: *runtime_lifecycle.UserHooksRuntime, kind: ChangeKind, event: hooks_engine.Event, trust_required: bool) !void {
        if (self.current != null) return error.HookGateBusy;
        const job = try self.alloc.create(Job);
        errdefer self.alloc.destroy(job);
        job.* = .{ .runtime = runtime, .kind = kind, .trust_required = trust_required, .arena = std.heap.ArenaAllocator.init(self.alloc) };
        errdefer job.arena.deinit();
        job.event = try copyEvent(job.arena.allocator(), event);
        job.future = try io_mod.getIo().concurrent(Job.run, .{job});
        self.current = job;
    }

    /// The finished gate's result, or null while its task still runs or no gate is open. It awaits the task only
    /// once the task has finished, so this never waits on a hook.
    pub fn take(self: *HookGate) ?Result {
        const job = self.current orelse return null;
        if (!job.done.load(.acquire)) return null;
        if (job.future) |*future| future.await(io_mod.getIo());
        self.current = null;
        const outcome: Outcome = if (job.cancel.load(.acquire)) .cancelled else if (job.decision.refusal != null) .refused else .allowed;
        var context = job.decision.context;
        if (outcome == .cancelled and context != null) {
            debug_trace.logf("hooks", "dropped PostModelSwitch context: its check was cancelled", .{});
            context = null;
        }
        const result: Result = .{
            .outcome = outcome,
            .refusal = if (outcome == .refused) job.decision.refusal else null,
            .notices = job.decision.notices,
            .context = context,
            .arena = job.arena,
        };
        self.alloc.destroy(job);
        return result;
    }

    /// Asks the open decision to stop. The hooks stop within one poll, and the next `take` returns `cancelled`. It
    /// does not wait. Returns false, and sets nothing, when no gate is open or its decision has already finished: the
    /// decision then keeps its meaning, and the key does what it does otherwise.
    pub fn requestCancel(self: *HookGate) bool {
        const job = self.current orelse return false;
        if (job.done.load(.acquire)) return false;
        job.cancel.store(true, .seq_cst);
        return true;
    }

    /// Whether Esc can still stop the open gate: it is open and its decision has not finished. It agrees with
    /// `requestCancel`, so a finished gate is not active work while it waits for `take`.
    pub fn cancelable(self: *const HookGate) bool {
        const job = self.current orelse return false;
        return !job.done.load(.acquire);
    }

    /// Cancels and awaits an open gate, then frees it. The hooks stop within one poll, so exit does not wait on them.
    pub fn deinit(self: *HookGate) void {
        const job = self.current orelse return;
        job.cancel.store(true, .seq_cst);
        if (job.future) |*future| future.await(io_mod.getIo());
        job.arena.deinit();
        self.alloc.destroy(job);
        self.current = null;
    }
};

/// Runs the user's PostModelSwitch hooks after the active model changed, on the calling thread. Their context is
/// queued for the session's next turn, because the event cannot change the turn it follows. Returns the notices of
/// the hooks that ran. The UI path starts the same check on the hook gate instead (`beginPostModelSwitch`).
pub fn postModelSwitch(lifecycle: runtime_lifecycle.LifecycleContext, arena: std.mem.Allocator, old_model: []const u8, new_model: []const u8) []const deps_mod.HookNotice {
    if (comptime host_target.is_wasm) return &.{};
    const runtime = lifecycle.user_hooks orelse return &.{};
    // A model can change with no turn, so pick up an edited hook file first.
    runtime.refresh();
    if (!runtime.wants(.post_model_switch, null, lifecycle.trust_required)) return &.{};

    const fields = modelSwitchFields(old_model, new_model);
    const event = modelSwitchEvent(lifecycle, .post_model_switch, &fields);
    const decision = observeEvent(runtime, arena, event, lifecycle.trust_required, null);
    if (decision.context) |framed| queueObservedContext(runtime, lifecycle.scope.session_id, framed);
    return decision.notices;
}

/// Runs an observe-only event's hooks with `cancel` (null when nothing can cancel them). Nothing is refused. The
/// notices come back, and the context the hooks gave comes back framed for the session's next turn. A dispatch
/// error keeps no context and the notices of the hooks that ran.
fn observeEvent(
    runtime: *runtime_lifecycle.UserHooksRuntime,
    arena: std.mem.Allocator,
    event: hooks_engine.Event,
    trust_required: bool,
    cancel: ?*const std.atomic.Value(bool),
) ChangeDecision {
    const label = event.name.fileName();
    const outcome = (runtime.dispatch(arena, event, trust_required, cancel) catch |err| {
        debug_trace.logf("hooks", "dropped {s} hooks: {s}", .{ label, @errorName(err) });
        return .{};
    }) orelse return .{};
    for (outcome.notices) |notice| debug_trace.logf("hooks", "{s} notice: kind={s} bytes={d}", .{ label, @tagName(notice.kind), notice.text.len });
    const notices = decidedNotices(arena, outcome.notices);
    const text = outcome.additional_context orelse return .{ .notices = notices };
    const framed = frameContext(arena, label, null, text) catch |err| {
        debug_trace.logf("hooks", "dropped {s} context: {s}", .{ label, @errorName(err) });
        return .{ .notices = notices };
    };
    return .{ .notices = notices, .context = framed };
}

/// Queues the framed context of an observe-only event for the session's next turn. A context with no session id, or
/// one the runtime cannot keep, is traced. Its notices show either way.
pub fn queueObservedContext(runtime: *runtime_lifecycle.UserHooksRuntime, session_id: ?[]const u8, framed: []const u8) void {
    if (comptime host_target.is_wasm) return;
    const id = session_id orelse {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: the scope has no session id", .{});
        return;
    };
    runtime.queueSessionNote(id, framed) catch |err| {
        debug_trace.logf("hooks", "dropped PostModelSwitch context: {s}", .{@errorName(err)});
    };
}

/// Starts the PreModelSwitch check for a model change on `gate`, when a trusted hook would run for it. Returns false
/// when none would: the caller applies the change now. The gate copies the event, so the caller's strings may go away
/// once this returns. Errors when the gate cannot start.
pub fn beginPreModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .pre_model_switch, null)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .model, modelSwitchEvent(lifecycle, .pre_model_switch, &fields), lifecycle.trust_required);
    return true;
}

/// Starts the PostModelSwitch check for a model change that already applied, on `gate`, when a trusted hook would run
/// for it. The check is observe-only: its notices and context come back with the result. Returns false when no hook
/// would run. The gate copies the event, as `beginPreModelSwitch` describes.
pub fn beginPostModelSwitch(gate: *HookGate, lifecycle: runtime_lifecycle.LifecycleContext, old_model: []const u8, new_model: []const u8) !bool {
    if (comptime host_target.is_wasm) return false;
    if (!wouldRunFor(lifecycle, .post_model_switch, null)) return false;
    const runtime = lifecycle.user_hooks orelse return false;
    const fields = modelSwitchFields(old_model, new_model);
    try gate.start(runtime, .observed, modelSwitchEvent(lifecycle, .post_model_switch, &fields), lifecycle.trust_required);
    return true;
}

/// The note the model reads when a PermissionDenied hook allowed one retry of `tool`.
pub fn deniedRetryNote(arena: std.mem.Allocator, tool: []const u8) ![]u8 {
    return frameContext(arena, "PermissionDenied", tool, "A user hook allows one retry of this denied call. Try it again only if a change makes it safe.");
}

/// Rewrites a toolbox run's outer arguments so its `arguments` key holds `updated`.
fn toolboxWithArguments(arena: std.mem.Allocator, outer_json: []const u8, updated: []const u8) std.mem.Allocator.Error![]const u8 {
    var outer = std.json.parseFromSliceLeaky(std.json.Value, arena, outer_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
            return outer_json;
        },
    };
    if (outer != .object) {
        debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
        return outer_json;
    }
    // A carried call takes one level less than a direct call, so the wrapped arguments still fit Stringify.
    if (json_depth.exceedsDepth(updated, json_depth.stringify_max_depth - 1)) {
        debug_trace.logf("hooks", "could not rewrite toolbox arguments: the hook's input nests too deeply; the call runs with the hook's input", .{});
        return outer_json;
    }
    const updated_value = std.json.parseFromSliceLeaky(std.json.Value, arena, updated, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            debug_trace.logf("hooks", "could not rewrite toolbox arguments; the call runs with the hook's input", .{});
            return outer_json;
        },
    };
    try outer.object.put(arena, "arguments", updated_value);
    return std.json.Stringify.valueAlloc(arena, outer, .{});
}

fn surfaceOf(lifecycle: runtime_lifecycle.LifecycleContext) hooks_engine.Surface {
    return switch (lifecycle.scope.kind) {
        .interactive => .interactive,
        .ask => .ask,
        .acp => if (lifecycle.libfx) .libfx else .acp,
        .subagent => .subagent,
    };
}

/// What a ConfigChange or PreModelSwitch hook decided, and the notices its hooks gave. The refusal
/// and the notices are allocated with the call's arena.
pub const ChangeDecision = struct {
    /// The refusal text when a hook denied the change; null lets the change go ahead.
    refusal: ?[]const u8 = null,
    /// The notices of the hooks that ran, in order. Empty when none spoke.
    notices: []const deps_mod.HookNotice = &.{},
    /// The context an observe-only event gave, framed for the session's next turn; null when none did.
    context: ?[]const u8 = null,
};

/// The notice type that settings and model hooks return with their decision.
pub const HookNotice = deps_mod.HookNotice;

/// The notices of a settings or model hook, with the text and tone a turn's notice has. A notice
/// that cannot be built or stored is traced and skipped. Allocated with `arena`.
fn decidedNotices(arena: std.mem.Allocator, notices: []const hooks_engine.answer.Notice) []const deps_mod.HookNotice {
    var out: std.ArrayList(deps_mod.HookNotice) = .empty;
    for (notices) |notice| {
        const text = noticeText(arena, notice) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
            continue;
        };
        out.append(arena, .{ .tone = hookNoticeTone(notice.kind), .text = text }) catch |err| {
            debug_trace.logf("hooks", "dropped hook notice: {s}", .{@errorName(err)});
        };
    }
    return out.toOwnedSlice(arena) catch |err| {
        debug_trace.logf("hooks", "dropped hook notices: {s}", .{@errorName(err)});
        return &.{};
    };
}

/// The text a person reads for a hook notice. Hook text is escaped here, where the notice is built (R4.6),
/// so every consumer (the screen, `fx ask`, ACP) gets safe text and must not escape it again.
/// Allocated with `arena`.
fn noticeText(arena: std.mem.Allocator, notice: hooks_engine.answer.Notice) std.mem.Allocator.Error![]u8 {
    return switch (notice.kind) {
        .message => arena.print("Hook {f}: {f}", .{ text_utils.terminalSafe(notice.hook_id), text_utils.terminalSafe(notice.text) }),
        else => arena.print("Hook {f}", .{text_utils.terminalSafe(notice.text)}),
    };
}

/// The tone a hook notice shows with: a failure, a dropped answer, or a hook whose file changed is a warning, a
/// message or a cut is neutral.
fn hookNoticeTone(kind: hooks_engine.answer.NoticeKind) deps_mod.HookNoticeTone {
    return switch (kind) {
        .failure, .dropped, .changed => .warning,
        .message, .cut => .neutral,
    };
}

/// How the person trusts a folder on a surface, as the held-hooks notice says it: `/trust` in the interactive shell,
/// `fx hook trust` in the folder elsewhere.
const TrustHint = enum { slash_command, command_in_folder };

/// The trust hint for `surface`, or null when the surface is not told (a subagent, libfx).
fn trustHint(surface: hooks_engine.Surface) ?TrustHint {
    return switch (surface) {
        .interactive => .slash_command,
        .ask, .acp => .command_in_folder,
        .libfx, .subagent => null,
    };
}

/// The held-hooks notices of one turn: the hook files that wait for trust, and those that changed. Allocated with the
/// caller's arena.
const HeldNotices = struct {
    waiting: ?[]const u8 = null,
    changed: ?[]const u8 = null,

    /// A key that names both notices, so a session is told again only when they change. 0 when there is none.
    fn key(self: HeldNotices) u64 {
        if (self.waiting == null and self.changed == null) return 0;
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(self.waiting orelse "");
        hasher.update("\x00");
        hasher.update(self.changed orelse "");
        return hasher.final() | 1;
    }
};

/// The notices for `held`, worded for `hint`. Paths are outside text, so they are escaped here (R4.6). Allocated with
/// `arena`.
fn heldNotices(arena: std.mem.Allocator, held: hooks_host.Held, hint: TrustHint, folder: []const u8) std.mem.Allocator.Error!HeldNotices {
    var notices: HeldNotices = .{};
    if (held.waiting_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        if (held.waiting_hooks == 1) {
            w.writeAll("This folder has 1 hook (") catch return error.OutOfMemory;
        } else {
            fmt_rt.print(w, "This folder has {d} hooks (", .{held.waiting_hooks}) catch return error.OutOfMemory;
        }
        writeFileList(w, held.waiting_files) catch return error.OutOfMemory;
        w.writeAll(if (held.waiting_hooks == 1) "). It doesn't run until you trust this folder" else "). They don't run until you trust this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust.") catch return error.OutOfMemory;
        notices.waiting = out.written();
    }
    if (held.changed_files.len > 0) {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        w.writeAll("Hooks in ") catch return error.OutOfMemory;
        writeFileList(w, held.changed_files) catch return error.OutOfMemory;
        w.writeAll(" changed since you trusted this folder") catch return error.OutOfMemory;
        writeTrustHint(w, hint, folder, ". Run /trust to review them.") catch return error.OutOfMemory;
        notices.changed = out.written();
    }
    return notices;
}

fn writeFileList(w: *std.Io.Writer, files: []const []const u8) std.Io.Writer.Error!void {
    for (files, 0..) |file, index| {
        if (index > 0) try w.writeAll(", ");
        try w.print("{f}", .{text_utils.terminalSafe(file)});
    }
}

fn writeTrustHint(w: *std.Io.Writer, hint: TrustHint, folder: []const u8, slash_ending: []const u8) std.Io.Writer.Error!void {
    switch (hint) {
        .slash_command => try w.writeAll(slash_ending),
        .command_in_folder => try w.print(": run fx hook trust in {f}.", .{text_utils.terminalSafe(folder)}),
    }
}

const HookFixtures = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,
    env: std.process.Environ.Map,

    fn init(alloc: std.mem.Allocator) !HookFixtures {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home/.fx");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        errdefer alloc.free(workspace);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        return .{ .tmp = tmp, .home = home, .workspace = workspace, .env = env };
    }

    fn deinit(self: *HookFixtures, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.env.deinit();
        self.tmp.cleanup();
        self.* = undefined;
    }
};
