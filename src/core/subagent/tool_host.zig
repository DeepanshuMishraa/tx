const std = @import("std");
const execution_observation = @import("../agent/runtime/observation.zig");
const runtime_execution_memory = @import("../agent/runtime/execution_memory.zig");
const approval_registry = @import("approval_registry.zig");
const reports = @import("reports.zig");
const authority = @import("authority.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const execution = @import("execution.zig");
const managed_owner = @import("managed_owner.zig");
const session_adapter = @import("../session/session_adapter.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const live_metrics = @import("live_metrics.zig");
const activity_status = @import("../output/activity_status.zig");
const quiet_notice = @import("../execution/quiet_notice.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const model_contract = @import("model_contract.zig");
const refusal = @import("refusal.zig");
const start_test_controls = @import("start_test_controls.zig");
const end_test_controls = @import("end_test_controls.zig");
const close_test_controls = @import("close_test_controls.zig");
const publish_test_controls = @import("publish_test_controls.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const testing_event = @import("../shared/testing_event.zig");
const profiles = @import("../profiles/profiles.zig");
const started_with_mod = @import("../profiles/started_with.zig");
const mcp_access = @import("../mcp/access_policy.zig");
const mode_registry = @import("../modes/mode_registry.zig");
const model_provider = @import("../config/model_provider.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const session_store = @import("../session/session_store.zig");
const tool_set_contract = @import("../tooling/tool_set.zig");
const toolbox_core = @import("../tooling/toolbox.zig");
const types = @import("../shared/types.zig");
const usage_ledger = @import("usage_ledger.zig");

const Allocator = std.mem.Allocator;

/// Who wrote the mail that ended a `wait`.
const MailSenders = std.EnumSet(types.MessageAuthor);

/// When the model reads the mail that ended a `wait`: right after the result,
/// when it joined the running turn, or in the next turn.
const MailRead = enum { this_turn, next_turn };

const sender_sentences = std.EnumArray(types.MessageAuthor, []const u8).init(.{
    .user = "The user sent a message.",
    .parent = "The agent that started you sent a message.",
    .child = "A report or message arrived.",
});
const reads_now_one = "It follows this result.";
const reads_now_several = "They follow this result.";
const reads_next_one = "It starts your next turn once this one ends, so end your turn to read it.";
const reads_next_several = "They start your next turn once this one ends, so end your turn to read them.";
const answer_user_first = "Answer the user in text first, then call wait again if you still need a report.";
/// What `wait` says when no report or message can still reach its caller.
const nothing_can_arrive = "No subagent is working and no message is waiting, so no report or message will arrive. If shell returned running, call shell with action interact and the session_id from that result. Otherwise continue, or end your turn.";
const answer_owed = "You have not answered the user's message yet, so wait returned at once. " ++ answer_user_first;
/// How the result of a `wait` held back for the user's answer starts, as
/// `encodeManaged` writes it.
const held_wait_prefix = "{\"ok\":true,\"result\":\"" ++ answer_owed ++ "\"";

/// What `wait` says about the mail that ended it: who sent it, when the
/// model reads it, that a user's message needs an answer before the next
/// wait, and when no subagent sent any. The user's words must not read as a
/// subagent's report, or the model looks for a report that never came instead
/// of answering the user. The caller owns the result.
fn mailArrivedText(alloc: Allocator, senders: MailSenders, read: MailRead) ![]u8 {
    // The queue can empty between the wake and this read, when a stop drops
    // what waited; then say what `wait` said before it named senders.
    const named: MailSenders = if (senders.count() == 0) .initOne(.child) else senders;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    var authors = named.iterator();
    while (authors.next()) |author| {
        try text.appendSlice(alloc, sender_sentences.get(author));
        try text.append(alloc, ' ');
    }
    const several = named.count() > 1;
    try text.appendSlice(alloc, switch (read) {
        .this_turn => if (several) reads_now_several else reads_now_one,
        .next_turn => if (several) reads_next_several else reads_next_one,
    });
    if (read == .this_turn and named.contains(.user)) {
        try text.append(alloc, ' ');
        try text.appendSlice(alloc, answer_user_first);
    }
    if (!named.contains(.child)) try text.appendSlice(alloc, " No subagent report arrived.");
    return text.toOwnedSlice(alloc);
}

/// Whether the user's latest steering in `turn_messages` has no answer yet:
/// no reply with visible text came after it, and no model step has followed
/// the result of a `wait` fx held back for it. fx knows that result by its
/// own record, `held_wait_id`, since a tool result's words alone are data
/// (R4.4). So every `wait` is held back until the model writes visible text
/// or a model step follows a held result, whether a step's calls run one by
/// one or together. After fx resumes an interrupted session it has no
/// record, so it can hold back once more.
fn userAnswerOwed(turn_messages: []const types.ChatMessage, held_wait_id: ?[]const u8) bool {
    var replied_since = false;
    var index = turn_messages.len;
    while (index > 0) {
        index -= 1;
        const message = turn_messages[index];
        switch (message.role) {
            .assistant => {
                if (std.mem.trim(u8, message.content orelse "", " \t\r\n").len > 0) return false;
                replied_since = true;
            },
            .tool => if (replied_since and isHeldWait(message, held_wait_id)) return false,
            .user => if (runtime_execution_memory.isUserSteering(message)) return true,
            else => {},
        }
    }
    return false;
}

/// Whether a tool result is the `wait` fx held back: the call fx recorded,
/// `subagent`'s own or one toolbox carried, which keeps the call's id, and
/// the held result itself, since a provider can reuse an id in a later step.
fn isHeldWait(message: types.ChatMessage, held_wait_id: ?[]const u8) bool {
    const held = held_wait_id orelse return false;
    const id = message.tool_call_id orelse return false;
    if (!std.mem.eql(u8, id, held)) return false;
    return std.mem.startsWith(u8, message.content orelse "", held_wait_prefix);
}

/// Bounds how long a parent wait takes to observe cancellation or steering,
/// and how long the polling loops take to see a child change. The terminal
/// result wait also wakes on child state changes. Status publishing is rate
/// limited separately, so a short pulse only adds cheap wakeups.
pub const Defaults = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    conversation_language: session.ConversationLanguage,
};

pub const ChildRunner = struct {
    context: ?*anyopaque = null,
    /// Where the host runs each child turn on a child agent of its own:
    /// binds the run's turn to that agent's worker before it starts.
    bind_fn: ?*const fn (
        ?*anyopaque,
        *execution.TurnContext,
        *std.atomic.Value(bool),
    ) execution.ServiceError!void = null,
    run_fn: *const fn (
        ?*anyopaque,
        *execution.TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) execution.ServiceError!execution.RunOutcome = unavailableChildRun,
    /// Whether fx waits to restart for an upgrade, so no subagent takes a
    /// message. Read on the parent's thread.
    restart_waits_fn: ?*const fn (?*anyopaque) bool = null,
};

fn unavailableChildRun(
    _: ?*anyopaque,
    _: *execution.TurnContext,
    _: domain.QueuedMessage,
    _: domain.AdmissionSnapshot,
    _: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    return error.ProviderFailed;
}

/// fx's note from a subagent whose command crossed the quiet limit, as its
/// parent reads it. `command` is already one terminal-safe line.
fn quietNoteText(
    writer: *std.Io.Writer,
    command: []const u8,
    quiet_ms: u64,
    activity: quiet_notice.Activity,
) std.Io.Writer.Error!void {
    try writer.print("fx: my command `{s}` has had no output for ", .{command});
    try activity_status.writeElapsed(writer, @intCast(quiet_ms / std.time.ms_per_s));
    if (quiet_notice.activityDetail(activity)) |detail| {
        try writer.print(", {s}. Message me to check on it, or stop me.", .{detail});
    } else {
        try writer.writeAll(". It may still be working, or it may be hung. Message me to check on it, or stop me.");
    }
}

/// Delivers a child's report to the agent that owns this host. Each runtime
/// supplies its own, since only it can build that agent's next turn: the
/// report joins a running turn, or wakes the idle agent with the user's last
/// request as root context. It never interrupts the model.
pub const ReportSink = struct {
    context: ?*anyopaque = null,
    /// Called with the host the delivery comes from. It never blocks: the
    /// runtime copies what it keeps and delivers it later.
    post_fn: *const fn (?*anyopaque, *Runtime, Delivery) PostReportError!void,
    /// Whether mail this runtime took is still on its way to the worker of
    /// the agent that owns the host, called on that agent's thread. Null
    /// when `post_fn` queues mail on the worker before it returns.
    mail_waiting_fn: ?*const fn (?*anyopaque, *Runtime) bool = null,

    pub fn post(self: ReportSink, host: *Runtime, delivery: Delivery) PostReportError!void {
        return self.post_fn(self.context, host, delivery);
    }

    pub fn mailWaiting(self: ReportSink, host: *Runtime) bool {
        const waiting = self.mail_waiting_fn orelse return false;
        return waiting(self.context, host);
    }
};

/// What a host hands its runtime to deliver, borrowed for the call.
pub const Delivery = union(enum) {
    /// A child's report, for the agent that owns the host.
    report: reports.Report,
    /// A subagent's message to its parent.
    message: reports.Message,
};

/// `QueueFull`: the receiving agent's queue already holds
/// `agent_frame.queue_cap` messages from other agents. Only a message is
/// refused this way, never a report.
/// `ReceiverRestarting`: the receiving agent stops its turn for fx's restart
/// and takes no message before fx exits; the sender puts it in its report.
pub const PostReportError = error{ OutOfMemory, AgentGone, QueueFull, ReceiverRestarting };

pub const ProgressSink = struct {
    context: *anyopaque,
    publish_fn: *const fn (*anyopaque, types.SubagentStatus) void,

    pub fn publish(self: ProgressSink, status: types.SubagentStatus) void {
        self.publish_fn(self.context, status);
    }
};

/// Resolves a creation-time model override against the host's model catalog.
/// Returned slices are allocated from the passed allocator and must remain
/// valid for the duration of the `executeManaged` call.
pub const ModelOverrideResolver = struct {
    context: ?*anyopaque = null,
    resolve_fn: *const fn (
        ?*anyopaque,
        Allocator,
        []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch,

    pub fn resolve(
        self: ModelOverrideResolver,
        alloc: Allocator,
        raw_model: []const u8,
    ) Allocator.Error!model_contract.ModelCatalogMatch {
        return self.resolve_fn(self.context, alloc, raw_model);
    }
};

/// Checks a subagent's waiting call as if the parent made it, under the
/// parent's own permission mode, rules, grants, reviewer and prompter.
/// Null means allowed; otherwise the reason it was refused, owned by `arena`.
pub const ApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, types.ToolCall) anyerror!?[]const u8,
};

/// Checks an unanswered subagent approval request against the host's
/// permission path (`agent` is the child's name or id for the card).
/// Null means allowed; otherwise the denial reason, owned by `arena`.
pub const UnansweredApprovalCheck = struct {
    context: *anyopaque,
    check_fn: *const fn (*anyopaque, Allocator, []const u8, types.ToolCall) anyerror!?[]const u8,
};

/// What a child reads when an ACP prompt is cancelled while asking the
/// person about an approval main's turn left unanswered.
const unanswered_cancelled_approval_feedback = "The prompt was cancelled before this request was answered.";

/// What a child reads when main's own check could not be made (R4.2).
const unchecked_approval_feedback = "fx could not check this request against your parent's permissions, so it was refused.";

/// What a subagent reads when its parent stopped it before answering.
const stopped_approval_feedback = "Your parent stopped you before answering this request. Do not retry it.";

/// What a subagent reads when its parent closed it before answering.
const parent_closed_approval_feedback = "Your parent closed you before answering this request. Do not retry it.";

/// What a subagent reads when the person closed it before its request was answered.
const user_closed_approval_feedback = "The person closed you before this request was answered. Do not retry it.";

/// What a child reads when fx ask refuses a request main left unanswered.
const unanswered_approval_feedback = "Your parent ended its turn without answering, so this request was refused.";

pub const ExecuteOptions = struct {
    observer: ?*execution_observation.Observer = null,
    caller_id: []const u8,
    invocation_id: []const u8,
    parent_permission_mode: types.PermissionMode = .yolo,
    root_user_intent_context: []const u8 = "",
    root_user_messages: []const []const u8 = &.{},
    root_user_evidence_complete: bool = false,
    defaults: Defaults,
    max_result_bytes: usize,
    timestamp_ms: i64,
    identity_epoch: u64 = 0,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// The caller's own worker, which `wait` blocks on.
    caller_worker: ?*worker_runtime.WorkerRuntime = null,
    /// The caller's turn so far, oldest first, ending with the reply that
    /// made this call. `wait` reads it for a user message with no answer.
    turn_messages: []const types.ChatMessage = &.{},
    /// Checks a subagent's waiting call as the caller's own, for `approve`.
    approval_check: ?ApprovalCheck = null,
    progress: ?ProgressSink = null,
    model_capability_resolver: ?model_capabilities.Resolver = null,
    model_override_resolver: ?ModelOverrideResolver = null,
};

pub const ManagedExecutionResult = struct {
    pending: bool = false,
    success: bool,
    body: []u8,
    /// The final status model is owned by the result allocator.
    final_status: ?types.SubagentStatus = null,
    /// The message made a new subagent, for its row (D101). The model's
    /// `body` does not change with it.
    started: bool = false,
};

pub const Runtime = struct {
    alloc: Allocator,
    /// The parent's children, borrowed until deinit (D22).
    children: *child_state.V2Children,
    root_id: []u8,
    host_authority: authority.HostResolver,
    child_runner: ChildRunner,
    /// Where this host's children report, set by its runtime.
    report_sink: ?ReportSink = null,
    approvals: approval_registry.Registry,
    authority_resolver: authority.Resolver,
    /// The profile each child started in, for its authority and prompt.
    profile_cache: ?authority.ProfileCache = null,
    managed: managed_owner.Owner,
    /// Guards admission, `pending`, and `busy`. Taken before the registry's
    /// lock and before the managed owner's.
    admission_mutex: std.Io.Mutex = .init,
    /// Messages for busy children, in the order they were sent.
    pending: std.ArrayList(Pending) = .empty,
    /// The children whose slot is running their work, between works too.
    busy: std.ArrayList([]u8) = .empty,
    /// Broadcast under `admission_mutex` when `busy` and `pending` become
    /// empty (`wakeIfQuietLocked`), which wakes `waitQuiet`.
    quiet_changed: std.Io.Condition = .init,
    /// Signaled under `admission_mutex` when `closing` marks a child settling
    /// or drops it, the two states a close's wait looks for.
    closing_changed: std.Io.Condition = .init,
    /// The tool call that sent each work still running or waiting, so its
    /// report can point back at it. Guarded by `admission_mutex`.
    work_calls: std.ArrayList(WorkCall) = .empty,
    /// Children the user stopped on their own screen, with how many of the
    /// parent's messages waiting for them the stop dropped, until the
    /// stopped work's report or notice says so (`userStopped`).
    user_dropped: std.ArrayList(UserDrop) = .empty,
    /// The names of subagents the user closed, until main's message starts
    /// a new one under the name: main's status lists them, and that message
    /// says so, since the new one has none of the old one's history. Under
    /// `admission_mutex`.
    user_closed: std.ArrayList([]u8) = .empty,
    /// Children working on a turn their parent didn't start, as a work in
    /// the parent's log (`beginTurnWork`): the user's, typed on the child's
    /// screen, or one its own child's report woke.
    turn_works: std.ArrayList(TurnWork) = .empty,
    /// Children being closed for good (`closeChild`), until their close is
    /// written (`settleClose`) or its write fails: the list, the trace, and
    /// message admission all treat each as closing for that whole time
    /// (`tests/tla/subagent/StopMessage.tla` ClosingHoldsNothing). Guarded by
    /// `admission_mutex`.
    closing: std.ArrayList(Closing) = .empty,
    /// Children closed or closing whose agents the app has not yet dropped
    /// (`takeClosed`). Guarded by `admission_mutex`.
    closed_unseen: std.ArrayList([]u8) = .empty,
    /// Whether `closed_unseen` holds a child, read without the lock.
    closed_waiting: std.atomic.Value(bool) = .init(false),
    test_batch_roster_error: if (@import("builtin").is_test) ?anyerror else void = if (@import("builtin").is_test) null else {},
    /// Continuations `continueYieldedWorks` saved whose slots have not
    /// started yet, until `startHeldContinues`. Guarded by `admission_mutex`.
    held_continues: std.ArrayList(HeldContinue) = .empty,
    /// Whether `held_continues` holds one, read without the lock.
    continues_held: std.atomic.Value(bool) = .init(false),
    /// Messages waiting for a starting work's turn to begin. A close of
    /// their child marks them, so the message is refused instead of
    /// outliving the close. Guarded by `admission_mutex`.
    start_waits: std.ArrayList(*StartWait) = .empty,
    waiter_mutex: std.Io.Mutex = .init,
    /// The owner's worker while it waits in `wait`.
    waiter: ?*worker_runtime.WorkerRuntime = null,
    /// The id of the last `wait` call held back for the user's answer
    /// (`holdForUserAnswer`). Owned; guarded by `waiter_mutex`.
    held_wait_id: ?[]u8 = null,
    /// Whether this host's owner is itself a subagent, so a message to its
    /// parent has somewhere to go. Set by its runtime.
    owner_has_parent: bool = false,
    /// `teamNote`'s copy for the owner's turn `team_turn`, null when it
    /// had no subagents. Under `team_mutex`. Owned.
    team_note: ?[]u8 = null,
    team_turn: u64 = 0,
    team_mutex: std.Io.Mutex = .init,
    /// What each child that worked used since `trackUsage`, for a run that
    /// reports it (`fx ask --json`). Off for every other host. Guards itself.
    usage_ledger: usage_ledger.Ledger = .{},

    /// A host over a parent whose children live in its log (D22), returned
    /// only after abandoned child work has been recovered. Borrows
    /// `children` and the callback contexts until deinit; the parent stays
    /// open until then (`tests/tla/session_manager/Wiring.tla`
    /// ParentOutlivesChildren).
    pub fn create(
        alloc: Allocator,
        children: *child_state.V2Children,
        host_authority: authority.HostResolver,
        child_runner: ChildRunner,
    ) !*Runtime {
        const root_id = children.parent.id();
        try domain.validateId(root_id);
        const runtime = try alloc.create(Runtime);
        errdefer alloc.destroy(runtime);
        const owned_root = try alloc.dupe(u8, root_id);
        errdefer alloc.free(owned_root);
        runtime.* = .{
            .alloc = alloc,
            .children = children,
            .root_id = owned_root,
            .host_authority = host_authority,
            .child_runner = child_runner,
            .approvals = undefined,
            .authority_resolver = undefined,
            .managed = undefined,
        };
        runtime.approvals = .{
            .alloc = alloc,
        };
        // The session's own workspace, not the process's: an ACP session can be bound to another.
        runtime.profile_cache = .{ .alloc = alloc, .roots = .{ .home = io_mod.homeDir(), .workspace_root = children.workspace } };
        runtime.authority_resolver = .{
            .children = children,
            .root_id = runtime.root_id,
            .host = host_authority,
            .profiles = &runtime.profile_cache.?,
        };
        runtime.managed = runtime.managedOwnerValue();
        runtime.managed.on_end = .{ .context = runtime, .end_fn = workEnded };
        errdefer runtime.approvals.deinit();
        errdefer runtime.managed.deinit();
        try runtime.managed.recoverInterrupted();
        return runtime;
    }

    pub fn deinit(self: *Runtime) void {
        self.managed.deinit();
        if (self.team_note) |note| self.alloc.free(note);
        for (self.pending.items) |*item| {
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ item.child_id, item.work.id });
            item.deinit(self.alloc);
        }
        self.pending.deinit(self.alloc);
        for (self.busy.items) |id| self.alloc.free(id);
        self.busy.deinit(self.alloc);
        for (self.work_calls.items) |*call| call.deinit(self.alloc);
        self.work_calls.deinit(self.alloc);
        for (self.user_dropped.items) |drop| self.alloc.free(drop.child_id);
        self.user_dropped.deinit(self.alloc);
        for (self.user_closed.items) |name| self.alloc.free(name);
        self.user_closed.deinit(self.alloc);
        for (self.turn_works.items) |*work| work.deinit(self.alloc);
        self.turn_works.deinit(self.alloc);
        for (self.closing.items) |entry| {
            debug_trace.eventf("mailbox", "close_dropped", .{}, "child={s} reason=host_closed", .{entry.id});
            self.alloc.free(entry.id);
        }
        self.closing.deinit(self.alloc);
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.deinit(self.alloc);
        // Its work stays open in the log: the next open ends it interrupted
        // (D1) and continues the yielded turn again.
        for (self.held_continues.items) |*held| {
            debug_trace.eventf("mailbox", "continue_dropped", .{}, "child={s} work_id={s} reason=host_closed", .{ held.child_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.deinit(self.alloc);
        self.start_waits.deinit(self.alloc);
        if (self.held_wait_id) |id| self.alloc.free(id);
        self.usage_ledger.deinit(self.alloc);
        self.approvals.deinit();
        if (self.profile_cache) |*cache| cache.deinit();
        self.alloc.free(self.root_id);
        const alloc = self.alloc;
        self.* = undefined;
        alloc.destroy(self);
    }

    /// Points the host's callbacks, its child runner and its report sink,
    /// at a host context that moved; the children stay as they are. A sink
    /// left on the old context would post into memory no longer in use.
    /// `/close` is closing the tree this host belongs to: its subagents'
    /// works that end from now on owe no report. Call before their turns
    /// are cancelled.
    pub fn closeTree(self: *Runtime) void {
        self.managed.closeTree();
        debug_trace.eventf("mailbox", "tree_closed", .{}, "owner={s}", .{self.ownerName()});
    }

    /// Starts keeping what each child that works uses (`usage_ledger.zig`).
    /// Call before any child runs, from the command that reports it.
    pub fn trackUsage(self: *Runtime) void {
        self.usage_ledger.enable();
    }

    /// Child `child_id` opened a turn, so it did work in this run. Called from
    /// the thread that runs it.
    pub fn noteChildTurnStarted(self: *Runtime, child_id: []const u8, name: ?[]const u8) Allocator.Error!void {
        try self.usage_ledger.begin(self.alloc, child_id, name);
    }

    /// One reply of child `child_id` used `usage`. Called from the thread that
    /// runs it, so the count is right whether the turn ends well or is stopped.
    pub fn noteChildUsage(self: *Runtime, child_id: []const u8, usage: types.Usage) void {
        self.usage_ledger.add(child_id, usage);
    }

    /// What each child that worked used since `trackUsage`, in the order each
    /// first ran: a copy that the caller frees with `usage_ledger.freeEntries`.
    /// It is safe at any time; a child still at work adds to the ledger, not
    /// to the copy.
    pub fn usageSnapshot(self: *Runtime, alloc: Allocator) Allocator.Error![]usage_ledger.Entry {
        return self.usage_ledger.snapshot(alloc);
    }

    /// Ends the turns of the children that wait on an approval, as a quit
    /// ends them: each work ends interrupted and owes its report, which the
    /// sink posts. The other children go on. Returns how many turns it ended.
    /// For a host whose approvals reach no one, so none waits for ever.
    pub fn interruptApprovalWaits(self: *Runtime) usize {
        const count = self.managed.interruptApprovalWaits();
        debug_trace.eventf("mailbox", "approval_waits_interrupted", .{}, "owner={s} count={d}", .{ self.ownerName(), count });
        return count;
    }

    pub fn rebindHost(
        self: *Runtime,
        host_context: ?*anyopaque,
        host_authority: authority.HostResolver,
    ) void {
        self.host_authority = host_authority;
        self.child_runner.context = host_context;
        if (self.report_sink) |*sink| sink.context = host_context;
        self.authority_resolver.children = self.children;
        self.authority_resolver.root_id = self.root_id;
        self.authority_resolver.host = host_authority;
        self.managed.children = self.children;
        self.managed.state_store.children = self.children;
        self.managed.services.context = self;
        self.managed.on_end = .{ .context = self, .end_fn = workEnded };
        self.managed.authority_resolver = &self.authority_resolver;
        self.managed.approvals = &self.approvals;
        self.managed.approval_note = .{ .context = self, .note_fn = noteApprovalHook };
    }

    /// Opens child `child_id`'s session for its own agent to hold, as main
    /// holds its own. The caller owns it.
    pub fn openChildSession(self: *Runtime, child_id: []const u8) !*session_adapter.Session {
        return managed_owner.openChildForAgent(&self.managed, child_id);
    }

    pub const ChildListing = struct {
        id: []u8,
        /// The name its parent gave it, or empty for a one-off.
        name: []u8,
        /// The profile it runs in. One started before subagents had a
        /// profile of their own runs as main.
        profile: []u8,
        /// What it is for (`Child.purpose`), or empty when it has none.
        purpose: []u8,
        /// How its last finished work ended, or null before it has finished
        /// one. Saved with the child, so a restart keeps it.
        last_outcome: ?child_state.Outcome = null,
    };

    /// The root's subagents in the order they started, after a restart too.
    /// Free with `freeChildListing`.
    pub fn listChildren(self: *Runtime, alloc: Allocator) ![]ChildListing {
        // Admission before the registry, as everywhere in this host.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        // One closing is gone for the list already.
        var count: usize = 0;
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) == null) count += 1;
        }
        const listing = try alloc.alloc(ChildListing, count);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeListed(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            if (self.closingIndexLocked(child.id) != null) continue;
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const name = try alloc.dupe(u8, child.agentName() orelse "");
            errdefer alloc.free(name);
            const profile = try alloc.dupe(u8, child.profile orelse profiles.main_name);
            errdefer alloc.free(profile);
            listing[filled] = .{
                .id = id,
                .name = name,
                .profile = profile,
                .purpose = try alloc.dupe(u8, child.purpose orelse ""),
                .last_outcome = child.last_outcome,
            };
            filled += 1;
        }
        return listing;
    }

    pub fn freeChildListing(alloc: Allocator, listing: []ChildListing) void {
        for (listing) |entry| freeListed(alloc, entry);
        alloc.free(listing);
    }

    fn freeListed(alloc: Allocator, entry: ChildListing) void {
        alloc.free(entry.id);
        alloc.free(entry.name);
        alloc.free(entry.profile);
        alloc.free(entry.purpose);
    }

    /// What `/trace` says of one subagent from the registry.
    pub const TraceChild = struct {
        id: []u8,
        phase: child_state.Phase,
        /// How its last piece of work ended, or null before its first ends.
        last_outcome: ?child_state.Outcome,
        /// Why that work failed, or empty.
        last_failure: []u8,
        /// Whether `/close` is closing it.
        closing: bool,
    };

    /// Every subagent of the root, with its work phase and last outcome,
    /// one that is closing too. `alloc` owns the listing: `/trace` passes an
    /// arena, and this file's tests free it with `freeTraceChildren`.
    pub fn traceChildren(self: *Runtime, alloc: Allocator) ![]TraceChild {
        // Admission before the registry, as everywhere in this host.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        const listing = try alloc.alloc(TraceChild, registry.children.len);
        var filled: usize = 0;
        errdefer {
            for (listing[0..filled]) |entry| freeTraced(alloc, entry);
            alloc.free(listing);
        }
        for (registry.children) |child| {
            const id = try alloc.dupe(u8, child.id);
            errdefer alloc.free(id);
            const failure = if (child.last_failure) |*diagnostic| diagnostic.view() else "";
            listing[filled] = .{
                .id = id,
                .phase = child.phase,
                .last_outcome = child.last_outcome,
                .last_failure = try alloc.dupe(u8, failure),
                .closing = self.closingIndexLocked(child.id) != null,
            };
            filled += 1;
        }
        return listing;
    }

    fn freeTraced(alloc: Allocator, entry: TraceChild) void {
        alloc.free(entry.id);
        alloc.free(entry.last_failure);
    }

    /// A child's saved conversation, read without opening it. The caller
    /// owns the turns (`types.freeHistoryTurnSlice`).
    pub fn childHistory(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]types.HistoryTurn {
        return self.children.parent.store.childHistory(alloc, child_id);
    }

    /// A child's saved title, read without opening it; null when it has
    /// none. Caller owns it.
    pub fn childTitle(self: *Runtime, alloc: Allocator, child_id: []const u8) !?[]u8 {
        return self.children.parent.store.childTitle(alloc, child_id);
    }

    /// What a turn the user starts on a subagent's own screen runs under.
    pub const UserTurnAdmission = struct {
        admission: domain.AdmissionSnapshot,
        /// The child's instructions, for its system prompt. Owned.
        instructions: []u8,

        pub fn deinit(self: *UserTurnAdmission, alloc: Allocator) void {
            self.admission.deinit(alloc);
            alloc.free(self.instructions);
            self.* = undefined;
        }
    };

    /// Admits a turn the user starts on child `child_id`'s own screen,
    /// captured as a run's admission is, from the child's saved preferences,
    /// so its profile and main's live permissions limit it the same way.
    /// The registry is not changed: no work of main's is started, and
    /// a run main sends meanwhile waits for the turn to end. A one-off ran a
    /// single task for main and takes no turns of the user's. The caller owns
    /// the result.
    pub fn admitUserTurn(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        permission_mode: types.PermissionMode,
    ) !UserTurnAdmission {
        const instructions = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(alloc);
            defer registry.deinit(alloc);
            const child = registry.findById(child_id) orelse return error.ChildUnavailable;
            if (child.agentName() == null) return error.OneOffChild;
            break :blk try alloc.dupe(u8, child.instructions());
        };
        errdefer alloc.free(instructions);
        var preferences = try managed_owner.readChildPreferences(&self.managed, child_id);
        defer preferences.deinit(self.managed.alloc);
        var snapshot = try self.authority_resolver.resolveForUser(alloc, child_id, permission_mode);
        defer snapshot.deinit(alloc);
        const admission = try admissionFrom(alloc, .{
            .child_id = child_id,
            .parent_id = self.managed.state_store.parent_id,
            .source_id = self.managed.state_store.parent_id,
            .preferences = managed_owner.turnPreferencesForDurable(preferences),
        }, &snapshot);
        return .{ .admission = admission, .instructions = instructions };
    }

    /// The resolver that decides a child's tools and permissions, for a
    /// turn's live authority.
    pub fn authorityResolver(self: *Runtime) *authority.Resolver {
        return &self.authority_resolver;
    }

    pub fn issueOperationIdentity(
        self: *Runtime,
        invocation_id: []const u8,
    ) u64 {
        _ = self;
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        hash.update("model");
        hash.update(&.{0});
        hash.update(invocation_id);
        var digest: [32]u8 = undefined;
        hash.final(&digest);
        return std.mem.readInt(u64, digest[0..8], .little) | 1;
    }

    pub fn executeManaged(
        self: *Runtime,
        alloc: Allocator,
        request: *model_contract.Request,
        options: ExecuteOptions,
    ) !ManagedExecutionResult {
        const identity_epoch = if (options.identity_epoch != 0)
            options.identity_epoch
        else
            self.issueOperationIdentity(options.invocation_id);
        const operation_id = try operationIdAlloc(
            alloc,
            options.invocation_id,
            identity_epoch,
        );
        defer alloc.free(operation_id);
        const from_root = std.mem.eql(u8, options.caller_id, self.root_id);

        switch (request.*) {
            .wait => return self.waitForMail(alloc, options),
            .status => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.statusOf(alloc, request.status.agent);
            },
            .stop => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.stopChild(alloc, request.stop.agent);
            },
            .close => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return switch (request.close) {
                    .one => |agent| self.closeNamed(alloc, agent),
                    .many => |agents_list| self.closeMany(alloc, agents_list),
                };
            },
            .approve => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.approve.agent, .once, null, options.approval_check);
            },
            .deny => {
                if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });
                return self.answerApproval(alloc, request.deny.agent, .deny, request.deny.message, null);
            },
            .message => {},
        }
        if (request.toParent()) return self.messageParent(alloc, request.message.message, options, from_root);
        if (!from_root) return self.refuse(alloc, .{ .caller_unavailable = .not_owner });

        // A new child's profile sets its model and effort unless the
        // request names them. Loading it here refuses an unknown profile, or
        // one that would nest subagents, before any child exists.
        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        var profiled = options;
        var model_override = request.override();
        // What the profile set, which a new child keeps (`child_state.Child`).
        var started_with: ?started_with_mod.StartedWith = null;
        if (model_override.profile) |name| {
            const profile = switch (try loadChildProfile(profile_arena.allocator(), self.profile_cache.?.roots, name)) {
                .rejected => |failure| return self.encodeManaged(alloc, failure),
                .loaded => |value| value,
            };
            // `main` sets nothing and nothing can replace it, so it saves nothing.
            if (!std.mem.eql(u8, profile.name, profiles.main_name)) started_with = started_with_mod.of(&profile);
            if (model_override.model == null) model_override.model = profile.model;
            if (model_override.effort == null) {
                if (profile.effort) |effort| profiled.defaults.effort = effort;
            }
        }
        const resolved_model: ?[]const u8 = switch (try resolveOverrideModel(alloc, model_override, profiled)) {
            .rejected => |failure| return self.encodeManaged(alloc, failure),
            .accepted => |model| model,
        };
        if (request.override().model == null) {
            if (model_override.model) |raw| profiled.defaults.model = resolved_model orelse raw;
        }
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        const fingerprint = model_contract.requestFingerprint(request.*);
        if (self.managed.feedbackReplay(operation_id, fingerprint)) |replay| {
            return switch (replay) {
                .receipt => |delivery| self.encodeManaged(alloc, model_contract.feedbackResult(delivery)),
                else => self.refuse(alloc, .operation_conflict),
            };
        }
        // Remembered before admission, which can start the work and see it
        // end before returning. Only a started or waiting work keeps it.
        try self.rememberCall(operation_id, options.invocation_id);
        var keep_call = false;
        defer if (!keep_call) self.forgetCall(operation_id);
        var admission_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer admission_arena.deinit();
        const admission_alloc = admission_arena.allocator();
        const agent = request.message.agent;
        // A second pass runs only when the child went idle while this
        // message waited for the admission lock (the `.feedback` arm).
        admit: for (0..2) |pass| {
            var admitted = try self.admitAndStartManagedWork(admission_alloc, request.*, operation_id, profiled, resolved_model, started_with);
            defer admitted.deinit(admission_alloc);
            switch (admitted) {
                .feedback => |target| {
                    const delivery = steer: {
                        self.admission_mutex.lockUncancelable(io_mod.getIo());
                        defer self.admission_mutex.unlock(io_mod.getIo());
                        // Older messages for this child wait their turn; a new one
                        // never joins the running turn past them. A turn the user
                        // started has no slot to join, so they wait for it too.
                        // A child being closed takes no next turn, and what
                        // waits for it goes with the close, so it refuses the
                        // message as admission does
                        // (`tests/tla/subagent/StopMessage.tla`
                        // RefusedOnlyWhenClosing).
                        if (self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                        // A Ctrl+G since admission refuses the message where
                        // it lands: the running turn's worker refuses steering
                        // (`managed_owner.steer` answers `.restarting`), and
                        // `queuePendingLocked` refuses to queue it
                        // (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit).
                        var turned_away = false;
                        if (!self.hasPendingLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            // Read before `steer`, so a change of the start
                            // after it ends the wait below.
                            var seen = self.managed.startChanges();
                            var result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message);
                            // The work main started has not begun its turn: wait
                            // for it with the lock released, so other calls and
                            // ends go on, then send the message into that turn
                            // (`tests/tla/subagent/StopMessage.tla`
                            // JoinsStartingWork). Only a stuck start reaches the
                            // limit, which leaves the message for the next turn.
                            if (result == .starting) {
                                var start_wait: StartWait = .{ .child_id = target.child_id };
                                try self.start_waits.append(self.alloc, &start_wait);
                                defer self.removeStartWaitLocked(&start_wait);
                                debug_trace.eventf("mailbox", "message_waits_start", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                                start_test_controls.startWaitBegins(target.child_id);
                                const limit_ms = start_test_controls.waitLimitMs();
                                const deadline = io_mod.milliTimestamp() +| @as(i64, @intCast(@min(limit_ms, std.math.maxInt(i64))));
                                // Main's cancel and fx's wait to restart send no
                                // signal, so while either can come the wait looks
                                // at them again every `start_wait_recheck_ms`.
                                // Every other change ends it at once
                                // (`managed_owner.Owner.start_changes`).
                                const rechecks = options.cancel_flag != null or self.child_runner.restart_waits_fn != null;
                                while (result == .starting) {
                                    const now = io_mod.milliTimestamp();
                                    if (now >= deadline) {
                                        debug_trace.eventf("mailbox", "message_start_wait_expired", .{}, "child={s} work_id={s} limit_ms={d}", .{ target.child_id, target.work_id, limit_ms });
                                        result = .waiting;
                                        break;
                                    }
                                    const wait_ms = if (rechecks) @min(deadline - now, start_wait_recheck_ms) else deadline - now;
                                    self.admission_mutex.unlock(io_mod.getIo());
                                    self.managed.awaitStartChange(seen, .{ .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake } });
                                    self.admission_mutex.lockUncancelable(io_mod.getIo());
                                    seen = self.managed.startChanges();
                                    // Main's turn was cancelled, or fx is quitting.
                                    if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
                                    // The child may have been closed, or a message may
                                    // have queued for it, while the lock was free.
                                    if (start_wait.closed or self.closingIndexLocked(target.child_id) != null) return self.refuse(alloc, .child_closing);
                                    // Once fx waits to restart, the start is not
                                    // waited for: main's turn goes on to its stop.
                                    if (self.restartWaits()) return self.refuse(alloc, .child_restarting);
                                    if (self.hasPendingLocked(target.child_id) or self.inTurnWorkLocked(target.child_id)) {
                                        result = .waiting;
                                        break;
                                    }
                                    result = try self.managed.steer(target.child_id, target.work_id, operation_id, fingerprint, request.message.message);
                                }
                            }
                            switch (result) {
                                .receipt => |delivery| break :steer delivery,
                                // An ended work, or one a stop is ending, takes the
                                // message as its next turn: the stop told the
                                // parent the turn ended. A start past the limit
                                // does the same.
                                .waiting, .stopping, .starting => turned_away = true,
                                .capacity => {
                                    var buf: [sent_result_bytes]u8 = undefined;
                                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "feedback_capacity", .result = capacityResult(&buf, agent) });
                                },
                                .restarting => return self.refuse(alloc, .child_restarting),
                                .unavailable => return self.refuse(alloc, .state_unavailable),
                                .cancelled => return self.refuse(alloc, .child_cancelled),
                                .conflict => return self.refuse(alloc, .operation_conflict),
                            }
                        }
                        // The work ended while this message waited for the lock,
                        // and nothing keeps the child busy any more: admit the
                        // message again, so it starts a work rather than waiting
                        // for a turn no end will start. When the second pass
                        // finds the same, the registry shows a work that nothing
                        // runs, so no end will start what waits for this child:
                        // the message is refused, not queued.
                        if (turned_away and !self.isBusyLocked(target.child_id) and !self.inTurnWorkLocked(target.child_id)) {
                            if (pass == 0) continue :admit;
                            debug_trace.eventf("mailbox", "message_refused_unstartable", .{}, "child={s} work_id={s}", .{ target.child_id, target.work_id });
                            return self.refuse(alloc, .state_unavailable);
                        }
                        // It waits, and starts the child's next turn.
                        self.queuePendingLocked(target.child_id, agent, operation_id, fingerprint, request.*, profiled, resolved_model) catch |err| switch (err) {
                            error.QueueFull => return self.refuse(alloc, .{ .queue_full = .subagent }),
                            error.ReceiverRestarting => return self.refuse(alloc, .child_restarting),
                            else => |other| return other,
                        };
                        keep_call = true;
                        if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = target.child_id, .work_id = operation_id, .phase = .dispatched } });
                        var buf: [sent_result_bytes]u8 = undefined;
                        return self.encodeManaged(alloc, .{ .ok = true, .result = queuedResult(&buf, agent) });
                    };
                    debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=joined receipt={s} operation={s}", .{ target.child_id, target.work_id, @tagName(delivery), operation_id });
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{
                        .call_id = options.invocation_id,
                        .child_id = target.child_id,
                        .work_id = target.work_id,
                        .operation_id = operation_id,
                        .phase = switch (delivery) {
                            .queued => .feedback_queued,
                            .applied => .feedback_applied,
                            .not_applied => .feedback_not_applied,
                        },
                    } });
                    return self.encodeManaged(alloc, model_contract.feedbackResult(delivery));
                },
                .rejected => |failure| return self.refuse(alloc, failure.refusal),
                .ready => |ready| {
                    keep_call = true;
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = ready.child_id, .work_id = operation_id, .phase = .dispatched } });
                    var buf: [sent_result_bytes]u8 = undefined;
                    const sent = sentResult(&buf, agent, self.owner_has_parent);
                    if (!ready.created) return self.encodeManaged(alloc, .{ .ok = true, .result = sent });
                    var scratch = std.heap.ArenaAllocator.init(alloc);
                    defer scratch.deinit();
                    // The list is extra: without it the answer still goes.
                    const idle = self.idleOthers(scratch.allocator(), ready.child_id) catch |err| unread: {
                        debug_trace.eventf("mailbox", "idle_list_unavailable", .{}, "child={s} err={s}", .{ ready.child_id, @errorName(err) });
                        break :unread &.{};
                    };
                    var answer = try self.encodeManaged(alloc, .{ .ok = true, .result = try startedResult(scratch.allocator(), sent, agent, ready.user_closed, idle) });
                    answer.started = true;
                    return answer;
                },
                .start_failed => |failed| {
                    var buf: [start_failed_result_bytes]u8 = undefined;
                    const result = if (failed.ended) startFailedResult(&buf, agent, failed.cause) else startFailedStuckResult(&buf, agent, failed.cause);
                    return self.encodeManaged(alloc, .{ .ok = false, .error_code = "start_failed", .result = result });
                },
                .completed => |completed| {
                    if (options.observer) |observer| observer.emit(.{ .delegation = .{ .call_id = options.invocation_id, .child_id = completed.child_id, .work_id = operation_id, .phase = .replayed } });
                    return self.encodeManaged(alloc, .{ .ok = true, .result = "This message was sent earlier, and the subagent's work on it has ended. Its report went to you then." });
                },
            }
        }
        unreachable;
    }

    const WorkCall = struct {
        work_id: []u8,
        call_id: []u8,

        fn deinit(self: *WorkCall, alloc: Allocator) void {
            alloc.free(self.work_id);
            alloc.free(self.call_id);
        }
    };

    fn rememberCall(self: *Runtime, work_id: []const u8, call_id: []const u8) !void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| if (std.mem.eql(u8, call.work_id, work_id)) return;
        const owned_work = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(owned_work);
        const owned_call = try self.alloc.dupe(u8, call_id);
        errdefer self.alloc.free(owned_call);
        try self.work_calls.append(self.alloc, .{ .work_id = owned_work, .call_id = owned_call });
    }

    fn forgetCall(self: *Runtime, work_id: []const u8) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        self.forgetCallLocked(work_id);
    }

    fn forgetCallLocked(self: *Runtime, work_id: []const u8) void {
        for (self.work_calls.items, 0..) |*call, i| {
            if (!std.mem.eql(u8, call.work_id, work_id)) continue;
            call.deinit(self.alloc);
            _ = self.work_calls.swapRemove(i);
            return;
        }
    }

    /// The call that sent `work_id`, copied into `a`, or empty.
    fn callOf(self: *Runtime, a: Allocator, work_id: []const u8) []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.work_calls.items) |call| {
            if (std.mem.eql(u8, call.work_id, work_id)) return a.dupe(u8, call.call_id) catch "";
        }
        return "";
    }

    /// A message for a busy child, waiting to start its next turn.
    const Pending = struct {
        child_id: []u8,
        agent: []u8,
        work: child_state.ActiveWork,

        fn deinit(self: *Pending, alloc: Allocator) void {
            alloc.free(self.child_id);
            alloc.free(self.agent);
            self.work.deinit(alloc);
        }
    };

    /// How many messages may wait for one busy child: the one cap on an
    /// agent's queue of other agents' messages.
    const max_pending_per_child: usize = agent_frame.queue_cap;

    fn hasPendingLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.pending.items) |item| if (std.mem.eql(u8, item.child_id, child_id)) return true;
        return false;
    }

    /// Queues a message behind the child's running turn. A call replayed
    /// with the same operation is queued once. Once fx waits to restart, it
    /// refuses: fx would exit without the message. Ctrl+G reads the waiting
    /// messages again under this lock after it asks the turns to stop
    /// (`app_upgrade_runtime` `applyReadyUpgradeWithDeps`), so each one is
    /// either seen there or refused here
    /// (`tests/tla/recovery/RestartWait.tla` NoMailLostAtExit).
    fn queuePendingLocked(
        self: *Runtime,
        child_id: []const u8,
        agent: []const u8,
        operation_id: []const u8,
        fingerprint: [32]u8,
        request: model_contract.Request,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
    ) !void {
        if (self.restartWaits()) return error.ReceiverRestarting;
        var waiting: usize = 0;
        for (self.pending.items) |item| {
            if (std.mem.eql(u8, item.work.id, operation_id)) return;
            if (std.mem.eql(u8, item.child_id, child_id)) waiting += 1;
        }
        if (waiting >= max_pending_per_child) return error.QueueFull;
        try self.ensureManagedChildSeed(child_id, effectiveDefaults(options.defaults, request.override(), resolved_model), true);
        var work = try makeManagedWork(self.alloc, operation_id, fingerprint, request, options);
        errdefer work.deinit(self.alloc);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.append(self.alloc, .{ .child_id = owned_child, .agent = owned_agent, .work = work });
        // A message waiting for this child's start now waits behind it.
        self.managed.noteStartChange();
        debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=queued waiting={d}", .{ child_id, operation_id, waiting + 1 });
    }

    /// Drops every message waiting for `child_id`, returning how many.
    fn dropPendingLocked(self: *Runtime, child_id: []const u8, reason: []const u8) usize {
        var dropped: usize = 0;
        var index: usize = 0;
        while (index < self.pending.items.len) {
            if (!std.mem.eql(u8, self.pending.items[index].child_id, child_id)) {
                index += 1;
                continue;
            }
            var item = self.takePendingLocked(index);
            debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ child_id, item.work.id, reason });
            self.forgetCallLocked(item.work.id);
            item.deinit(self.alloc);
            dropped += 1;
        }
        return dropped;
    }

    fn isBusyLocked(self: *const Runtime, child_id: []const u8) bool {
        for (self.busy.items) |id| if (std.mem.eql(u8, id, child_id)) return true;
        return false;
    }

    fn markBusyLocked(self: *Runtime, child_id: []const u8) !void {
        if (self.isBusyLocked(child_id)) return;
        const owned = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned);
        try self.busy.append(self.alloc, owned);
    }

    fn clearBusyLocked(self: *Runtime, child_id: []const u8) void {
        for (self.busy.items, 0..) |id, index| if (std.mem.eql(u8, id, child_id)) {
            self.alloc.free(self.busy.swapRemove(index));
            self.wakeIfQuietLocked();
            return;
        };
    }

    /// Removes the message at `index` from `pending`; the caller owns it.
    fn takePendingLocked(self: *Runtime, index: usize) Pending {
        const item = self.pending.orderedRemove(index);
        self.wakeIfQuietLocked();
        return item;
    }

    fn quietLocked(self: *const Runtime) bool {
        return self.busy.items.len == 0 and self.pending.items.len == 0;
    }

    fn wakeIfQuietLocked(self: *Runtime) void {
        if (self.quietLocked()) self.quiet_changed.broadcast(io_mod.getIo());
    }

    /// Whether any child is working, or a message waits for one.
    fn anyWorking(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return !self.quietLocked();
    }

    /// Whether nothing in this host's tree can still post to its owner:
    /// no child works and no message waits for one. `fx ask` and ACP finish
    /// only then.
    pub fn quiet(self: *Runtime) bool {
        return !self.anyWorking();
    }

    /// Blocks until `quiet` holds, or until `timeout` passes. The host wakes
    /// it when its last child stops working and no message waits.
    pub fn waitQuiet(self: *Runtime, timeout: std.Io.Timeout) std.Io.Condition.WaitTimeoutError!void {
        const io = io_mod.getIo();
        const deadline = timeout.toDeadline(io);
        self.admission_mutex.lockUncancelable(io);
        defer self.admission_mutex.unlock(io);
        while (!self.quietLocked()) try self.quiet_changed.waitTimeout(io, &self.admission_mutex, deadline);
    }

    /// Whether a work this host started has not begun its turn on its
    /// subagent's worker and its end is not saved yet
    /// (`managed_owner.Owner.startInFlight`). An upgrade's restart waits
    /// for it.
    pub fn startInFlight(self: *Runtime) bool {
        return self.managed.startInFlight();
    }

    /// Whether a message from the parent waits for `child_id` to start its
    /// next work.
    pub fn hasWaitingMessage(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        return self.hasPendingLocked(child_id);
    }

    /// The name of a subagent that a message waits for in this host, copied
    /// into `buf`, whether or not the app lists the subagent yet; null when
    /// none waits. A name longer than `buf` is cut.
    pub fn waitingMessageAgent(self: *Runtime, buf: []u8) ?[]const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len == 0) return null;
        const name = self.pending.items[0].agent;
        const len = @min(name.len, buf.len);
        @memcpy(buf[0..len], name[0..len]);
        return buf[0..len];
    }

    /// Whether mail for this host's owner is still in its runtime's hands,
    /// not yet on the owner's worker (`ReportSink.mail_waiting_fn`).
    fn mailOnTheWay(self: *Runtime) bool {
        const sink = self.report_sink orelse return false;
        return sink.mailWaiting(self);
    }

    /// Whether no mail can still reach `worker`, the owner's: no child works,
    /// no mail is on its way, and none waits in the queue, read in that
    /// order. A child posts its report before it stops counting as working,
    /// and its runtime keeps the report until the worker has it, so each read
    /// still sees what the read before it missed.
    fn nothingCanArrive(self: *Runtime, worker: *worker_runtime.WorkerRuntime) bool {
        if (self.anyWorking()) return false;
        if (self.mailOnTheWay()) return false;
        return worker.queuedPromptCount() == 0;
    }

    /// How long a `wait` blocks before it looks again at mail on its way,
    /// which can be dropped without a post or nudge to wake the wait.
    const handoff_recheck_ms = 50;

    /// Blocks `wait` until a post, a nudge, or a stop. While mail is on its
    /// way it looks again every `handoff_recheck_ms`, and once nothing can
    /// arrive it returns null.
    fn awaitPost(self: *Runtime, worker: *worker_runtime.WorkerRuntime) ?worker_runtime.WorkerRuntime.PostWake {
        const recheck: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(handoff_recheck_ms), .clock = .awake } };
        while (self.mailOnTheWay()) {
            if (worker.waitForPostOrNudgeTimeout(recheck)) |wake| return wake;
        }
        if (self.nothingCanArrive(worker)) return null;
        end_test_controls.noteWaitBlocking();
        return worker.waitForPostOrNudge();
    }

    pub const TreeWake = enum { mail, quiet, stopped, approvals_unanswered };
    pub const cancel_poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

    /// For a runtime that finishes only once its tree is quiet, as `fx ask`
    /// and `fx acp` do: blocks until mail is queued for `worker`, nothing in
    /// this host can still post, `worker` is stopped, or the only work left is
    /// noted approval requests (`fx ask` refuses them as `Fallback`, and ACP
    /// asks the client as `AskClient` in `tests/tla/subagent/ParentApproval.tla`).
    /// A child posts its report before it stops counting as working, so `quiet`
    /// never leaves one behind. A set `cancel` stops it too. It is rechecked
    /// every `cancel_poll`, so a signal handler may set it without waking
    /// anything.
    pub fn awaitMailOrQuiet(
        self: *Runtime,
        worker: *worker_runtime.WorkerRuntime,
        cancel: ?*const std.atomic.Value(bool),
    ) TreeWake {
        self.setWaiter(worker);
        defer self.setWaiter(null);
        while (true) {
            if (cancel) |flag| if (flag.load(.seq_cst)) return .stopped;
            if (worker.queuedPromptCount() > 0) return .mail;
            if (!self.anyWorking()) return .quiet;
            // The registry check is cheap and the phase read loads the state
            // store, so the cheap one decides first.
            if (self.approvals.allPendingNoted(self.root_id) and self.onlyApprovalWaits()) return .approvals_unanswered;
            // The timed wait is the wake: the mark after `PostNote` wakes
            // nobody, and each re-check finds it (`ParentApproval.tla` `Wake`).
            const wake = worker.waitForPostOrNudgeTimeout(cancel_poll) orelse continue;
            switch (wake) {
                .posted => return .mail,
                .nudged, .nudged_for_restart => continue,
                .stopped => return .stopped,
            }
        }
    }

    /// Whether every child that still works waits on an approval the registry
    /// holds: its turn does not run, and no message waits for it. Refusing
    /// those requests then leaves nothing here running.
    fn onlyApprovalWaits(self: *Runtime) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.pending.items.len > 0 or self.busy.items.len == 0) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval wait check failed err={s}", .{@errorName(err)});
            return false;
        };
        for (self.busy.items) |id| {
            const child = registry.findById(id) orelse return false;
            if (child.phase != .awaiting_approval) return false;
        }
        return true;
    }

    /// fx ask's fallback: refuses every approval request main's turn left
    /// unanswered, with the reason the subagents read, and returns how many.
    /// Logged so none is dropped silently (RULES.md R3.8).
    pub fn refuseUnansweredApprovals(self: *Runtime) usize {
        const counts = self.approvals.refuseNoted(self.root_id, unanswered_approval_feedback);
        debug_trace.eventf("mailbox", "approvals_refused_unanswered", .{}, "owner={s} refused={d} gone={d}", .{ self.ownerName(), counts.accepted, counts.gone });
        return counts.accepted + counts.gone;
    }

    fn agentNameForChild(self: *Runtime, alloc: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        const child = registry.findById(child_id) orelse return try alloc.dupe(u8, child_id);
        return try alloc.dupe(u8, child.agentName() orelse child_id);
    }

    /// ACP's unanswered handler: asks the host's permission path for each noted
    /// approval request main's turn left unanswered (the same set `refuseNoted`
    /// acts on), without holding `admission_mutex` or the state-store lock
    /// while waiting for the person, and resolves each request with the answer
    /// (`tests/tla/subagent/ParentApproval.tla` `AskClient`). Logged so none is
    /// dropped silently (RULES.md R3.8).
    pub fn askUnansweredApprovals(
        self: *Runtime,
        cancel: ?*const std.atomic.Value(bool),
        check: UnansweredApprovalCheck,
    ) usize {
        var snapshot_arena = std.heap.ArenaAllocator.init(self.alloc);
        defer snapshot_arena.deinit();
        const request_ids = self.approvals.notedRequestIds(snapshot_arena.allocator(), self.root_id) catch |err| {
            debug_trace.logf("subagent", "unanswered approval snapshot failed owner={s} err={s}", .{ self.ownerName(), @errorName(err) });
            return 0;
        };

        var answered: usize = 0;
        var gone: usize = 0;
        var cancelled = if (cancel) |flag| flag.load(.seq_cst) else false;
        for (request_ids) |request_id| {
            var arena = std.heap.ArenaAllocator.init(self.alloc);
            defer arena.deinit();
            const a = arena.allocator();
            var pending = (self.approvals.pendingNotedById(a, self.root_id, request_id) catch |err| {
                debug_trace.logf("subagent", "unanswered approval fetch failed owner={s} request_id={s} err={s}", .{ self.ownerName(), request_id, @errorName(err) });
                break;
            }) orelse continue;
            defer pending.deinit(a);

            const agent = self.agentNameForChild(a, pending.child_id) catch |err| blk: {
                debug_trace.logf("subagent", "unanswered approval agent lookup failed child={s} err={s}", .{ pending.child_id, @errorName(err) });
                break :blk pending.child_id;
            };

            const outcome = decideUnansweredApproval(cancel, &cancelled, check, a, agent, pending.call);

            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                outcome.decision,
                outcome.feedback,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                error.RequestNotFound => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    continue;
                },
                else => |other| {
                    debug_trace.logf("subagent", "unanswered approval resolve failed request_id={s} agent={s} err={s}", .{ pending.request_id, agent, @errorName(other) });
                    break;
                },
            };
            switch (resolution) {
                .accepted => {
                    answered += 1;
                    debug_trace.eventf("mailbox", "approvals_asked_unanswered", .{}, "owner={s} agent={s} decision={s} reason={s}", .{ self.ownerName(), agent, @tagName(outcome.decision), outcome.reason_tag });
                },
                .rejected => {
                    gone += 1;
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                },
            }
        }
        return answered + gone;
    }

    const UnansweredDecision = struct {
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        reason_tag: []const u8,
    };

    fn decideUnansweredApproval(
        cancel: ?*const std.atomic.Value(bool),
        cancelled: *bool,
        check: UnansweredApprovalCheck,
        arena: Allocator,
        agent: []const u8,
        call: types.ToolCall,
    ) UnansweredDecision {
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        var reason_tag: []const u8 = "allow";
        const denial = check.check_fn(check.context, arena, agent, call) catch |err| blk: {
            if (err == error.Cancelled or (if (cancel) |flag| flag.load(.seq_cst) else false)) {
                cancelled.* = true;
                reason_tag = "cancelled";
                break :blk unanswered_cancelled_approval_feedback;
            }
            debug_trace.logf("subagent", "unanswered approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
            reason_tag = "check_error";
            break :blk unchecked_approval_feedback;
        };
        if (cancel) |flag| if (flag.load(.seq_cst)) {
            cancelled.* = true;
        };
        if (cancelled.*) {
            return .{ .decision = .deny, .feedback = unanswered_cancelled_approval_feedback, .reason_tag = "cancelled" };
        }
        if (denial) |why| {
            return .{ .decision = .deny, .feedback = why, .reason_tag = if (std.mem.eql(u8, reason_tag, "allow")) "deny" else reason_tag };
        }
        return .{ .decision = .once, .feedback = null, .reason_tag = reason_tag };
    }

    /// How trace lines name this host's owner: `main` for a root host, as the
    /// mailbox trace contract reads it, or the owner's own id.
    fn ownerName(self: *const Runtime) []const u8 {
        return if (self.owner_has_parent) self.root_id else "main";
    }

    /// Whether this `wait` must return at once for the user's answer
    /// (`userAnswerOwed`). Records its call when it does, so the next `wait`
    /// finds the hold by its id.
    fn holdForUserAnswer(self: *Runtime, options: ExecuteOptions) Allocator.Error!bool {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (!userAnswerOwed(options.turn_messages, self.held_wait_id)) return false;
        const id = try self.alloc.dupe(u8, options.invocation_id);
        if (self.held_wait_id) |old| self.alloc.free(old);
        self.held_wait_id = id;
        return true;
    }

    fn setWaiter(self: *Runtime, worker: ?*worker_runtime.WorkerRuntime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        self.waiter = worker;
    }

    /// Ends the owner's `wait` when a child's work ended with nothing to
    /// post, so it can look again. Call it only after the end has changed
    /// what `anyWorking` reads, the child's busy flag cleared: `wait`
    /// registers and then reads `anyWorking`, so a nudge sent before the
    /// clear finds no waiter to wake, and a `wait` that reads the old state
    /// afterwards blocks with nothing left to wake it
    /// (`tests/tla/subagent/WaitNudge.tla`: `wait` always returns).
    fn nudgeWaiter(self: *Runtime) void {
        self.waiter_mutex.lockUncancelable(io_mod.getIo());
        defer self.waiter_mutex.unlock(io_mod.getIo());
        if (self.waiter) |worker| worker.nudgeWaiter();
    }

    /// The owner's hook for a child's work ending (`managed_owner.EndHook`),
    /// on the child's slot thread: the report goes to the owner, the child is
    /// settled, and the owner's wait is nudged when nothing was posted, once
    /// the child's busy flag is clear. The next waiting message, if any,
    /// becomes the child's next work. Returns whether it did.
    fn workEnded(raw: *anyopaque, end: managed_owner.WorkEnd) bool {
        const self: *Runtime = @ptrCast(@alignCast(raw));
        var posted = self.deliverEnd(end);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(end.child_id);
        const next = self.settleEnd(end, &posted);
        if (!posted) self.nudgeWaiter();
        return next;
    }

    /// `workEnded` after the owner was told of `end`: settles the child and
    /// returns whether its slot has a next work. `posted` is set when a turn
    /// work finished here posts to the owner too. A waiting message that could
    /// not be saved as a work, and a leftover of `end` that could not be queued
    /// again, are reported here too, and the child is settled again. A turn
    /// that ended before its work opened is finished here too, with the lock
    /// released, and the child is settled again by the next pass.
    fn settleEnd(self: *Runtime, first: managed_owner.WorkEnd, posted: *bool) bool {
        var end = first;
        while (true) {
            var drops: LeftoverDrops = .{};
            const dropped = switch (self.settleEndOnce(end, posted, &drops)) {
                .idle => return false,
                .next => return true,
                .leftovers_dropped => {
                    if (self.reportDroppedLeftovers(end, drops)) posted.* = true;
                    end.leftovers = &.{};
                    continue;
                },
                .again => {
                    // The first pass queued the leftovers; the turn was finished with
                    // the lock released, so the child is settled again by the one hold,
                    // which sees a close or a turn that came meanwhile.
                    end.leftovers = &.{};
                    continue;
                },
                .dropped => |failed| failed,
            };
            // The owner was told this message waits, so it hears that it
            // could not start. The report goes with the lock released, and
            // the child is settled again: a close, a turn, or another message
            // may have come meanwhile.
            defer dropped.deinit(self.alloc);
            if (self.reportFailedStart(end.child_id, dropped)) posted.* = true;
            // The first pass queued the leftovers.
            end.leftovers = &.{};
        }
    }

    /// One pass of `settleEnd`: settles the child once for `end`. A leftover of
    /// `end` that could not be queued again is noted in `drops`, and the pass
    /// returns before it settles the child, so the caller reports it first. A
    /// closing child takes no next work; its close is written here once its
    /// work is settled. A turn that ended before its work opened is finished
    /// with the lock released, and the pass returns `.again`, so `settleEnd`
    /// settles the child again under one hold of the lock.
    fn settleEndOnce(self: *Runtime, end: managed_owner.WorkEnd, posted: *bool, drops: *LeftoverDrops) SlotNext {
        var ended = (blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            // The closing check and the settle are one hold of the lock. A close
            // that finds the child busy leaves its write to this end, so it has
            // to land before this hold or after it, never between the check and
            // the busy clear.
            if (self.endClosingWorkLocked(end)) break :blk null;
            self.forgetCallLocked(end.work_id);
            self.queueLeftoversLocked(end, drops);
            if (drops.any()) return .leftovers_dropped;
            switch (self.openWaitingTurnWorkLocked(end.child_id)) {
                .none => return self.nextOrIdleLocked(end.child_id),
                // The turn that began meanwhile keeps the child busy; the
                // parent's next message waits for it.
                .opened => {
                    self.managed.markEnding(end.child_id);
                    return .idle;
                },
                .ended => |work| break :blk work,
            }
        }) orelse return self.settleClosing(end.child_id, posted);
        // Its turn ended before the work could open: finish it now, with the
        // lock released. The next pass settles the child again, and then the
        // slot takes the parent's next message.
        defer ended.deinit(self.alloc);
        const reply = ended.ended.?.reply;
        if (self.finishTurnWork(ended, ended.ended.?.outcome, reply)) posted.* = true;
        if (end_test_controls.inSettleArmed()) end_test_controls.holdInSettle(end.child_id);
        return .again;
    }

    /// A closing child's work has ended (`endClosingWorkLocked`): what a user's
    /// close noted goes to the owner, then the close is written. Call with no
    /// lock held.
    fn settleClosing(self: *Runtime, child_id: []const u8, posted: *bool) SlotNext {
        if (self.deliverClosingDrop(child_id)) posted.* = true;
        _ = self.settleClose(child_id);
        return .idle;
    }

    /// What one pass of `settleEnd` did for a child whose work ended.
    const SlotNext = union(enum) {
        /// Nothing waits: the child is idle and its slot ends.
        idle,
        /// The slot has a next work.
        next,
        /// The next waiting message could not be saved as a work. The child
        /// stays busy: the caller reports it with the lock released, then
        /// settles the child again.
        dropped: FailedStart,
        /// Some leftovers of the ended work could not be queued again, as
        /// `LeftoverDrops` records. The child stays busy: the caller reports
        /// them with the lock released, then settles the child again.
        leftovers_dropped,
        /// A turn that ended before its work opened was finished with the lock
        /// released. The caller settles the child again.
        again,
    };

    /// The leftovers of an ended work that could not be queued again, by
    /// their index in `WorkEnd.leftovers`. Filled under the lock with no
    /// allocation: records the error of the first drop the mask holds
    /// (defaulting to out-of-memory), since only those drops are reported.
    const LeftoverDrops = struct {
        mask: u64 = 0,
        /// Drops at an index the mask cannot hold. They are logged, not reported.
        beyond: usize = 0,
        /// Messages lost for memory before the slot kept them: a count only, as
        /// they have no index.
        lost: usize = 0,
        err: anyerror = error.OutOfMemory,

        const mask_bits = @bitSizeOf(u64);
        comptime {
            if (managed_owner.max_unread_feedback > mask_bits) @compileError("the leftover mask cannot hold every unread message the owner allows");
        }

        fn note(self: *LeftoverDrops, index: usize, err: anyerror) void {
            if (index >= mask_bits) {
                self.beyond += 1;
                return;
            }
            if (self.mask == 0) self.err = err;
            self.mask |= @as(u64, 1) << @intCast(index);
        }
        fn any(self: LeftoverDrops) bool {
            return self.mask != 0 or self.beyond != 0 or self.lost != 0;
        }
        fn has(self: LeftoverDrops, index: usize) bool {
            return index < mask_bits and (self.mask >> @intCast(index)) & 1 == 1;
        }
    };

    /// Makes the parent's next message waiting for `child_id` the slot's
    /// next work, or else marks the child idle. A message that could not be
    /// saved as a work is returned for the caller to report.
    fn nextOrIdleLocked(self: *Runtime, child_id: []const u8) SlotNext {
        switch (self.startNextPendingLocked(child_id)) {
            .saved => |messages| {
                self.managed.markNext(child_id, messages);
                return .next;
            },
            .dropped => |dropped| return .{ .dropped = dropped },
            .none => {
                self.clearBusyLocked(child_id);
                self.managed.markEnding(child_id);
                return .idle;
            },
        }
    }

    /// Queues the parent's messages the ended turn never took ahead of the
    /// others waiting, so the child's next work takes them. It also takes the
    /// count of messages lost before the slot kept them, into `drops`.
    fn queueLeftoversLocked(self: *Runtime, end: managed_owner.WorkEnd, drops: *LeftoverDrops) void {
        drops.lost = self.managed.takeLostLeftovers(end.child_id);
        if (end.leftovers.len == 0) return;
        // A stop or close that came after the slot kept them counted them as
        // dropped, so none may start a work.
        if (!self.managed.handOverLeftovers(end.child_id)) {
            for (end.leftovers) |work| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason=stopped", .{ end.child_id, work.id });
            }
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const name = self.childName(scratch.allocator(), end.child_id) catch |err| {
            var dropped: usize = 0;
            for (end.leftovers, 0..) |work, index| {
                const queued = for (self.pending.items) |item| {
                    if (std.mem.eql(u8, item.work.id, work.id)) break true;
                } else false;
                if (queued) continue;
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                dropped += 1;
            }
            if (dropped > 0) debug_trace.logf("mailbox", "leftovers dropped child={s} count={d} err={s}", .{ end.child_id, dropped, @errorName(err) });
            return;
        };
        var at: usize = self.pending.items.len;
        for (self.pending.items, 0..) |item, index| if (std.mem.eql(u8, item.child_id, end.child_id)) {
            at = index;
            break;
        };
        for (end.leftovers, 0..) |work, index| {
            const queued = for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.work.id, work.id)) break true;
            } else false;
            if (queued) continue;
            const inserted: anyerror!void = if (start_test_controls.leftoverInsertFails(index)) error.OutOfMemory else self.insertPendingLocked(at, end.child_id, name, work);
            inserted catch |err| {
                debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s}", .{ end.child_id, work.id, @errorName(err) });
                drops.note(index, err);
                continue;
            };
            at += 1;
            debug_trace.eventf("mailbox", "handed_back", .{}, "child={s} work_id={s}", .{ end.child_id, work.id });
        }
    }

    fn insertPendingLocked(self: *Runtime, at: usize, child_id: []const u8, agent: []const u8, work: child_state.ActiveWork) !void {
        var copy = try work.clone(self.alloc);
        errdefer copy.deinit(self.alloc);
        const owned_child = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(owned_child);
        const owned_agent = try self.alloc.dupe(u8, agent);
        errdefer self.alloc.free(owned_agent);
        try self.pending.insert(self.alloc, at, .{ .child_id = owned_child, .agent = owned_agent, .work = copy });
        self.managed.noteStartChange();
    }

    /// Messages the user's stop or close of `child_id` dropped, for its
    /// parent's next report or notice.
    const UserDrop = struct { child_id: []u8, count: usize, closed: bool = false };

    /// fx is quitting: the works its quit cancels say so in their reports.
    /// Call before the quit stops any of this host's children.
    pub fn noteQuitting(self: *Runtime) void {
        self.managed.noteQuitting();
    }

    /// Esc on a subagent's own screen while it works for its parent, the
    /// user's own stop: the turn ends as
    /// the Esc ends it, and the parent's messages waiting for the subagent
    /// are dropped now, so none of them starts after it: those waiting here,
    /// and `from_queue` the subagent's own queue already dropped. The parent
    /// learns of the drop from the stopped work's report, or else a notice.
    pub fn userStopped(self: *Runtime, child_id: []const u8, from_queue: usize) void {
        self.managed.noteUserStop(child_id);
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.findTurnWorkLocked(child_id)) |index| self.turn_works.items[index].stopped_by = .user;
        const dropped = self.dropPendingLocked(child_id, "stopped_by_user") + from_queue;
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=user running={} dropped={d}", .{ child_id, self.isBusyLocked(child_id), dropped });
        self.noteUserDropLocked(child_id, dropped, false);
    }

    /// Keeps `dropped`, the messages the user's stop or close of `child_id`
    /// dropped, for the report or notice its parent gets next. Hold the
    /// admission mutex.
    fn noteUserDropLocked(self: *Runtime, child_id: []const u8, dropped: usize, closed: bool) void {
        if (dropped == 0) return;
        for (self.user_dropped.items) |*drop| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            drop.count += dropped;
            drop.closed = drop.closed or closed;
            return;
        }
        const owned = self.alloc.dupe(u8, child_id) catch return self.logLostDrop(child_id, dropped);
        self.user_dropped.append(self.alloc, .{ .child_id = owned, .count = dropped, .closed = closed }) catch {
            self.alloc.free(owned);
            return self.logLostDrop(child_id, dropped);
        };
    }

    /// Keeps `name`, a subagent the user closed, for main's status and the
    /// message that starts a new one under it. Hold the admission mutex.
    fn noteUserClosedLocked(self: *Runtime, name: []const u8) void {
        for (self.user_closed.items) |known| if (std.mem.eql(u8, known, name)) return;
        noted: {
            self.user_closed.ensureUnusedCapacity(self.alloc, 1) catch break :noted;
            self.user_closed.appendAssumeCapacity(self.alloc.dupe(u8, name) catch break :noted);
            return;
        }
        debug_trace.logf("mailbox", "user close not noted agent={s} reason=out_of_memory", .{name});
    }

    /// Forgets `name`, which a new subagent now has. True when the user had
    /// closed one under it. Hold the admission mutex.
    fn forgetUserClosedLocked(self: *Runtime, name: []const u8) bool {
        for (self.user_closed.items, 0..) |known, index| {
            if (!std.mem.eql(u8, known, name)) continue;
            self.alloc.free(self.user_closed.swapRemove(index));
            return true;
        }
        return false;
    }

    fn logLostDrop(_: *Runtime, child_id: []const u8, dropped: usize) void {
        debug_trace.logf("mailbox", "stop notice lost child={s} dropped={d} reason=out_of_memory", .{ child_id, dropped });
    }

    /// What the user's stop or close of `child_id` dropped, forgotten once
    /// read.
    fn takeUserDropped(self: *Runtime, child_id: []const u8) Dropped {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        for (self.user_dropped.items, 0..) |drop, index| {
            if (!std.mem.eql(u8, drop.child_id, child_id)) continue;
            _ = self.user_dropped.swapRemove(index);
            self.alloc.free(drop.child_id);
            return .{ .count = drop.count, .closed = drop.closed };
        }
        return .{};
    }

    const Dropped = struct { count: usize = 0, closed: bool = false };

    /// Tells the owner of `end`: its report, or the notice that a stop or
    /// close dropped messages. True when the sink took one. When it did not,
    /// the caller nudges the owner's `wait` once the child's busy flag is
    /// clear (`nudgeWaiter`).
    fn deliverEnd(self: *Runtime, end: managed_owner.WorkEnd) bool {
        debug_trace.eventf("mailbox", "child_end", .{}, "child={s} work_id={s} outcome={s} report={}", .{ end.child_id, end.work_id, @tagName(end.outcome), end.report_owed });
        var dropped = self.takeUserDropped(end.child_id);
        // The slot's end counted the messages a user's stop or close dropped
        // from the turn, which no stop or close had counted.
        dropped.count += end.dropped_by_user;
        if (end.dropped_by_user > 0 and end.closed_by_user) dropped.closed = true;
        if (end.report_owed) return self.postReportWith(end, dropped);
        // Nothing owed, but the parent's messages were dropped: say so.
        if (dropped.count > 0) return self.postDropNotice(end.child_id, dropped);
        return false;
    }

    /// Posts the notice that the user's stop or close of `child_id` dropped
    /// `dropped` messages. True when the sink took it. A notice nothing took is
    /// gone, since no log entry posts it again, so a log line says so.
    fn postDropNotice(self: *Runtime, child_id: []const u8, dropped: Dropped) bool {
        const posted = self.postReportWith(.{ .child_id = child_id, .work_id = "", .outcome = .cancelled, .report_owed = false }, dropped);
        if (!posted) debug_trace.logf("mailbox", "drop notice not delivered child={s} dropped={d} closed={}: nothing took it", .{ child_id, dropped.count, dropped.closed });
        return posted;
    }

    /// A closing child takes no next work, so no later end delivers what a
    /// user's close noted after the child's last end was told to the owner:
    /// the note goes now, as the notice. Call with no lock held, before the
    /// close is written. True when the sink took it.
    fn deliverClosingDrop(self: *Runtime, child_id: []const u8) bool {
        {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) == null) return false;
        }
        const dropped = self.takeUserDropped(child_id);
        if (dropped.count == 0) return false;
        return self.postDropNotice(child_id, dropped);
    }

    /// Continues each open persistent child whose last work ended `cancelled`
    /// or `interrupted` while its turn was yielded, saving a continuation work
    /// that replaces the stopped one. Its slot waits for `startHeldContinues`.
    /// Call right after `Runtime.create` and before `resumeReports`.
    pub fn continueYieldedWorks(self: *Runtime) void {
        if (comptime host_target.is_wasm) return;
        var arena_state = std.heap.ArenaAllocator.init(self.alloc);
        defer arena_state.deinit();
        const a = arena_state.allocator();

        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());

        var initial = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.load(a) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        defer initial.deinit(a);

        for (initial.children) |child| {
            const candidate = yieldedContinuationCandidate(child, self.closingIndexLocked(child.id) != null);
            if (candidate == .skip) continue;
            const yielded = self.children.parent.store.childTurnYielded(a, child.id) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=log_read err={s}", .{ child.id, child.last_work_id.?, @errorName(err) });
                continue;
            };
            if (!yielded) continue;
            if (candidate == .no_saved_admission) {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=no_saved_admission", .{ child.id, child.last_work_id.? });
                continue;
            }
            self.continueOneYieldedChildLocked(a, child);
        }
    }

    fn continueOneYieldedChildLocked(self: *Runtime, a: Allocator, child: child_state.Child) void {
        const old_work_id = child.last_work_id orelse return;
        const admission = child.last_admission orelse return;
        const agent = child.agentName() orelse return;

        const seed = session_store.generateSessionId(a) catch |err| {
            debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=work_id err={s}", .{ child.id, old_work_id, @errorName(err) });
            return;
        };
        const new_work_id = operationIdAlloc(a, seed, self.issueOperationIdentity(seed)) catch |err| {
            debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=work_id err={s}", .{ child.id, old_work_id, @errorName(err) });
            return;
        };
        const active: child_state.ActiveWork = .{
            .id = new_work_id,
            .request_fingerprint = child.last_request_fingerprint orelse @splat(0),
            .message = @constCast(""),
            .root_user_intent_context = admission.root_user_intent_context,
            .root_user_messages = admission.root_user_messages,
            .root_user_evidence_complete = admission.root_user_evidence_complete,
            .permission_mode = admission.permission_mode,
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = admission.started_by,
            .replaces = old_work_id,
        };

        {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = self.managed.state_store.load(self.alloc) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=state_load err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
            defer registry.deinit(self.alloc);
            const current = registry.findById(child.id) orelse return;
            if (yieldedContinuationCandidate(current.*, self.closingIndexLocked(child.id) != null) != .ready) return;
            _ = registry.startPersistentWork(self.alloc, agent, null, active) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=start_work err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
            self.managed.state_store.save(self.alloc, registry) catch |err| {
                debug_trace.eventf("mailbox", "continue_yielded_skipped", .{}, "child={s} work_id={s} reason=state_save err={s}", .{ child.id, old_work_id, @errorName(err) });
                return;
            };
        }

        self.holdContinueLocked(child.id, old_work_id, new_work_id) catch |err| {
            // The open's `resumeReports`, which runs next, posts its owed report.
            if (self.endUnstartedContinue(child.id, new_work_id, err)) |end| end.deinit(self.alloc);
            return;
        };
        debug_trace.eventf("mailbox", "continue_held", .{}, "child={s} old_work_id={s} work_id={s}", .{ child.id, old_work_id, new_work_id });
    }

    /// Keeps a saved continuation for `startHeldContinues`. Its child is busy
    /// from now on, so a message sent before the slot starts waits for it.
    fn holdContinueLocked(self: *Runtime, child_id: []const u8, old_work_id: []const u8, work_id: []const u8) !void {
        const child_copy = try self.alloc.dupe(u8, child_id);
        errdefer self.alloc.free(child_copy);
        const old_copy = try self.alloc.dupe(u8, old_work_id);
        errdefer self.alloc.free(old_copy);
        const work_copy = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work_copy);
        try self.held_continues.ensureUnusedCapacity(self.alloc, 1);
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        self.held_continues.appendAssumeCapacity(.{ .child_id = child_copy, .old_work_id = old_copy, .work_id = work_copy });
        self.continues_held.store(true, .release);
    }

    /// Starts the slots of the continuations `continueYieldedWorks` saved, in
    /// continue mode. The app calls it from its main loop, because a slot
    /// reaches the app through `child_runner.context`: `App.init` opens the
    /// host on a local that it then copies (`rebindHost`), and a slot started
    /// before the copy would hand its turn to the local, which no loop reads.
    pub fn startHeldContinues(self: *Runtime) void {
        if (!self.continues_held.load(.acquire)) return;
        var failed: std.ArrayList(FailedContinue) = .empty;
        defer failed.deinit(self.alloc);
        self.startHeldContinuesLocked(&failed);
        // The open's `resumeReports` already ran, so only a post now tells the
        // owner that a continuation failed. It goes with the lock released, as
        // every failed start's report does.
        for (failed.items) |*item| {
            defer item.deinit(self.alloc);
            _ = self.reportFailedStart(item.held.child_id, item.start);
        }
    }

    /// Starts each held continuation's slot under `admission_mutex`, and moves
    /// each one whose slot did not start, with its end, into `failed`.
    fn startHeldContinuesLocked(self: *Runtime, failed: *std.ArrayList(FailedContinue)) void {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        failed.ensureTotalCapacity(self.alloc, self.held_continues.items.len) catch |err| {
            debug_trace.eventf("mailbox", "continue_reports_deferred", .{}, "count={d} err={s} reason=no_room", .{ self.held_continues.items.len, @errorName(err) });
        };
        for (self.held_continues.items) |*held| {
            _ = self.managed.startContinue(held.child_id) catch |err| {
                debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ held.child_id, held.work_id, @errorName(err) });
                self.clearBusyLocked(held.child_id);
                const end = self.endUnstartedContinue(held.child_id, held.work_id, err) orelse {
                    held.deinit(self.alloc);
                    continue;
                };
                if (failed.items.len == failed.capacity) {
                    // Its report stays owed in the log, and the next open posts it.
                    debug_trace.eventf("mailbox", "continue_report_deferred", .{}, "child={s} work_id={s} reason=no_room", .{ held.child_id, held.work_id });
                    end.deinit(self.alloc);
                    held.deinit(self.alloc);
                    continue;
                }
                failed.appendAssumeCapacity(.{ .held = held.*, .start = .{
                    .work_id = end.work_id,
                    .report_owed = end.report_owed,
                    .end = end.end,
                    .err = err,
                    .messages = 0,
                    .saved = true,
                } });
                continue;
            };
            debug_trace.eventf("mailbox", "continue_yielded", .{}, "child={s} old_work_id={s} work_id={s} reason=continue_yielded", .{ held.child_id, held.old_work_id, held.work_id });
            held.deinit(self.alloc);
        }
        self.held_continues.clearRetainingCapacity();
        self.continues_held.store(false, .release);
    }

    /// A held continuation whose slot did not start, and its end, until its
    /// report goes (`startHeldContinues`). Owns both.
    const FailedContinue = struct {
        held: HeldContinue,
        start: FailedStart,

        fn deinit(self: *FailedContinue, alloc: Allocator) void {
            self.start.deinit(alloc);
            self.held.deinit(alloc);
        }
    };

    /// Ends a continuation whose slot did not start, as any unstarted work
    /// ends: it owes its report. Null when the end could not be recorded. The
    /// caller owns the end.
    fn endUnstartedContinue(self: *Runtime, child_id: []const u8, work_id: []const u8, err: anyerror) ?managed_owner.Owner.UnstartedEnd {
        // A continuation carries none of the parent's messages.
        const end = self.managed.endUnstarted(child_id, work_id, err, true, 0);
        debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, work_id, @errorName(err), end != null });
        return end;
    }

    /// Posts the reports `session`'s log still owes its owner, oldest first,
    /// as each would have been posted when its work ended: a restart, or an
    /// exit, left them untaken. First it tells the user of each child the
    /// log lists that this fx can't read (`tellUnread`). Once per open of
    /// the session. Call it after the report sink is in place.
    pub fn resumeReports(self: *Runtime, parent: *session_adapter.Session) void {
        self.tellUnread(parent);
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const lines = (parent.pendingReportLines(a) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            return;
        }) orelse return;
        const pending = reports.pendingReports(a, lines) catch |err| {
            debug_trace.eventf("mailbox", "resume_reports_failed", .{}, "session={s} err={s}", .{ parent.id(), @errorName(err) });
            return;
        };
        for (pending) |item| {
            debug_trace.eventf("mailbox", "report_resumed", .{}, "session={s} child={s} work_id={s} outcome={s}", .{ parent.id(), item.child_id, item.work_id, @tagName(item.outcome) });
            self.postReport(.{ .child_id = item.child_id, .work_id = item.work_id, .outcome = item.outcome, .failure = item.failure, .report_owed = true, .end = item.end });
        }
    }

    /// Tells the user of the children the registry's first load left out
    /// because this fx can't read their saved lines (`child_state.Unread`),
    /// each by name in at most `max_unread_notices` lines (`namedUnreadCount`),
    /// through the session store's notice, as an open tells what a v1
    /// conversion left out (D61): the terminal shows it as a session notice
    /// and `fx ask` writes it to stderr. A host with no notice only traces
    /// it. No model hears it, so an open starts no turn, and the parent's
    /// next turn goes on with every other child.
    fn tellUnread(self: *Runtime, parent: *session_adapter.Session) void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const unread = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            break :blk self.managed.state_store.takeUnread(a) catch |err| {
                debug_trace.logf("subagent", "unread notice skipped reason=state_load err={s}", .{@errorName(err)});
                return;
            };
        };
        if (unread.len == 0) return;
        const notice = parent.store.notice orelse {
            debug_trace.logf("subagent", "unread notice not shown children={d}: the host shows no session notices", .{unread.len});
            return;
        };
        const named = namedUnreadCount(unread.len);
        for (unread[0..named]) |child| {
            const text = unreadNotice(a, child) catch {
                debug_trace.logf("subagent", "unread notice not shown child={s} reason=out_of_memory", .{child.id});
                continue;
            };
            notice.emit(notice.context, text);
            debug_trace.logf("subagent", "unread notice shown child={s}", .{child.id});
        }
        const rest = unread.len - named;
        if (rest == 0) return;
        const text = unreadRestNotice(a, rest) catch {
            debug_trace.logf("subagent", "unread notice not shown children={d} reason=out_of_memory", .{rest});
            return;
        };
        notice.emit(notice.context, text);
        // The registry's load traced each of them by id.
        debug_trace.logf("subagent", "unread notice counted children={d}", .{rest});
    }

    /// No work ends here, so no child's busy flag clears and no `wait` waits
    /// on this post.
    fn postReport(self: *Runtime, end: managed_owner.WorkEnd) void {
        _ = self.postReportWith(end, .{});
    }

    /// Posts `end`'s report. With no `work_id` and no start failure it is the
    /// notice that the user's stop or close dropped `dropped` messages. With a
    /// start failure and no `work_id` it is the report of messages fx lost and
    /// cannot name. True when the sink took it.
    fn postReportWith(self: *Runtime, end: managed_owner.WorkEnd, dropped: Dropped) bool {
        const sink = self.report_sink orelse {
            // Nothing here can take it; it stays owed in the log.
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason=no_sink", .{ end.child_id, end.work_id });
            return false;
        };
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const notice = end.work_id.len == 0 and end.startFailure() == null;
        // A report reads the child's facts once, before its text. A work whose
        // start failed says to call status while the registry still holds a
        // work for the child: the same read that decides `idle`.
        const facts: IdleFacts = if (notice) .{} else self.idleFactsAfterEnd(a, end);
        var reported = end;
        reported.start_held = end.start_held or facts.holds_work;
        const output = if (notice)
            (a.print("The user {s} it, and {d} of your messages waiting for it were dropped.", .{
                if (dropped.closed) "closed" else "stopped",
                dropped.count,
            }) catch "")
        else
            self.reportOutput(a, reported) catch (if (end.startFailure() != null) start_failed_report_fallback else "");
        const agent = self.childName(a, end.child_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ end.child_id, @errorName(err) });
            break :blk end.child_id;
        };
        const idle = !notice and facts.idle();
        sink.post(self, .{ .report = .{
            .agent = agent,
            .child_id = end.child_id,
            .work_id = end.work_id,
            .call_id = if (notice) "" else self.callOf(a, end.work_id),
            .outcome = end.outcome,
            .output = output,
            .dropped = dropped.count,
            .end = end.end,
            .idle = idle,
        } }) catch |err| {
            // A report stays owed in the log; a notice is lost.
            debug_trace.eventf("mailbox", "report_held", .{}, "child={s} work_id={s} reason={s} notice={}", .{ end.child_id, end.work_id, @errorName(err), notice });
            return false;
        };
        if (notice) {
            debug_trace.eventf("mailbox", "notice_queued", .{}, "to={s} from={s} dropped={d}", .{ self.ownerName(), end.child_id, dropped.count });
        } else {
            debug_trace.eventf("mailbox", "report_queued", .{}, "to={s} from={s} work={s} dropped={d} started_by={s} cause={s} idle={}", .{
                self.ownerName(),
                end.child_id,
                end.work_id,
                dropped.count,
                @tagName(end.end.started_by),
                if (end.end.cause) |cause| @tagName(cause) else "none",
                idle,
            });
        }
        return true;
    }

    /// The facts that decide whether the child is idle once `end`'s report
    /// goes, read in one pass before the report's text, so the text and the
    /// idle flag come from one read. The read comes before the slot starts the
    /// next message waiting for the child (`workEnded`), so a waiting message
    /// counts (`tests/tla/subagent/StopMessage.tla` IdleNoteHonest).
    fn idleFactsAfterEnd(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) IdleFacts {
        const facts: IdleFacts = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            var facts: IdleFacts = .{
                .leftovers = end.leftovers.len > 0,
                .user_closed = if (end.end.cause) |cause| cause == .user_close else false,
                .closing = self.closingIndexLocked(end.child_id) != null,
                .waiting = self.hasPendingLocked(end.child_id),
                .turn_waiting = self.inTurnWorkLocked(end.child_id),
                .unusable = if (end.failure) |*failure| std.mem.startsWith(u8, failure.view(), managed_owner.profile_unavailable_code) else false,
            };
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            facts.open = if (self.managed.state_store.load(a)) |loaded| open: {
                var registry = loaded;
                const child = registry.findById(end.child_id) orelse break :open false;
                facts.holds_work = end.startFailure() != null and child.active != null;
                break :open true;
            } else |err| unread: {
                debug_trace.eventf("mailbox", "idle_unknown", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
                break :unread false;
            };
            break :blk facts;
        };
        return facts;
    }

    /// What a report says about the work: the child's reply, or how it
    /// ended, with any text it had written.
    fn reportOutput(self: *Runtime, a: Allocator, end: managed_owner.WorkEnd) ![]const u8 {
        // A work that never began has no reply, and nothing it changed.
        if (end.startFailure()) |cause| return startFailedReport(a, startCauseText(cause), end.startMessages(), end.start_held);
        const saved = if (end.reply) |reply|
            reply
        else
            self.managedResultText(a, end.child_id, end.work_id) catch null;
        // An empty reply says nothing, so the report reads as if it had none.
        const text = if (saved) |value| (if (value.len > 0) value else null) else null;
        const output = switch (end.outcome) {
            .completed => return text orelse "The subagent ended its turn without a reply.",
            .lost => return lost_result,
            .failed => try formatFailedResult(a, if (end.failure) |*failure| failure.view() else null, text),
            .cancelled => try withPartial(a, cancelledSentence(end.end.cause), text),
            .interrupted => try withPartial(a, "fx stopped before it finished.", text),
        };
        // Work that ended early says what it already changed, so its parent
        // neither redoes it nor misses it. The list is extra: without it the
        // report still goes.
        const changed = (self.changedFiles(a, end.child_id, end.work_id) catch |err| unread: {
            debug_trace.eventf("mailbox", "report_files_unavailable", .{}, "child={s} work_id={s} err={s}", .{ end.child_id, end.work_id, @errorName(err) });
            break :unread null;
        }) orelse return output;
        return a.print("{s}\n\nFiles it changed before it ended: {s}", .{ output, changed });
    }

    /// The files work `work_id` changed, from its saved turn
    /// (`listChangedFiles`).
    fn changedFiles(self: *Runtime, a: Allocator, child_id: []const u8, work_id: []const u8) !?[]const u8 {
        const history = try self.children.parent.store.childHistory(a, child_id);
        return listChangedFiles(a, switch (turnForWork(history, work_id) orelse return null) {
            .assistant => |value| value.execution.files,
            .interrupted => |value| value.execution.files,
            .compacted_summary => return null,
        });
    }

    fn childName(self: *Runtime, a: Allocator, child_id: []const u8) ![]const u8 {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        if (registry.findById(child_id)) |child| return a.dupe(u8, child.agentName() orelse child_id);
        // A closed child is gone from the registry, but its close keeps its
        // name in the log, for a report owed from before it.
        return (try self.managed.state_store.closedName(a, child_id)) orelse child_id;
    }

    /// What became of the next message waiting for a child.
    const NextStart = union(enum) {
        /// Nothing waits for the child.
        none,
        /// It is saved as the child's next work, which carries this many of
        /// the parent's messages.
        saved: usize,
        /// It could not be saved as a work, so it never ran. The caller
        /// reports it to the owner as a failed start, with the lock released.
        dropped: FailedStart,
    };

    /// Makes the next message waiting for `child_id` its next work, which
    /// the child's slot runs at once. Returns `.saved` with how many of the
    /// parent's messages the work carries, `.none` when none waits, or
    /// `.dropped` when it could not be saved as a work (`dropStart`).
    fn startNextPendingLocked(self: *Runtime, child_id: []const u8) NextStart {
        const index = for (self.pending.items, 0..) |item, i| {
            if (std.mem.eql(u8, item.child_id, child_id)) break i;
        } else return .none;
        var item = self.takePendingLocked(index);
        defer item.deinit(self.alloc);
        const messages = 1 + self.absorbPendingLocked(&item, index);
        if (start_test_controls.nextWorkFails()) return self.dropStart(&item, error.OutOfMemory, messages);
        self.saveNextWorkLocked(&item) catch |err| return self.dropStart(&item, err, messages);
        debug_trace.eventf("mailbox", "next_turn", .{}, "child={s} work_id={s}", .{ child_id, item.work.id });
        return .{ .saved = messages };
    }

    /// Saves `item` as its child's next work. The registry lock is taken and
    /// released here, so the caller handles a failure with that lock free:
    /// `dropStart` asks the owner whether its tree is closed, and the owner's
    /// lock comes before the registry's (`managed_owner.zig`, the slot's end).
    fn saveNextWorkLocked(self: *Runtime, item: *const Pending) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        _ = try registry.startPersistentWork(self.alloc, item.agent, null, item.work);
        try self.managed.state_store.save(self.alloc, registry);
    }

    /// The messages waiting for `head`'s child behind it join the turn it
    /// starts, in order: one turn and one report.
    /// They arrive as one message, each in its own paragraph, with the
    /// newest root request for the reviewer. `from` is where the next of
    /// the child's waiting messages can be. Returns how many it joined.
    fn absorbPendingLocked(self: *Runtime, head: *Pending, from: usize) usize {
        var index = from;
        var joined_count: usize = 0;
        while (index < self.pending.items.len) {
            const next = &self.pending.items[index];
            if (!std.mem.eql(u8, next.child_id, head.child_id)) {
                index += 1;
                continue;
            }
            const joined = std.mem.concat(self.alloc, u8, &.{ head.work.message, "\n\n", next.work.message }) catch {
                debug_trace.logf("mailbox", "absorb skipped child={s} work_id={s} reason=out_of_memory", .{ head.child_id, next.work.id });
                return joined_count;
            };
            self.alloc.free(head.work.message);
            head.work.message = joined;
            std.mem.swap([]u8, &head.work.root_user_intent_context, &next.work.root_user_intent_context);
            std.mem.swap([][]u8, &head.work.root_user_messages, &next.work.root_user_messages);
            std.mem.swap(bool, &head.work.root_user_evidence_complete, &next.work.root_user_evidence_complete);
            debug_trace.eventf("mailbox", "absorbed", .{}, "child={s} work_id={s} into={s}", .{ head.child_id, next.work.id, head.work.id });
            var absorbed = self.takePendingLocked(index);
            self.forgetCallLocked(absorbed.work.id);
            absorbed.deinit(self.alloc);
            joined_count += 1;
        }
        return joined_count;
    }

    fn inTurnWorkLocked(self: *const Runtime, child_id: []const u8) bool {
        return self.findTurnWorkLocked(child_id) != null;
    }

    fn findTurnWorkLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.turn_works.items, 0..) |work, index| if (std.mem.eql(u8, work.child_id, child_id)) return index;
        return null;
    }

    /// A turn of a child's that its parent didn't start, as a work in the
    /// parent's log.
    const TurnWork = struct {
        child_id: []u8,
        work_id: []u8,
        started_by: reports.StartedBy,
        /// The child's own worker, which runs the turn, so the parent's
        /// stop can end it. Borrowed; null when the caller has none.
        worker: ?*worker_runtime.WorkerRuntime,
        /// False while the parent's work the child was finishing still
        /// holds it: this one opens in the log when that one ends.
        opened: bool,
        stopped_by: enum { none, parent, user } = .none,
        /// Set when the turn ended before its work could open, so it
        /// finishes as it opens. Owned reply.
        ended: ?struct { outcome: child_state.Outcome, reply: []u8 } = null,

        fn deinit(self: *TurnWork, alloc: Allocator) void {
            alloc.free(self.child_id);
            alloc.free(self.work_id);
            if (self.ended) |ended| alloc.free(ended.reply);
        }
    };

    /// Opens a work in the parent's log for a turn the user starts on
    /// `child_id`'s own screen, as every child turn is one. Null while a work of the parent's is going, which
    /// the user's message then joins, or when the child can't take one. Its
    /// end owes the parent a report only under `every_turn`, or when it
    /// fails or is interrupted (`reports.reportable`). `worker` runs the
    /// turn. The caller owns the id, and ends the work with `endUserWork`.
    pub fn beginUserWork(self: *Runtime, alloc: Allocator, child_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.isBusyLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, .user, worker, true) catch |err| {
            debug_trace.eventf("mailbox", "user_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    /// Opens a work in the parent's log for a turn `worker` began on
    /// `child_id` with no work going for it: the user's prompt it took after
    /// a hand-off, or a report from the child's own child. While the parent's last work for the child is still
    /// ending, the work opens as that one ends, and the parent's next message
    /// waits for it. Null when one is open already, or the child can't take
    /// one. The caller owns the id, and ends the work with `endUserWork`.
    pub fn beginTurnWork(self: *Runtime, alloc: Allocator, child_id: []const u8, started_by: reports.StartedBy, worker: ?*worker_runtime.WorkerRuntime) ?[]u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.inTurnWorkLocked(child_id) or self.closingIndexLocked(child_id) != null) return null;
        return self.openTurnWorkLocked(alloc, child_id, started_by, worker, !self.isBusyLocked(child_id)) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} err={s}", .{ child_id, @errorName(err) });
            return null;
        };
    }

    /// Who started `child_id`'s turn going now, when its parent didn't: the
    /// user on its screen, or its own child's report. Null when no such
    /// turn is going, as while it does work its parent sent.
    pub fn turnStartedBy(self: *Runtime, child_id: []const u8) ?reports.StartedBy {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const index = self.findTurnWorkLocked(child_id) orelse return null;
        return self.turn_works.items[index].started_by;
    }

    fn openTurnWorkLocked(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        started_by: reports.StartedBy,
        worker: ?*worker_runtime.WorkerRuntime,
        open_now: bool,
    ) ![]u8 {
        const suffix = try session_store.generateSessionId(self.alloc);
        defer self.alloc.free(suffix);
        const work_id = try alloc.print("{s}:{s}", .{ if (started_by == .user) "fxuser" else "fxwake", suffix });
        errdefer alloc.free(work_id);
        var work: TurnWork = .{
            .child_id = try self.alloc.dupe(u8, child_id),
            .work_id = undefined,
            .started_by = started_by,
            .worker = worker,
            .opened = open_now,
        };
        errdefer self.alloc.free(work.child_id);
        work.work_id = try self.alloc.dupe(u8, work_id);
        errdefer self.alloc.free(work.work_id);
        try self.turn_works.append(self.alloc, work);
        self.managed.noteStartChange();
        errdefer _ = self.turn_works.pop();
        const was_busy = self.isBusyLocked(child_id);
        try self.markBusyLocked(child_id);
        errdefer if (!was_busy) self.clearBusyLocked(child_id);
        // The save is the last step that can fail, so a failure leaves no
        // active work in the log with nothing behind it.
        if (open_now) try self.startTurnWorkInLog(child_id, work_id, started_by);
        debug_trace.eventfDynamic("mailbox", if (started_by == .user) "user_work" else "turn_work", .{}, "child={s} work_id={s} started_by={s} opened={}", .{ child_id, work_id, @tagName(started_by), open_now });
        return work_id;
    }

    /// Starts `work_id` as the child's work in the parent's log, saying who
    /// started it.
    fn startTurnWorkInLog(self: *Runtime, child_id: []const u8, work_id: []const u8, started_by: reports.StartedBy) !void {
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(self.alloc);
        defer registry.deinit(self.alloc);
        const child = registry.findById(child_id) orelse return error.ChildUnavailable;
        const agent = child.agentName() orelse return error.OneOffChild;
        _ = try registry.startPersistentWork(self.alloc, agent, null, .{
            .id = @constCast(work_id),
            .message = @constCast(""),
            .created_at_ms = io_mod.milliTimestamp(),
            .started_by = started_by,
        });
        try self.managed.state_store.save(self.alloc, registry);
    }

    /// Opens the turn work that waited for `child_id`'s ending work, as
    /// that work ends. `.ended` hands back one whose turn ended meanwhile,
    /// removed from the list, for the caller to finish.
    fn openWaitingTurnWorkLocked(self: *Runtime, child_id: []const u8) union(enum) { none, opened, ended: TurnWork } {
        const index = self.findTurnWorkLocked(child_id) orelse return .none;
        const work = &self.turn_works.items[index];
        if (work.opened) return .none;
        self.startTurnWorkInLog(child_id, work.work_id, work.started_by) catch |err| {
            debug_trace.eventf("mailbox", "turn_work_failed", .{}, "child={s} work_id={s} err={s}", .{ child_id, work.work_id, @errorName(err) });
            var dropped = self.turn_works.swapRemove(index);
            dropped.deinit(self.alloc);
            return .none;
        };
        work.opened = true;
        debug_trace.eventf("mailbox", "turn_work_opened", .{}, "child={s} work_id={s}", .{ child_id, work.work_id });
        if (work.ended == null) return .opened;
        return .{ .ended = self.turn_works.swapRemove(index) };
    }

    /// Ends the work `beginUserWork` or `beginTurnWork` opened, with the
    /// turn's `reply`, and starts the parent's next message waiting for the
    /// child. A work still waiting to open finishes as it opens.
    pub fn endUserWork(self: *Runtime, child_id: []const u8, work_id: []const u8, outcome: child_state.Outcome, reply: []const u8) void {
        var work = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.findTurnWorkLocked(child_id) orelse return;
            const item = &self.turn_works.items[index];
            if (!std.mem.eql(u8, item.work_id, work_id)) return;
            if (!item.opened) {
                const owned = self.alloc.dupe(u8, reply) catch "";
                item.ended = .{ .outcome = outcome, .reply = @constCast(owned) };
                debug_trace.eventf("mailbox", "turn_work_ended_early", .{}, "child={s} work_id={s} outcome={s}", .{ child_id, work_id, @tagName(outcome) });
                return;
            }
            break :blk self.turn_works.swapRemove(index);
        };
        defer work.deinit(self.alloc);
        var posted = self.finishTurnWork(work, outcome, reply);
        if (end_test_controls.settleArmed()) end_test_controls.holdBeforeSettle(child_id);
        // Runs after the lock below is released: a closing child's close is
        // written, then the owner's `wait` is nudged, so the child's busy
        // flag is clear and its close is written by then (`nudgeWaiter`).
        defer self.settleCloseThenNudge(child_id, !posted);
        // A message the slot could not start is ended and reported with the
        // lock released, and the next one waiting is tried.
        while (self.startPendingAfterTurn(child_id)) |failed| {
            defer failed.deinit(self.alloc);
            start_test_controls.failedStartEnded(child_id);
            _ = self.reportFailedStart(child_id, failed);
        }
        // A user's close after this turn's report left a note that nothing else delivers.
        if (self.deliverClosingDrop(child_id)) posted = true;
    }

    /// The last step of a user's turn's end: writes the child's close when
    /// it is closing, then nudges the owner's `wait` when `nudge` is set.
    /// When another thread is writing that close, the nudge is left to it,
    /// and it sends it once its write returns (`settleCloseFor`), so the
    /// wait is never nudged ahead of the write.
    fn settleCloseThenNudge(self: *Runtime, child_id: []const u8, nudge: bool) void {
        end_test_controls.holdBeforeCloseSettle(child_id);
        if (self.settleCloseFor(child_id, nudge) == .left) return;
        if (nudge) self.nudgeWaiter();
    }

    /// A waiting message for the child that never ran: a work that was saved
    /// and ended as failed, a message that could not be saved as a work at
    /// all, or messages lost before the slot kept them, with no work. `work_id`
    /// is owned by the caller.
    const FailedStart = struct {
        work_id: []u8,
        report_owed: bool,
        end: child_state.EndFacts,
        err: anyerror,
        /// How many of the parent's messages the work carried: the count the
        /// slot was started with, or the count lost before the slot kept them.
        messages: usize,
        /// Whether the work was saved in the registry, and so in the log: a
        /// message that could not be saved has no log entry to post it again.
        saved: bool,

        fn deinit(self: FailedStart, alloc: Allocator) void {
            alloc.free(self.work_id);
        }
    };

    /// Tells the owner of `failed` as a failed work whose messages never ran,
    /// and forgets the call that sent it. Call with no lock held. True when
    /// the sink took the report.
    fn reportFailedStart(self: *Runtime, child_id: []const u8, failed: FailedStart) bool {
        const posted = self.deliverEnd(.{
            .child_id = child_id,
            .work_id = failed.work_id,
            .outcome = .failed,
            .failure = execution.failureDiagnosticValue(managed_owner.start_failed_code, @errorName(failed.err)),
            .report_owed = failed.report_owed,
            .end = endWithUnrun(failed.end, failed.messages),
            .start_held = failed.err == error.ChildBusy,
        });
        // No report of it went out: nothing took one, or none was owed. A
        // work that was saved keeps an owed report in the log; a message that
        // was never saved is gone with this line.
        if (!posted or !failed.report_owed) debug_trace.logf("mailbox", "failed start not reported child={s} work_id={s} messages={d} error={s} owed={} saved={}: its messages never ran", .{ child_id, failed.work_id, failed.messages, @errorName(failed.err), failed.report_owed, failed.saved });
        self.forgetCall(failed.work_id);
        return posted;
    }

    /// Tells the owner of each leftover of `end` that could not be queued
    /// again, as a failed start: the owner was told the message joined the
    /// turn, and it never ran. Also tells it, as one failed start with no
    /// work, how many messages were lost before the slot kept them. Call with
    /// no lock held. True when the sink took a report.
    fn reportDroppedLeftovers(self: *Runtime, end: managed_owner.WorkEnd, drops: LeftoverDrops) bool {
        var posted = false;
        const owed = !self.managed.treeClosed();
        for (end.leftovers, 0..) |work, index| {
            if (!drops.has(index)) continue;
            // The id is the slot's, borrowed for the hook: nothing is freed here.
            if (self.reportFailedStart(end.child_id, .{
                .work_id = work.id,
                .report_owed = owed,
                .end = .{ .started_by = .parent },
                .err = drops.err,
                .messages = 1,
                .saved = false,
            })) posted = true;
        }
        if (drops.lost > 0 and self.reportFailedStart(end.child_id, .{
            .work_id = &.{},
            .report_owed = owed,
            .end = .{ .started_by = .parent },
            .err = error.OutOfMemory,
            .messages = drops.lost,
            .saved = false,
        })) posted = true;
        if (drops.beyond > 0) debug_trace.logf("mailbox", "leftovers dropped unreported child={s} count={d}: they could not be queued again and never ran", .{ end.child_id, drops.beyond });
        return posted;
    }

    /// Starts the next message waiting for `child_id` as a slot's work, after
    /// the turn the user or a child's report started has ended. Null when
    /// that is done, or nothing waits, which leaves the child idle. One that
    /// could not start is ended as failed, and one that could not be saved as
    /// a work is returned as failed without a work. The caller reports either:
    /// the parent was told it was queued, so it must not vanish.
    fn startPendingAfterTurn(self: *Runtime, child_id: []const u8) ?FailedStart {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) {
            // A closing child takes no next work, as when a slot's work ends
            // (`endClosingWorkLocked`): what waits for it is dropped and it stops
            // counting as working. The close is written below, once nothing
            // of it runs, and the owner's `wait` is nudged after that.
            _ = self.dropPendingLocked(child_id, "closed");
            self.clearBusyLocked(child_id);
            return null;
        }
        const messages = switch (self.startNextPendingLocked(child_id)) {
            .none => {
                self.clearBusyLocked(child_id);
                return null;
            },
            // It was never saved, so there is no work to end. Busy stays set:
            // the next waiting message, if any, starts now.
            .dropped => |dropped| return dropped,
            .saved => |count| count,
        };
        _ = self.managed.start(child_id, messages) catch |err| {
            debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} error={s} messages={d}", .{ child_id, @errorName(err), messages });
            const ended = self.managed.endUnstarted(child_id, null, err, true, messages) orelse {
                // The registry keeps the work running, and nothing can
                // report it.
                debug_trace.logf("mailbox", "waiting message lost child={s} messages={d} error={s}: its start failed and the failure could not be recorded", .{ child_id, messages, @errorName(err) });
                self.clearBusyLocked(child_id);
                return null;
            };
            // Busy stays set: the next waiting message, if any, starts now.
            return .{ .work_id = ended.work_id, .report_owed = ended.report_owed, .end = ended.end, .err = err, .messages = messages, .saved = true };
        };
        return null;
    }

    /// Finishes `work` in the log and posts its report, if it owes one. True
    /// when the sink took a post (`deliverEnd`).
    fn finishTurnWork(self: *Runtime, work: TurnWork, outcome: child_state.Outcome, reply: []const u8) bool {
        const finished = self.managed.finishTurnWork(work.child_id, work.work_id, outcome, work.started_by, switch (work.stopped_by) {
            .none => .none,
            .parent => .parent,
            .user => .user,
        });
        return self.deliverEnd(.{
            .child_id = work.child_id,
            .work_id = work.work_id,
            .outcome = outcome,
            .report_owed = finished.report_owed,
            .reply = reply,
            .end = finished.end,
        });
    }

    /// A waiting message that could not be made a work. It is not dropped in
    /// silence: its facts go to the caller, which reports it as a failed
    /// start. The call that sent it stays remembered until then, so the
    /// report names it.
    fn dropStart(self: *Runtime, item: *Pending, err: anyerror, messages: usize) NextStart {
        debug_trace.eventf("mailbox", "dropped", .{}, "child={s} work_id={s} reason={s} messages={d}", .{ item.child_id, item.work.id, @errorName(err), messages });
        // The id moves to the caller, so nothing is allocated here.
        const work_id = item.work.id;
        item.work.id = &.{};
        return .{ .dropped = .{
            .work_id = work_id,
            .report_owed = !self.managed.treeClosed(),
            .end = .{ .started_by = item.work.started_by },
            .err = err,
            .messages = messages,
            .saved = false,
        } };
    }

    /// `wait`: blocks on the caller's own worker until a report or message
    /// is queued for it, a child's work ends with nothing to post, or the
    /// caller is stopped. Returns at once when nothing can still arrive.
    fn waitForMail(self: *Runtime, alloc: Allocator, options: ExecuteOptions) !ManagedExecutionResult {
        const worker = options.caller_worker orelse return self.refuse(alloc, .wait_unavailable);
        if (try self.holdForUserAnswer(options)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=user_answer_owed", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = answer_owed });
        }
        // Registered first, so a child that ends before the wait starts
        // still ends it.
        self.setWaiter(worker);
        defer self.setWaiter(null);
        if (self.nothingCanArrive(worker)) {
            debug_trace.eventf("mailbox", "wait_skipped", .{}, "agent={s} reason=quiet", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive });
        }
        // The ones it waits for, named in its result for its row.
        var roster_arena = std.heap.ArenaAllocator.init(alloc);
        defer roster_arena.deinit();
        const waited_for = try self.roster(roster_arena.allocator(), true);
        debug_trace.eventf("mailbox", "wait_begin", .{}, "agent={s}", .{self.ownerName()});
        const wake = self.awaitPost(worker) orelse {
            debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason=quiet", .{self.ownerName()});
            return self.encodeManaged(alloc, .{ .ok = true, .result = nothing_can_arrive, .subagents = waited_for });
        };
        // Mail joins the owner's running turn only where the host marks its
        // turns; elsewhere, as in ACP, it starts the next one, and the owner
        // must end this turn to read it (`tests/tla/subagent/MainMail.tla`
        // WaitHonest).
        const read: MailRead = if (wake == .posted and worker.queuedMailJoinsTurn()) .this_turn else .next_turn;
        const senders: MailSenders = if (wake == .posted) worker.queuedAuthors() else .empty;
        debug_trace.eventf("mailbox", "wait_end", .{}, "agent={s} reason={s} said={s} user={} parent={} child={}", .{
            self.ownerName(),
            @tagName(wake),
            if (read == .this_turn) "follows" else "next",
            senders.contains(.user),
            senders.contains(.parent),
            senders.contains(.child),
        });
        return switch (wake) {
            .posted => self.encodeManaged(alloc, .{
                .ok = true,
                .result = try mailArrivedText(roster_arena.allocator(), senders, read),
                .subagents = waited_for,
            }),
            // The wake names the restart's nudge, read with it under the
            // worker's lock: a cancel that lands after it still leaves this
            // wait ended by the restart.
            .nudged => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(false), .subagents = waited_for }),
            .nudged_for_restart => self.encodeManaged(alloc, .{ .ok = true, .result = nudgedWaitResult(true), .subagents = waited_for }),
            .stopped => error.Cancelled,
        };
    }

    /// The names of this host's open subagents, or of those working when
    /// `working_only`, joined with ", " in the order `status` lists them, for
    /// the row of a call that concerns them all. Null when there are none.
    /// Reads what `status` reads, under the same locks, so any thread may
    /// call it. The caller owns the result.
    pub fn rosterNames(self: *Runtime, alloc: Allocator, working_only: bool) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const names = try self.roster(arena.allocator(), working_only);
        if (names.len == 0) return null;
        return try std.mem.join(alloc, ", ", names);
    }

    /// The names `rosterNames` joins, allocated in `alloc`.
    fn roster(self: *Runtime, alloc: Allocator, working_only: bool) ![]const []const u8 {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        return self.rosterOf(alloc, registry, working_only);
    }

    /// `roster` for a caller that holds the admission mutex and has loaded
    /// `registry` under the registry lock.
    fn rosterOf(self: *Runtime, alloc: Allocator, registry: child_state.Registry, working_only: bool) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (working_only and !self.isBusyLocked(child.id)) continue;
            try names.append(alloc, name);
        }
        return names.items;
    }

    /// How long a team note is good for. A `kept` note is built for one turn of
    /// the owner and returned for the rest of it; a `fresh` one is built for
    /// each request.
    const NoteKind = enum { kept, fresh };

    /// The refusal for `stop`, `close`, or `status` naming `agent`, which no
    /// open subagent bears: it names the open ones. Takes the locks itself, so
    /// the caller holds neither.
    fn refuseNotOpen(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const open = try self.roster(scratch.allocator(), false);
        return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = agent, .open = open } } });
    }

    /// What a subagent is doing, as `status` says it.
    const ChildState = enum {
        awaiting_approval,
        awaiting_answer,
        working,
        interrupted,
        finished,
        idle,
        /// The registry holds a work for the child that nothing runs, because
        /// an end could not be recorded. Messages to it are refused until a
        /// restart clears it.
        refusing,

        fn label(self: ChildState) []const u8 {
            return switch (self) {
                .awaiting_approval => "waiting for an approval",
                .awaiting_answer => "waiting for the user's answer",
                .working => "working",
                .interrupted => "interrupted",
                .finished => "finished",
                .idle => "idle",
                .refusing => "refuses messages until fx restarts",
            };
        }

        /// The state as a row of the team note says it. Neither the start nor
        /// the end of an approval or question wait reaches the owner during
        /// its turn, so a kept note shows each row as it was when the turn
        /// started. Only a waiting row says so: it is the row the owner could
        /// act on wrongly, by asking the user to answer a prompt already
        /// answered. A row that reads working after a wait began is as on
        /// main, and `status` shows the wait.
        fn noteLabel(self: ChildState, kind: NoteKind) []const u8 {
            return switch (kind) {
                .fresh => self.label(),
                .kept => switch (self) {
                    inline .awaiting_approval, .awaiting_answer => |state| comptime state.label() ++ " when this turn started",
                    .working, .interrupted, .finished, .idle, .refusing => self.label(),
                },
            };
        }
    };

    /// The children whose running turns wait for the user to answer a
    /// permission request or a question now, which `childStateLocked`
    /// reports as waiting, not working. In the app a child's request waits on
    /// its own agent's worker and the registry says nothing of it, so this
    /// reads the workers: the owner's, for the parent's works, and those of
    /// the turns the user started on a child's screen. (ACP and `fx ask` keep
    /// the approval in the registry as `.awaiting_approval`.) Call it under
    /// `admission_mutex` and before taking the state-store lock
    /// (`managed_owner.Owner.userWaits`). The result is in `alloc`, which
    /// should be an arena.
    fn userWaitsLocked(self: *Runtime, alloc: Allocator) ![]const managed_owner.Owner.UserWaiting {
        var waits: std.ArrayList(managed_owner.Owner.UserWaiting) = .empty;
        for (self.turn_works.items) |work| {
            const worker = work.worker orelse continue;
            const waiting_for = worker.userWait() orelse continue;
            try waits.append(alloc, .{ .child_id = work.child_id, .wait = waiting_for });
        }
        try waits.appendSlice(alloc, try self.managed.userWaits(alloc));
        return waits.items;
    }

    /// Under `admission_mutex`. `waits` is what `userWaitsLocked` returned
    /// while the lock was held.
    fn childStateLocked(self: *const Runtime, child: child_state.Child, waits: []const managed_owner.Owner.UserWaiting) ChildState {
        // The registry holds a work that nothing runs: an end could not be
        // recorded. Nothing starts or ends it, and its messages are refused,
        // until a restart clears it.
        const open = child.phase == .running or child.phase == .awaiting_approval;
        if (open and !self.isBusyLocked(child.id) and !self.inTurnWorkLocked(child.id)) return .refusing;
        if (child.phase == .awaiting_approval) return .awaiting_approval;
        if (self.isBusyLocked(child.id)) {
            // A wait counts only while the child works, so one a turn's end
            // left behind could not outlast it.
            for (waits) |entry| if (std.mem.eql(u8, entry.child_id, child.id)) return switch (entry.wait) {
                .approval => .awaiting_approval,
                .question => .awaiting_answer,
            };
            return .working;
        }
        return switch (child.phase) {
            .interrupted => .interrupted,
            .finished => .finished,
            else => .idle,
        };
    }

    /// How many idle subagents a new subagent's start names; it counts the
    /// rest.
    const max_named_idle: usize = 8;

    /// The names of this host's subagents other than `except_child_id` that
    /// `status` would list as idle with no message waiting, in its order:
    /// those a new subagent's start names
    /// (`tests/tla/subagent/StopMessage.tla` NamesTheIdle). Allocated in
    /// `alloc`, which should be an arena: the registry it reads stays there.
    fn idleOthers(self: *Runtime, alloc: Allocator, except_child_id: []const u8) ![]const IdleEntry {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var entries: std.ArrayList(IdleEntry) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (std.mem.eql(u8, child.id, except_child_id)) continue;
            if (self.closingIndexLocked(child.id) != null or self.hasPendingLocked(child.id)) continue;
            // A child that waits for the user is busy, so it is not idle
            // whichever way it waits.
            if (self.childStateLocked(child, &.{}) != .idle) continue;
            try entries.append(alloc, .{ .name = name, .purpose = child.purpose });
        }
        return entries.items;
    }

    /// How many subagents the owner's list names; it counts the rest.
    const max_team_listed: usize = 20;

    /// The owner's subagents as one runtime note: each one's name, what it
    /// is doing, how its last work ended, and what it is for, with how to
    /// manage them. Null when it has none. The note for the owner's turn
    /// `turn_id` is built once and kept for the rest of that turn, so a
    /// request's runtime context changes only when a turn starts
    /// (`src/core/agent/runtime/runtime_context.zig`); a report or a new
    /// start tells the owner of a change within the turn. A row of the kept
    /// note that waits for the user says so "when this turn started", since
    /// neither the start nor the end of a wait tells the owner
    /// (`ChildState.noteLabel`). A `turn_id` of 0, as in ACP, whose turns
    /// have no id here, builds it afresh each time, and its rows say no more
    /// than `status` does. The note is in `alloc`.
    pub fn teamNote(self: *Runtime, alloc: Allocator, turn_id: u64) Allocator.Error!?[]u8 {
        if (turn_id != 0) {
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_turn == turn_id) return if (self.team_note) |note| try alloc.dupe(u8, note) else null;
        }
        const started = io_mod.nanoTimestamp();
        var scratch = std.heap.ArenaAllocator.init(self.alloc);
        defer scratch.deinit();
        const kind: NoteKind = if (turn_id == 0) .fresh else .kept;
        const built = self.buildTeamNote(scratch.allocator(), kind) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                // The note is extra: a turn goes without it.
                debug_trace.eventf("subagent", "team_note_unavailable", .{}, "agent={s} turn={d} err={s}", .{ self.ownerName(), turn_id, @errorName(err) });
                return null;
            },
        };
        debug_trace.eventf("subagent", "team_note", .{}, "agent={s} turn={d} listed={d} more={d} bytes={d} build_us={d}", .{
            self.ownerName(),                 turn_id,                                           built.listed, built.more,
            if (built.note) |n| n.len else 0, @divTrunc(io_mod.nanoTimestamp() - started, 1000),
        });
        if (turn_id != 0) {
            const kept = if (built.note) |note| try self.alloc.dupe(u8, note) else null;
            self.team_mutex.lockUncancelable(io_mod.getIo());
            defer self.team_mutex.unlock(io_mod.getIo());
            if (self.team_note) |old| self.alloc.free(old);
            self.team_note = kept;
            self.team_turn = turn_id;
        }
        return if (built.note) |note| try alloc.dupe(u8, note) else null;
    }

    const BuiltTeam = struct { note: ?[]const u8, listed: usize, more: usize };

    /// Reads the registry under the same locks as `status`.
    fn buildTeamNote(self: *Runtime, alloc: Allocator, kind: NoteKind) !BuiltTeam {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const waits = try self.userWaitsLocked(alloc);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = try self.managed.state_store.load(alloc);
        var rows: std.ArrayList(TeamRow) = .empty;
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            try rows.append(alloc, .{
                .name = name,
                .state = self.childStateLocked(child, waits).noteLabel(kind),
                .outcome = if (child.last_outcome) |outcome| @tagName(outcome) else null,
                .purpose = child.purpose,
            });
        }
        if (rows.items.len == 0) return .{ .note = null, .listed = 0, .more = 0 };
        const listed = @min(rows.items.len, max_team_listed);
        return .{ .note = try teamNoteText(alloc, rows.items, max_team_listed), .listed = listed, .more = rows.items.len - listed };
    }

    /// `status`: each subagent, or the one named, with what it is doing.
    fn statusOf(self: *Runtime, alloc: Allocator, agent: ?[]const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.Io.Writer.Allocating = .init(a);
        var listed: usize = 0;
        // The open subagents a status that names none reports on, named in
        // its result for its row.
        var open: std.ArrayList([]const u8) = .empty;
        // Read before the locks below: the owner takes the registry's lock
        // under its own mutex.
        const calls = try self.managed.currentCalls(a);
        const now_ms = io_mod.milliTimestamp();
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const waits = try self.userWaitsLocked(a);
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(a);
        for (registry.children) |child| {
            const name = child.agentName() orelse continue;
            if (self.closingIndexLocked(child.id) != null) continue;
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            if (agent == null) try open.append(a, name);
            var waiting: usize = 0;
            for (self.pending.items) |item| {
                if (std.mem.eql(u8, item.child_id, child.id)) waiting += 1;
            }
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            out.writer.print("{s}: {s}", .{ name, self.childStateLocked(child, waits).label() }) catch return error.OutOfMemory;
            if (self.isBusyLocked(child.id)) for (calls) |entry| {
                if (!std.mem.eql(u8, entry.child_id, child.id)) continue;
                out.writer.print(", in {s} for ", .{entry.call.label()}) catch return error.OutOfMemory;
                activity_status.writeElapsed(&out.writer, @intCast(entry.call.runningMs(now_ms) / std.time.ms_per_s)) catch return error.OutOfMemory;
                break;
            };
            if (waiting > 0) out.writer.print(", {d} waiting message{s}", .{ waiting, if (waiting == 1) "" else "s" }) catch return error.OutOfMemory;
            if (child.last_outcome) |outcome| out.writer.print(", last work {s}", .{@tagName(outcome)}) catch return error.OutOfMemory;
            out.writer.print(", reports {s}", .{@tagName(child.report_rule)}) catch return error.OutOfMemory;
            if (child.purpose) |purpose| out.writer.print(". For: {s}", .{purpose}) catch return error.OutOfMemory;
            listed += 1;
        }
        for (self.user_closed.items) |name| {
            if (agent) |wanted| if (!std.mem.eql(u8, wanted, name)) continue;
            // A close that couldn't be saved left the child in place.
            if (registry.findPersistent(name) != null) continue;
            if (listed > 0) out.writer.writeByte('\n') catch return error.OutOfMemory;
            out.writer.print("{s}: closed by the user; a message to it starts a new one with no history", .{name}) catch return error.OutOfMemory;
            listed += 1;
        }
        if (agent) |wanted| if (listed == 0) {
            const open_now = try self.rosterOf(a, registry, false);
            return self.refuse(alloc, .{ .child_unavailable = .{ .not_open = .{ .agent = wanted, .open = open_now } } });
        };
        if (listed == 0) out.writer.writeAll("No subagents yet.") catch return error.OutOfMemory;
        return self.encodeManaged(alloc, .{ .ok = true, .result = out.written(), .subagents = if (agent == null) open.items else null });
    }

    /// `stop`: ends the named child's running turn, which then owes no
    /// report, and drops the messages waiting for it.
    fn stopChild(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const dropped, const stopped = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const waiting = self.dropPendingLocked(child_id, "stopped");
            // The stopped turn's unread messages go with it, so they count
            // too, and so do the messages its slot keeps or carries into the
            // next work, all in the owner's one step (`Owner.stop`,
            // `tests/tla/subagent/StopMessage.tla` NoSilentLoss). A work that
            // already ended is the other case: the slot keeps what the turn
            // never took until the end hook, and `takeDropped` counts it.
            const unread = self.managed.stop(child_id);
            end_test_controls.holdInStop(child_id);
            if (unread) |count| break :blk .{ waiting + count, true };
            break :blk .{ waiting + self.managed.takeDropped(child_id), self.stopTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, stopped_approval_feedback);
        debug_trace.eventf("mailbox", "stop", .{}, "target={s} by=parent running={} dropped={d}", .{ child_id, stopped, dropped });
        const dropped_text = switch (dropped) {
            0 => "",
            1 => "the message waiting for it was dropped",
            else => try a.print("the {d} messages waiting for it were dropped", .{dropped}),
        };
        const text = if (stopped)
            try a.print("Stopped {s}: its turn ended{s}{s}.", .{ agent, if (dropped > 0) ", and " else "", dropped_text })
        else
            try a.print("{s} was not working{s}{s}.", .{ agent, if (dropped > 0) "; " else "", dropped_text });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    /// `approve` and `deny`: answers the one approval request `agent` waits
    /// on. `approve` carries the parent's own authority (RULES.md R4.1,
    /// R4.3): the subagent's exact call is checked as if the parent made it,
    /// and a check that refuses, fails, or cannot be made refuses the request
    /// (R4.2). `deny` only refuses, so it needs no check. The request is
    /// allowed once, or refused with the reason the child reads.
    fn answerApproval(
        self: *Runtime,
        alloc: Allocator,
        agent: []const u8,
        decision: types.ToolPermissionDecision,
        feedback: ?[]const u8,
        approval_check: ?ApprovalCheck,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        var pending = (try self.approvals.firstPendingForChild(a, child_id)) orelse
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s} has no approval request waiting.", .{agent}),
            });
        defer pending.deinit(a);
        const label = pending.request.view().label;
        // No lock is held here: the check can wait for the user or the
        // reviewer. The request can end meanwhile, which `resolve` reports.
        var unchecked = approval_check == null;
        var denial: ?[]const u8 = null;
        if (decision != .deny) {
            if (approval_check) |check| {
                denial = check.check_fn(check.context, a, pending.call) catch |err| blk: {
                    debug_trace.logf("subagent", "approval check failed agent={s} err={s}", .{ agent, @errorName(err) });
                    unchecked = true;
                    break :blk null;
                };
            }
        }
        if (decision != .deny and (unchecked or denial != null)) {
            const reason = denial orelse unchecked_approval_feedback;
            const resolution = self.approvals.resolve(
                pending.request_id,
                pending.child_id,
                .deny,
                reason,
                io_mod.milliTimestamp(),
            ) catch |err| switch (err) {
                // The request ended while the check ran: its worker is gone, so
                // the answer has nowhere to go, and the parent must not read
                // otherwise.
                error.RequestNotFound => {
                    debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                    return self.encodeManaged(alloc, .{
                        .ok = true,
                        .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                    });
                },
                else => |other| {
                    debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                    return self.encodeManaged(alloc, .{
                        .ok = false,
                        .error_code = "approval_not_answered",
                        .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                    });
                },
            };
            if (resolution == .rejected) {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            }
            const text = if (denial) |why|
                try a.print("Refused {s}'s request: {s}. Your permissions did not allow it: {s}", .{ agent, label, why })
            else
                try a.print("Refused {s}'s request: {s}. fx cannot check it against your permissions here.", .{ agent, label });
            return self.encodeManaged(alloc, .{ .ok = true, .result = text });
        }
        const resolution = self.approvals.resolve(
            pending.request_id,
            pending.child_id,
            decision,
            feedback,
            io_mod.milliTimestamp(),
        ) catch |err| switch (err) {
            // The request ended before this answer: the child already stopped
            // waiting, and the parent must not read otherwise.
            error.RequestNotFound => {
                debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=request_ended", .{agent});
                return self.encodeManaged(alloc, .{
                    .ok = true,
                    .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
                });
            },
            else => |other| {
                debug_trace.logf("subagent", "approval answer failed agent={s} err={s}", .{ agent, @errorName(other) });
                return self.encodeManaged(alloc, .{
                    .ok = false,
                    .error_code = "approval_not_answered",
                    .result = try a.print("fx could not answer {s}'s approval request: {s}. Call status, then try again.", .{ agent, @errorName(other) }),
                });
            },
        };
        if (resolution == .rejected) {
            debug_trace.eventf("subagent", "approval_answer_dropped", .{}, "agent={s} reason=worker_gone", .{agent});
            return self.encodeManaged(alloc, .{
                .ok = true,
                .result = try a.print("{s}'s request: {s} is no longer waiting.", .{ agent, label }),
            });
        }
        const text = if (decision == .deny)
            try a.print("Refused {s}'s request: {s}.", .{ agent, label })
        else
            try a.print("Allowed {s}'s request: {s}.", .{ agent, label });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    /// Refuses the request `child_id` waits on, with the reason it reads, once a
    /// stop or close has cancelled its turn. The cancel must come first: the
    /// refusal wakes the child, and a child that woke before its turn's cancel
    /// would save the call as refused, not cancelled
    /// (`tests/tla/subagent/ParentApproval.tla` StopSavesCancelled). A turn on
    /// the child's own agent is already declined by its cancel, so this only
    /// drops its request then. Call with no lock held: `refuseChild` takes only
    /// the registry's mutex and releases it before it answers the worker, so
    /// it cannot cycle with the note path (worker, then registry) or a stop
    /// (admission, then owner, then worker).
    fn refuseAfterCancel(self: *Runtime, child_id: []const u8, feedback: []const u8) void {
        _ = self.approvals.refuseChild(child_id, feedback);
    }

    /// Ends the turn of a work the parent didn't start, as its `stop`
    /// ends one it did: the work owes no report.
    fn stopTurnWorkLocked(self: *Runtime, child_id: []const u8) bool {
        const index = self.findTurnWorkLocked(child_id) orelse return false;
        const work = &self.turn_works.items[index];
        work.stopped_by = .parent;
        if (work.worker) |worker| {
            // The child's own log keeps the stop's cancel (D108).
            worker.noteDurableCancel();
            worker.requestTurnCancel();
        }
        return true;
    }

    /// Who closes a child: its parent's `close`, or the user from the
    /// agent list.
    pub const CloseBy = enum { parent, user };

    /// What a close found: whether the child's work was running, and how
    /// many of the parent's messages waiting for it were dropped.
    pub const Closed = struct { stopped: bool, dropped: usize };

    /// Closes child `child_id` for good: the parent's messages waiting for
    /// it are dropped, its running work or turn is stopped, and once nothing
    /// of it runs the close is written to the parent's log and it leaves
    /// this host's children (`child_state.Store.close`). The parent's close
    /// owes no report; the user's close of work the parent started reports
    /// that the user closed it. The app drops the child's agent once it
    /// takes the child from `takeClosed`. False when there is no such child.
    pub fn closeChild(self: *Runtime, child_id: []const u8, by: CloseBy) !?Closed {
        var name_buf: [domain.max_agent_name_bytes]u8 = undefined;
        const name: ?[]const u8 = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(self.alloc);
            defer registry.deinit(self.alloc);
            const child = registry.findById(child_id) orelse return null;
            const value = child.agentName() orelse break :blk null;
            @memcpy(name_buf[0..value.len], value);
            break :blk name_buf[0..value.len];
        };
        const result: Closed, const settle_now = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            if (self.closingIndexLocked(child_id) != null) break :blk .{ .{ .stopped = false, .dropped = 0 }, false };
            const owned = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(owned);
            const unseen = try self.alloc.dupe(u8, child_id);
            errdefer self.alloc.free(unseen);
            try self.closing.ensureUnusedCapacity(self.alloc, 1);
            try self.closed_unseen.ensureUnusedCapacity(self.alloc, 1);
            const dropped = self.dropPendingLocked(child_id, "closed");
            // A message waiting for the closed child's start is refused by
            // its own call, so the close does not count it.
            for (self.start_waits.items) |wait| {
                if (std.mem.eql(u8, wait.child_id, child_id)) wait.closed = true;
            }
            // The parent's close drops the closed turn's unread messages and
            // the ones its slot keeps or carries into the next work, and counts
            // them in the owner's one step, as its stop does. A user's close that
            // ends a running work counts none of them here: the slot's end counts
            // them for the work's report (`WorkEnd.dropped_by_user`). A close that
            // finds the work ended counts what the slot keeps (`takeDropped`).
            var unread: usize = 0;
            var ended_turn = false;
            const stopped = switch (by) {
                .parent => if (self.managed.stop(child_id)) |count| ended: {
                    unread = count;
                    ended_turn = true;
                    break :ended true;
                } else false,
                .user => user: {
                    ended_turn = self.managed.closeByUser(child_id);
                    break :user ended_turn;
                },
            } or self.stopTurnWorkLocked(child_id);
            if (by == .parent) end_test_controls.holdInStop(child_id);
            if (!ended_turn) unread += self.managed.takeDropped(child_id);
            // A user's close tells the parent what it dropped, as a stop does,
            // and keeps the name for main's status and its next message to it.
            if (by == .user) {
                self.noteUserDropLocked(child_id, dropped + unread, true);
                if (name) |value| self.noteUserClosedLocked(value);
            }
            self.closing.appendAssumeCapacity(.{ .id = owned });
            // A message waiting for the closed child's start is refused now.
            self.managed.noteStartChange();
            self.closed_unseen.appendAssumeCapacity(unseen);
            self.closed_waiting.store(true, .release);
            debug_trace.eventf("mailbox", "close", .{}, "target={s} by={s} running={} dropped={d}", .{ child_id, @tagName(by), stopped, dropped + unread });
            break :blk .{ .{ .stopped = stopped, .dropped = dropped + unread }, !self.isBusyLocked(child_id) and !self.inTurnWorkLocked(child_id) };
        };
        self.refuseAfterCancel(child_id, if (by == .user) user_closed_approval_feedback else parent_closed_approval_feedback);
        if (settle_now and !self.settleClose(child_id)) return error.CloseNotSaved;
        return result;
    }

    /// `close`: closes the named child for good (`closeChild`).
    fn closeNamed(self: *Runtime, alloc: Allocator, agent: []const u8) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        } orelse return self.refuseNotOpen(alloc, agent);
        const closed = (self.closeChild(child_id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => return self.encodeManaged(alloc, .{
                .ok = false,
                .error_code = "close_not_saved",
                .result = try a.print("The close of {s} couldn't be saved, so it is still open.", .{agent}),
            }),
            else => return err,
        }) orelse return self.refuseNotOpen(alloc, agent);
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            else => try a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}),
        };
        const text = try a.print("Closed {s}{s}.{s} A later message to {s} starts a new one.", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
            agent,
        });
        return self.encodeManaged(alloc, .{ .ok = true, .result = text });
    }

    const CloseChildFn = *const fn (*Runtime, []const u8, CloseBy) anyerror!?Closed;

    const BatchCloseState = struct {
        closed_count: usize = 0,
        lines_written: usize = 0,
        any_not_open: bool = false,
        any_not_saved: bool = false,
        first_err: ?anyerror = null,
    };

    fn callCloseChild(self: *Runtime, child_id: []const u8, by: CloseBy) anyerror!?Closed {
        return self.closeChild(child_id, by);
    }

    fn recordBatchCloseError(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
        child_id: ?[]const u8,
        err: anyerror,
    ) Allocator.Error!void {
        if (state.first_err == null) state.first_err = err;
        debug_trace.logf(
            "mailbox",
            "close failed child={s} agent={s} err={s}",
            .{ child_id orelse "unknown", agent, @errorName(err) },
        );
        // An allocating writer fails only when it cannot grow.
        writer.print("The close of {s} failed, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    fn recordBatchNotOpen(
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        agent: []const u8,
    ) !void {
        writer.print("No open subagent is named \"{s}\".\n", .{agent}) catch return error.OutOfMemory;
        state.lines_written += 1;
        state.any_not_open = true;
    }

    fn closeManyAgent(
        self: *Runtime,
        a: Allocator,
        agent: []const u8,
        writer: *std.Io.Writer,
        state: *BatchCloseState,
        close_fn: CloseChildFn,
    ) !void {
        const child_id = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            var registry = try self.managed.state_store.load(a);
            const child = registry.findPersistent(agent) orelse break :blk null;
            break :blk try a.dupe(u8, child.id);
        };
        const id = child_id orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const closed_opt = close_fn(self, id, .parent) catch |err| switch (err) {
            error.CloseNotSaved => {
                writer.print("The close of {s} couldn't be saved, so it is still open.\n", .{agent}) catch return error.OutOfMemory;
                state.lines_written += 1;
                state.any_not_saved = true;
                return;
            },
            error.OutOfMemory => return error.OutOfMemory,
            else => return recordBatchCloseError(writer, state, agent, id, err),
        };
        const closed = closed_opt orelse {
            try recordBatchNotOpen(writer, state, agent);
            return;
        };
        const dropped_text = switch (closed.dropped) {
            0 => "",
            1 => " The message waiting for it was dropped.",
            // Child already closed; keep the closed line without the count suffix on OOM.
            else => a.print(" The {d} messages waiting for it were dropped.", .{closed.dropped}) catch "",
        };
        state.closed_count += 1;
        writer.print("Closed {s}{s}.{s}\n", .{
            agent,
            if (closed.stopped) ", ending its turn" else "",
            dropped_text,
        }) catch return error.OutOfMemory;
        state.lines_written += 1;
    }

    /// `close` with `agents`: closes each unique name in order, reporting one
    /// line per name and ending with the reopen note.
    fn closeMany(self: *Runtime, alloc: Allocator, agents_list: []const []const u8) !ManagedExecutionResult {
        return self.closeManyWith(alloc, agents_list, callCloseChild);
    }

    fn batchRoster(self: *Runtime, alloc: Allocator) ![]const []const u8 {
        if (comptime @import("builtin").is_test) {
            if (self.test_batch_roster_error) |err| return err;
        }
        return self.roster(alloc, false);
    }

    fn closeManyWith(
        self: *Runtime,
        alloc: Allocator,
        agents_list: []const []const u8,
        close_fn: CloseChildFn,
    ) !ManagedExecutionResult {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();

        var out: std.Io.Writer.Allocating = .init(a);
        var state: BatchCloseState = .{};

        for (agents_list) |agent| {
            const closed_before = state.closed_count;
            self.closeManyAgent(a, agent, &out.writer, &state, close_fn) catch |err| {
                // Once close_fn closed the child, never report it as failed/open.
                if (state.closed_count > closed_before) return error.OutOfMemory;
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try recordBatchCloseError(&out.writer, &state, agent, null, err);
            };
        }

        if (state.lines_written == 0) {
            return state.first_err orelse error.Unexpected;
        }

        if (state.any_not_open) {
            if (self.batchRoster(a)) |open| {
                refusal.writeOpenRoster(&out.writer, open) catch return error.OutOfMemory;
                out.writer.writeByte('\n') catch return error.OutOfMemory;
            } else |err| {
                if (state.closed_count == 0) return err;
                debug_trace.logf("mailbox", "batch close roster skipped err={s}", .{@errorName(err)});
            }
        }
        out.writer.writeAll("A later message to a closed name starts a new one.") catch return error.OutOfMemory;

        if (state.closed_count > 0) {
            return self.encodeManaged(alloc, .{ .ok = true, .result = out.written() });
        }
        const err_code: []const u8 = if (state.any_not_saved)
            "close_not_saved"
        else if (!state.any_not_open and state.first_err != null)
            @tagName(std.meta.Tag(refusal.Refusal).host_failure)
        else
            @tagName(std.meta.Tag(refusal.Refusal).child_unavailable);
        return self.encodeManaged(alloc, .{
            .ok = false,
            .error_code = err_code,
            .result = out.written(),
        });
    }

    /// Whether a child was closed since the last `takeClosed`.
    pub fn hasClosed(self: *const Runtime) bool {
        return self.closed_waiting.load(.acquire);
    }

    /// The children closed or closing since the last call, for the app to
    /// drop their agents. The caller owns the ids. Cheap when none is.
    pub fn takeClosed(self: *Runtime, alloc: Allocator) ![][]u8 {
        if (!self.closed_waiting.load(.acquire)) return &.{};
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        const ids = try alloc.alloc([]u8, self.closed_unseen.items.len);
        var moved: usize = 0;
        errdefer {
            for (ids[0..moved]) |id| alloc.free(id);
            alloc.free(ids);
        }
        for (self.closed_unseen.items) |id| {
            ids[moved] = try alloc.dupe(u8, id);
            moved += 1;
        }
        for (self.closed_unseen.items) |id| self.alloc.free(id);
        self.closed_unseen.clearRetainingCapacity();
        self.closed_waiting.store(false, .release);
        return ids;
    }

    fn removeStartWaitLocked(self: *Runtime, wait: *StartWait) void {
        for (self.start_waits.items, 0..) |item, index| {
            if (item != wait) continue;
            _ = self.start_waits.swapRemove(index);
            return;
        }
    }

    fn closingIndexLocked(self: *const Runtime, child_id: []const u8) ?usize {
        for (self.closing.items, 0..) |entry, index| if (std.mem.eql(u8, entry.id, child_id)) return index;
        return null;
    }

    /// A closing child's work ended: it takes no next work, and what waits
    /// for it is dropped. False for a child that isn't closing. Hold the
    /// admission mutex.
    fn endClosingWorkLocked(self: *Runtime, end: managed_owner.WorkEnd) bool {
        if (self.closingIndexLocked(end.child_id) == null) return false;
        self.forgetCallLocked(end.work_id);
        _ = self.dropPendingLocked(end.child_id, "closed");
        // A turn that began before the close, waiting for this work to end
        // so its own could open, never reached the log: it goes with it.
        if (self.findTurnWorkLocked(end.child_id)) |index| if (!self.turn_works.items[index].opened) {
            var waiting = self.turn_works.swapRemove(index);
            debug_trace.eventf("mailbox", "turn_work_dropped", .{}, "child={s} work_id={s} reason=closed", .{ end.child_id, waiting.work_id });
            waiting.deinit(self.alloc);
        };
        self.clearBusyLocked(end.child_id);
        self.managed.markEnding(end.child_id);
        return true;
    }

    /// Writes the close of `child_id` once nothing of it runs, when it is
    /// closing. The child stays closing until the write returns: the write
    /// runs outside `admission_mutex`, which the main loop takes, so the mark
    /// is what keeps the child out of the list, marked in the trace, and
    /// closed to messages meanwhile. One thread writes a close; another that
    /// reaches it meanwhile leaves it to that one. False only when the write
    /// failed, which leaves the child listed again, as before its close, and
    /// is traced.
    fn settleClose(self: *Runtime, child_id: []const u8) bool {
        return self.settleCloseFor(child_id, false) != .failed;
    }

    /// How `settleCloseFor` left a child's close.
    const Settled = enum {
        /// Nothing was left to write, or this thread wrote the close.
        settled,
        /// This thread's write failed.
        failed,
        /// Another thread is writing it.
        left,
    };

    /// `settleClose`, for a caller that owes the owner's `wait` a nudge
    /// (`nudge_owed`): when another thread is writing the close, that
    /// thread is told to send the nudge after its write returns
    /// (`Closing.nudge_after`), under the same lock that reads the mark.
    fn settleCloseFor(self: *Runtime, child_id: []const u8, nudge_owed: bool) Settled {
        const work_id = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            const index = self.closingIndexLocked(child_id) orelse return .settled;
            const entry = &self.closing.items[index];
            if (entry.settling) {
                if (nudge_owed) entry.nudge_after = true;
                return .left;
            }
            if (self.isBusyLocked(child_id) or self.inTurnWorkLocked(child_id)) return .settled;
            const id = self.alloc.print(close_work_prefix ++ "{s}", .{entry.id}) catch |err| {
                _ = self.finishCloseLocked(child_id, err);
                return .failed;
            };
            entry.settling = true;
            self.closing_changed.broadcast(io_mod.getIo());
            break :blk id;
        };
        defer self.alloc.free(work_id);
        const owned = work_id[close_work_prefix.len..];
        close_test_controls.holdWrite(owned);
        // The registry's lock is released before admission's is taken.
        const failure: ?anyerror = blk: {
            var lock = self.managed.state_store.acquireLock();
            defer lock.release();
            if (close_test_controls.failedWrite()) |err| break :blk err;
            self.managed.state_store.close(owned, work_id) catch |err| break :blk err;
            break :blk null;
        };
        self.finishClose(owned, failure);
        if (failure != null) return .failed;
        debug_trace.eventf("mailbox", "closed", .{}, "child={s}", .{owned});
        self.managed.forgetFeedback(owned);
        return .settled;
    }

    /// The end of a close, written or not: the child stops being closing. A
    /// close that couldn't be written leaves the child, so the app, if it
    /// hasn't yet, keeps its agent too.
    fn finishClose(self: *Runtime, child_id: []const u8, failure: ?anyerror) void {
        const nudge_after = blk: {
            self.admission_mutex.lockUncancelable(io_mod.getIo());
            defer self.admission_mutex.unlock(io_mod.getIo());
            break :blk self.finishCloseLocked(child_id, failure);
        };
        // A user's turn that ended meanwhile left its nudge to this write.
        if (nudge_after) self.nudgeWaiter();
    }

    /// Returns whether a turn's end left its nudge to this write.
    fn finishCloseLocked(self: *Runtime, child_id: []const u8, failure: ?anyerror) bool {
        if (failure) |err| debug_trace.logf("mailbox", "close not written child={s} err={s}", .{ child_id, @errorName(err) });
        var nudge_after = false;
        if (self.closingIndexLocked(child_id)) |index| {
            const removed = self.closing.swapRemove(index);
            self.closing_changed.broadcast(io_mod.getIo());
            nudge_after = removed.nudge_after;
            self.alloc.free(removed.id);
        }
        if (failure == null) return nudge_after;
        for (self.closed_unseen.items, 0..) |id, index| {
            if (!std.mem.eql(u8, id, child_id)) continue;
            self.alloc.free(self.closed_unseen.orderedRemove(index));
            break;
        }
        if (self.closed_unseen.items.len == 0) self.closed_waiting.store(false, .release);
        return nudge_after;
    }

    /// `message{agent: "parent"}`: a child of this host writes to the
    /// host's owner, and the owner, when it is a subagent, writes to its
    /// own parent. The message arrives framed as the subagent's.
    fn messageParent(self: *Runtime, alloc: Allocator, text: []const u8, options: ExecuteOptions, from_root: bool) !ManagedExecutionResult {
        if (from_root and !self.owner_has_parent) return self.refuse(alloc, .{ .no_parent = .none });
        const sink = self.report_sink orelse return self.refuse(alloc, .{ .no_parent = .unreachable_now });
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const agent = if (from_root) "" else self.childName(arena.allocator(), options.caller_id) catch |err| blk: {
            debug_trace.logf("mailbox", "child name unavailable child={s} err={s}", .{ options.caller_id, @errorName(err) });
            break :blk options.caller_id;
        };
        // What the user typed in the turn that sends it, from that turn's
        // own worker, so the parent sees the user's own words.
        const typed: []const []const u8 = if (options.caller_worker) |worker|
            worker.typedThisTurn(arena.allocator()) catch |err| blk: {
                debug_trace.logf("mailbox", "typed lines unavailable from={s} err={s}", .{ options.caller_id, @errorName(err) });
                break :blk &.{};
            }
        else
            &.{};
        sink.post(self, .{ .message = .{
            .to = if (from_root) .owners_parent else .owner,
            .agent = agent,
            .child_id = options.caller_id,
            .text = text,
            .user_typed = typed,
        } }) catch |err| return self.refuse(alloc, switch (err) {
            error.QueueFull => .{ .queue_full = .parent },
            error.ReceiverRestarting => .{ .no_parent = .restarting },
            else => .{ .no_parent = .unreachable_now },
        });
        debug_trace.eventf("mailbox", "post", .{}, "from={s} to={s} typed={d}", .{ options.caller_id, if (from_root) "owners_parent" else self.ownerName(), typed.len });
        return self.encodeManaged(alloc, .{ .ok = true, .result = "Sent to your parent. It arrives as your message, never as the user's." });
    }

    /// Tells the owner, as child `child_id`'s own message, that its request
    /// failed and waits: for a follow-up a message back gives it, when
    /// `resend`, and otherwise for the user. `reason` is the recovery's
    /// wording, such as "Sign-in expired".
    pub fn noteChildWaiting(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8, resend: bool) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "waiting note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = waitingNoteText(arena.allocator(), reason, resend) catch |err|
            return debug_trace.logf("mailbox", "waiting note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "waiting");
    }

    /// Tells the owner that child `child_id` needs the person for `reason`,
    /// such as an MCP server asking for input. `reason` is a fixed sentence
    /// for the kind, never an item's text, a field value or a URL (R4.8).
    pub fn noteChildNeedsUser(self: *Runtime, child_id: []const u8, name: []const u8, reason: []const u8) void {
        const sink = self.report_sink orelse return debug_trace.logf("mailbox", "needs_user note dropped child={s} reason=no_parent", .{child_id});
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        const text = needsUserNoteText(arena.allocator(), reason) catch |err|
            return debug_trace.logf("mailbox", "needs_user note lost child={s} err={s}", .{ child_id, @errorName(err) });
        postNote(self, sink, child_id, name, text, "needs_user");
    }

    /// The person answered `child_id`'s request on its own screen, so its
    /// registry binding goes with it: main's later answer finds nothing and
    /// reads that the request is no longer waiting
    /// (`tests/tla/subagent/TuiParentApproval.tla` AnswerOnce).
    pub fn withdrawAnsweredApproval(self: *Runtime, child_id: []const u8) usize {
        return self.approvals.withdrawChild(child_id);
    }

    /// Tells the owner, as child `child_id`'s own message, that it waits on
    /// the owner's approval for `label`, so a parent that would otherwise
    /// wait hears of it. A note for a child that is closing or gone, or one
    /// the parent's queue refuses, is dropped with a trace line.
    /// Returns whether the note was posted: false means the parent was not
    /// told, and the request is refused at once by its observer.
    pub fn noteChildApproval(self: *Runtime, child_id: []const u8, name: []const u8, label: []const u8) bool {
        if (!self.childListed(child_id)) {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=closed", .{child_id});
            return false;
        }
        const sink = self.report_sink orelse {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=no_parent", .{child_id});
            return false;
        };
        var stored: [live_metrics.max_label_bytes]u8 = undefined;
        const action = stored[0..live_metrics.storeLabel(&stored, label)];
        var buffer: [live_metrics.max_label_bytes + 384]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        writer.print("fx: I wait for your approval to run: {s}. Answer with the subagent tool, action \"approve\" or \"deny\" and agent \"{s}\"; deny's message tells me why. Ask the user first only when the action is risky or you cannot judge it.", .{ action, name }) catch {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason=too_long", .{child_id});
            return false;
        };
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err| {
            debug_trace.eventf("mailbox", "approval_note_dropped", .{}, "child={s} reason={s}", .{ child_id, @errorName(err) });
            return false;
        };
        debug_trace.eventf("mailbox", "approval_note_posted", .{}, "child={s}", .{child_id});
        return true;
    }

    /// Tells the owner, as child `child_id`'s own message, that a shell
    /// command of its running turn crossed the quiet limit, once for each
    /// quiet spell, so a parent that waits on it hears of a command that may
    /// be hung (`tests/tla/subagent/QuietRelay.tla`). A note for a child that
    /// is closing or gone, or one the parent's queue refuses, is dropped with
    /// a trace line. The check and the post are separate steps, since the
    /// sink takes its own locks: a close between them lets that one note
    /// through, as it does a child's own message.
    pub fn noteChildQuiet(self: *Runtime, child_id: []const u8, name: []const u8, crossing: types.QuietCrossing) void {
        if (!self.childOpen(child_id)) return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=closed quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        const sink = self.report_sink orelse return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=no_parent quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        var label: [live_metrics.max_label_bytes]u8 = undefined;
        const command = label[0..live_metrics.storeLabel(&label, crossing.command)];
        var buffer: [live_metrics.max_label_bytes + 256]u8 = undefined;
        var writer = std.Io.Writer.fixed(&buffer);
        quietNoteText(&writer, command, crossing.quiet_ms, crossing.activity) catch
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason=too_long quiet_ms={d}", .{ child_id, crossing.quiet_ms });
        sink.post(self, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = writer.buffered() } }) catch |err|
            return debug_trace.eventf("mailbox", "quiet_note_dropped", .{}, "child={s} reason={s} quiet_ms={d}", .{ child_id, @errorName(err), crossing.quiet_ms });
        debug_trace.eventf("mailbox", "quiet_note_posted", .{}, "child={s} quiet_ms={d}", .{ child_id, crossing.quiet_ms });
    }

    /// Whether `child_id` is still one of this host's children, read from the
    /// state store alone. A note is posted under the child's worker mutex,
    /// which a parent's stop or close waits for while it holds
    /// `admission_mutex`, so the note cannot use `childOpen`: taking that
    /// mutex there would deadlock the two (E1 lock map). A child that is
    /// closing but still listed lets its one note through, as a child's own
    /// message does; the slot's end settles it.
    fn childListed(self: *Runtime, child_id: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "approval note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    /// Whether `child_id` is one of this host's children and not closing.
    fn childOpen(self: *Runtime, child_id: []const u8) bool {
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (self.closingIndexLocked(child_id) != null) return false;
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        defer arena.deinit();
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        const registry = self.managed.state_store.load(arena.allocator()) catch |err| {
            debug_trace.logf("mailbox", "quiet note check failed child={s} err={s}", .{ child_id, @errorName(err) });
            return false;
        };
        for (registry.children) |child| if (std.mem.eql(u8, child.id, child_id)) return true;
        return false;
    }

    /// Records the start, or with a null `label` the end, of call `call_id`
    /// in child `child_id`'s running turn, for status:
    /// the interactive app calls it for its hosted children, whose events
    /// reach the app instead of the turn.
    pub fn noteChildCall(self: *Runtime, child_id: []const u8, call_id: []const u8, label: ?[]const u8) void {
        self.managed.noteCall(child_id, call_id, label, io_mod.milliTimestamp());
    }

    const ChildProfile = union(enum) {
        loaded: profiles.Profile,
        rejected: model_contract.Result,
    };

    /// Loads the profile a new child asks for, from the fx home and the
    /// session's workspace root (`cache_roots`, the profile cache's), as
    /// `fx --profile` does in the directory it runs in. The result and any
    /// message belong to `arena`.
    fn loadChildProfile(arena: Allocator, cache_roots: authority.ProfileCache.LoadRoots, name: []const u8) !ChildProfile {
        const roots = try profiles.Roots.init(arena, cache_roots.home, cache_roots.workspace_root);
        var failure: ?[]const u8 = null;
        const profile = profiles.load(arena, roots, name, &failure) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .rejected = .{ .ok = false, .error_code = "profile_unavailable", .result = failure } },
        };
        debug_trace.eventf("profile", "profile_admitted", .{}, "name={s} source={s} mode={s}", .{
            profile.name,
            @tagName(profile.source),
            if (profile.permission_mode) |mode| @tagName(mode) else "inherit",
        });
        return .{ .loaded = profile };
    }

    const OverrideModelResolution = union(enum) {
        /// Resolved canonical catalog ID, or null to keep the raw override.
        accepted: ?[]const u8,
        rejected: model_contract.Result,
    };

    /// Resolves a creation-time model override against the model catalog before
    /// any child session exists, so an unknown or ambiguous name fails fast
    /// with actionable guidance instead of failing in the child after a model
    /// request. The surface's resolver answers `no_catalog` when the active
    /// provider's catalog is not authoritative (`Bundle.Capabilities`) or not
    /// ready; the raw override then passes through and the provider decides.
    fn resolveOverrideModel(
        alloc: Allocator,
        override: model_contract.Override,
        options: ExecuteOptions,
    ) !OverrideModelResolution {
        const raw_model = override.model orelse return .{ .accepted = null };
        const resolver = options.model_override_resolver orelse {
            debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_resolver", .{raw_model});
            return .{ .accepted = null };
        };
        switch (try resolver.resolve(alloc, raw_model)) {
            .no_catalog => {
                debug_trace.logf("subagent", "model override resolution skipped raw={s} reason=no_catalog", .{raw_model});
                return .{ .accepted = null };
            },
            .matched => |id| {
                if (!std.mem.eql(u8, id, raw_model)) {
                    debug_trace.logf(
                        "subagent",
                        "model override resolved raw={s} resolved={s}",
                        .{ raw_model, id },
                    );
                }
                return .{ .accepted = id };
            },
            .ambiguous => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=ambiguous_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "ambiguous_model",
                    .result = try modelOverrideFailureMessage(alloc, .ambiguous, raw_model, candidates),
                } };
            },
            .unknown => |candidates| {
                debug_trace.logf(
                    "subagent",
                    "model override rejected raw={s} code=unknown_model candidates={d}",
                    .{ raw_model, candidates.len },
                );
                return .{ .rejected = .{
                    .ok = false,
                    .error_code = "unknown_model",
                    .result = try modelOverrideFailureMessage(alloc, .unknown, raw_model, candidates),
                } };
            },
        }
    }

    fn managedOwnerValue(self: *Runtime) managed_owner.Owner {
        return .{
            .alloc = self.alloc,
            .children = self.children,
            .state_store = self.childStateStore(),
            .services = .{
                .context = self,
                .bind_fn = if (self.child_runner.bind_fn != null) bindChild else null,
                .capture_fn = captureAdmission,
                .run_fn = runChild,
            },
            .authority_resolver = &self.authority_resolver,
            .approvals = &self.approvals,
            .approval_note = .{ .context = self, .note_fn = noteApprovalHook },
        };
    }

    fn childStateStore(self: *Runtime) child_state.Store {
        return .{ .children = self.children, .parent_id = self.root_id };
    }

    const ManagedAdmission = union(enum) {
        /// `created` when this admission made the child, and `user_closed`
        /// when it took the name of one the user closed.
        ready: struct { child_id: []u8, created: bool = false, user_closed: bool = false },
        feedback: struct { child_id: []u8, work_id: []u8 },
        completed: struct {
            child_id: []u8,
            observation: managed_owner.Observation,
        },
        rejected: struct {
            child_id: ?[]u8 = null,
            refusal: refusal.Refusal,
        },
        /// The work was saved and its slot could not start. `ended` is
        /// whether the registry now records the work as failed, which leaves
        /// the child idle.
        start_failed: struct { child_id: []u8, cause: []const u8, ended: bool },

        fn deinit(self: *ManagedAdmission, alloc: Allocator) void {
            switch (self.*) {
                .ready => |ready| alloc.free(ready.child_id),
                .start_failed => |failed| alloc.free(failed.child_id),
                .feedback => |value| {
                    alloc.free(value.child_id);
                    alloc.free(value.work_id);
                },
                .completed => |completed| alloc.free(completed.child_id),
                .rejected => |failure| if (failure.child_id) |child_id| {
                    alloc.free(child_id);
                },
            }
            self.* = undefined;
        }
    };

    /// Marks `child_id` busy and starts the slot for the work the registry
    /// holds. Null when it started, else why not, with nothing left marked
    /// busy.
    fn startSavedWorkLocked(self: *Runtime, child_id: []const u8, work_id: []const u8) ?anyerror {
        self.markBusyLocked(child_id) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=busy", .{ child_id, work_id, @errorName(err) });
            return err;
        };
        // Where the app hosts the turn, the work carries the call's one message
        // until that turn begins. Elsewhere the turn takes its own message when
        // it starts, as `tests/tla/subagent/StopMessage.tla` models the first send.
        _ = self.managed.start(child_id, if (self.managed.hostsTurns()) 1 else 0) catch |err| {
            debug_trace.eventf("mailbox", "start_blocked", .{}, "child={s} work_id={s} error={s} stage=spawn", .{ child_id, work_id, @errorName(err) });
            self.clearBusyLocked(child_id);
            return err;
        };
        return null;
    }

    fn admitAndStartManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
    ) !ManagedAdmission {
        // A running registry entry must not be exposed before its Slot exists.
        // Release the registry lock before taking the managed-owner lock.
        self.admission_mutex.lockUncancelable(io_mod.getIo());
        defer self.admission_mutex.unlock(io_mod.getIo());
        if (options.cancel_flag) |cancel| if (cancel.load(.seq_cst)) return error.Cancelled;
        var admitted = try self.admitManagedWork(alloc, request, operation_id, options, resolved_model, started_with);
        errdefer admitted.deinit(alloc);
        if (admitted == .ready) {
            const child_id = admitted.ready.child_id;
            if (self.startSavedWorkLocked(child_id, operation_id)) |err| {
                // The registry holds the work and no slot runs it. End it,
                // so the child is idle and takes the next message, and let
                // the call say so. The call carries the failure, so no
                // report is owed on top of it.
                const ended = if (self.managed.endUnstarted(child_id, operation_id, err, false, 1)) |end| done: {
                    end.deinit(self.alloc);
                    break :done true;
                } else false;
                debug_trace.eventf("mailbox", "start_failed", .{}, "child={s} work_id={s} error={s} ended={}", .{ child_id, operation_id, @errorName(err), ended });
                admitted = .{ .start_failed = .{ .child_id = child_id, .cause = startCauseText(@errorName(err)), .ended = ended } };
                return admitted;
            }
            if (admitted.ready.created) {
                debug_trace.eventf("mailbox", "launch", .{}, "child={s} work_id={s}", .{ child_id, operation_id });
                if (request.agentName()) |name| admitted.ready.user_closed = self.forgetUserClosedLocked(name);
            } else debug_trace.eventf("mailbox", "message", .{}, "child={s} work_id={s} delivery=next_turn", .{ child_id, operation_id });
        }
        return admitted;
    }

    /// Whether fx waits to restart for an upgrade. A wasm host never restarts
    /// itself.
    fn restartWaits(self: *const Runtime) bool {
        const ask = self.child_runner.restart_waits_fn orelse return false;
        return ask(self.child_runner.context);
    }

    fn admitManagedWork(
        self: *Runtime,
        alloc: Allocator,
        request: model_contract.Request,
        operation_id: []const u8,
        options: ExecuteOptions,
        resolved_model: ?[]const u8,
        started_with: ?started_with_mod.StartedWith,
    ) !ManagedAdmission {
        const fingerprint = model_contract.requestFingerprint(request);
        const defaults = effectiveDefaults(options.defaults, request.override(), resolved_model);
        debug_trace.logf(
            "subagent",
            "admission requested operation={s} action={s} agent={s} override={s}",
            .{
                operation_id,
                @tagName(request.action()),
                request.agentName() orelse "none",
                if (request.override().present()) "yes" else "no",
            },
        );
        var lock = self.managed.state_store.acquireLock();
        defer lock.release();
        var registry = try self.managed.state_store.load(alloc);
        defer registry.deinit(alloc);
        if (registry.findByOperation(operation_id)) |existing| {
            const observed = child_state.Registry.operationFingerprint(
                existing.*,
                operation_id,
            ) orelse return managedAdmissionRejected(
                alloc,
                existing.id,
                .operation_conflict,
            );
            if (!std.mem.eql(u8, &observed, &fingerprint)) {
                debug_trace.logf(
                    "subagent",
                    "admission rejected operation={s} child_id={s} code=operation_conflict",
                    .{ operation_id, existing.id },
                );
                return managedAdmissionRejected(
                    alloc,
                    existing.id,
                    .operation_conflict,
                );
            }
            try self.ensureManagedChildSeed(existing.id, defaults, true);
            if (existing.last_work_id) |work_id| {
                if (std.mem.eql(u8, work_id, operation_id)) return .{ .completed = .{
                    .child_id = try alloc.dupe(u8, existing.id),
                    .observation = .{
                        .phase = existing.phase,
                        .outcome = existing.last_outcome,
                        .failure = existing.last_failure,
                    },
                } };
            }
            return managedAdmissionReady(alloc, existing.id, false);
        }

        var active = try makeManagedWork(
            alloc,
            operation_id,
            fingerprint,
            request,
            options,
        );
        defer active.deinit(alloc);
        switch (request) {
            .wait, .status, .stop, .close, .approve, .deny => unreachable,
            .message => |message| {
                // While fx waits to restart, no subagent takes a message: a
                // new or unopened one would open a worker no one asked to
                // stop, and a waiting message or a new work would not start
                // before fx exits, with nothing to carry it across.
                if (self.restartWaits()) {
                    const existing = if (registry.findPersistent(message.agent)) |child| child.id else null;
                    debug_trace.logf(
                        "subagent",
                        "admission rejected operation={s} child_id={s} agent={s} code=child_restarting reason=upgrade_restart",
                        .{ operation_id, existing orelse "", message.agent },
                    );
                    return managedAdmissionRejected(alloc, existing, .child_restarting);
                }
                if (registry.findPersistent(message.agent)) |child| {
                    // Closing, it takes nothing; once gone, the name starts a new one.
                    if (self.closingIndexLocked(child.id) != null) return managedAdmissionRejected(alloc, child.id, .child_closing);
                    const override = request.override();
                    if (override.present() and !try self.overrideMatchesChild(child.*, override, resolved_model)) {
                        debug_trace.logf(
                            "subagent",
                            "admission rejected operation={s} child_id={s} agent={s} code=override_after_create",
                            .{ operation_id, child.id, message.agent },
                        );
                        return managedAdmissionRejected(
                            alloc,
                            child.id,
                            .override_after_create,
                        );
                    }
                    // A child whose slot still runs works between turns too:
                    // the message joins or waits, never starts a second run.
                    const phase: child_state.Phase = if (self.isBusyLocked(child.id)) .running else child.phase;
                    const plan = model_contract.plan(request, .{ .kind = .persistent, .phase = phase });
                    if (plan != .reject) if (message.report) |rule| {
                        try registry.setReportRule(child.id, rule);
                        try self.managed.state_store.save(alloc, registry);
                    };
                    switch (plan) {
                        .steer_persistent => {
                            const id = try alloc.dupe(u8, child.id);
                            errdefer alloc.free(id);
                            // Between works there is no turn to join, so the
                            // message waits for the next one.
                            const work_id = if (child.active) |active_work| active_work.id else "";
                            return .{ .feedback = .{ .child_id = id, .work_id = try alloc.dupe(u8, work_id) } };
                        },
                        .reject => |code| return managedAdmissionRejected(alloc, child.id, refusal.fromReject(code)),
                        .continue_persistent => {},
                        .create_persistent => unreachable,
                    }
                    const started = try registry.startPersistentWork(
                        alloc,
                        message.agent,
                        message.instructions,
                        active,
                    );
                    // Nothing after the save may fail: a saved work with no
                    // slot is a child marked running that takes no message.
                    // A child lost before its first turn has no log to
                    // resume, so its next work starts it fresh (D33).
                    try self.ensureManagedChildSeed(started.id, defaults, true);
                    var ready = try managedAdmissionReady(alloc, started.id, false);
                    errdefer ready.deinit(alloc);
                    try self.managed.state_store.save(alloc, registry);
                    return ready;
                }
                const child_id = try session_store.generateSessionId(alloc);
                defer alloc.free(child_id);
                registry.appendPersistent(
                    alloc,
                    child_id,
                    message.agent,
                    message.instructions orelse "",
                    active,
                ) catch |err| switch (err) {
                    error.CapacityExceeded => {
                        debug_trace.logf("subagent", "create refused agent={s}: open subagents at the limit", .{message.agent});
                        return managedAdmissionRejected(alloc, null, .{ .host_failure = .subagent_limit });
                    },
                    else => return err,
                };
                // Without one named it runs in fx's own main, which sets
                // nothing, so it has what its parent has.
                try registry.setProfile(alloc, child_id, request.override().profile orelse profiles.main_name);
                if (started_with) |started| if (request.override().profile) |name| try recordStartedWith(alloc, &registry, child_id, name, started);
                // What it is for, in its parent's list of subagents.
                if (try child_state.purposeOf(alloc, message.instructions, message.message)) |purpose| {
                    defer alloc.free(purpose);
                    try registry.setPurpose(alloc, child_id, purpose);
                }
                if (message.report) |rule| try registry.setReportRule(child_id, rule);
                // The save is the last step that can fail (see above).
                try self.ensureManagedChildSeed(child_id, defaults, false);
                debug_trace.logf(
                    "subagent",
                    "child session reserved child_id={s} work_id={s} provider={s} model={s} effort={s} fast_mode={} ultrafast_mode={}",
                    .{ child_id, active.id, @tagName(defaults.provider), defaults.model, defaults.effort.label(), defaults.fast_mode, defaults.ultrafast_mode },
                );
                var ready = try managedAdmissionReady(
                    alloc,
                    registry.children[registry.children.len - 1].id,
                    true,
                );
                errdefer ready.deinit(alloc);
                try self.managed.state_store.save(alloc, registry);
                return ready;
            },
        }
    }

    /// Saves what the profile a new child started in set with the child, unless
    /// it would not fit in a spawn line's data. Then the child saves none, reads
    /// its profile by name as a child from before this did, and a trace line
    /// names the child, the profile, and the size.
    fn recordStartedWith(alloc: Allocator, registry: *child_state.Registry, child_id: []const u8, profile_name: []const u8, started: started_with_mod.StartedWith) !void {
        const encoded = try started_with_mod.encode(alloc, started);
        defer alloc.free(encoded);
        if (!started_with_mod.fits(encoded)) {
            debug_trace.logf("subagent", "saved profile skipped child={s} profile={s} bytes={d} limit={d}; its profile is read by name", .{ child_id, profile_name, encoded.len, started_with_mod.max_bytes });
            return;
        }
        try registry.setStartedWith(alloc, child_id, started);
    }

    fn ensureManagedChildSeed(
        self: *Runtime,
        child_id: []const u8,
        defaults: Defaults,
        keep_existing: bool,
    ) !void {
        // A child reaches the disk with its first turn, under the id its
        // spawn line names (D34); until then only its settings wait here.
        try self.children.setSeed(child_id, .{
            .preferences = .{
                .provider = defaults.provider,
                .model = @constCast(defaults.model),
                .effort = defaults.effort,
                .fast_mode = defaults.fast_mode,
                .ultrafast_mode = defaults.ultrafast_mode,
            },
            .language = defaults.conversation_language,
        }, keep_existing);
    }

    fn managedResultText(
        self: *Runtime,
        alloc: Allocator,
        child_id: []const u8,
        work_id: []const u8,
    ) !?[]u8 {
        const history = self.children.parent.store.childHistory(alloc, child_id) catch return null;
        defer types.freeHistoryTurnSlice(alloc, history);
        const text = assistantTextForWork(history, work_id) orelse return null;
        return @as(?[]u8, try alloc.dupe(u8, text));
    }

    /// True when every override field set on `override` matches the existing
    /// child's current profile, model, and effort.
    fn overrideMatchesChild(
        self: *Runtime,
        child: child_state.Child,
        override: model_contract.Override,
        resolved_model: ?[]const u8,
    ) !bool {
        if (override.profile) |requested_profile| {
            const current_profile = child.profile orelse profiles.main_name;
            if (!std.mem.eql(u8, requested_profile, current_profile)) return false;
        }
        if (override.model == null and override.effort == null) return true;
        var current = try managed_owner.readChildPreferences(&self.managed, child.id);
        defer current.deinit(self.managed.alloc);
        if (override.model) |requested_model| {
            const effective_model = resolved_model orelse requested_model;
            if (!std.mem.eql(u8, effective_model, current.model)) return false;
        }
        if (override.effort) |requested_effort| {
            if (!requested_effort.eql(current.effort)) return false;
        }
        return true;
    }

    fn encodeManaged(
        self: *Runtime,
        alloc: Allocator,
        result: model_contract.Result,
    ) !ManagedExecutionResult {
        _ = self;
        return .{
            .success = result.ok,
            .pending = result.pending,
            .body = try model_contract.encodeResultAlloc(alloc, result),
        };
    }

    /// A refusal as the result the model reads: its code and what to try
    /// next (`refusal.zig`).
    fn refuse(self: *Runtime, alloc: Allocator, why: refusal.Refusal) !ManagedExecutionResult {
        _ = self;
        return .{ .success = false, .body = try why.body(alloc) };
    }
};

fn operationIdAlloc(
    alloc: Allocator,
    invocation_id: []const u8,
    epoch: u64,
) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(invocation_id, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return alloc.print("fxop:2:m:{d}:{s}", .{ epoch, &hex });
}

/// Why a held fixture run ended without its release or its cancel.
const HoldError = error{
    OutOfMemory,
    /// Neither the release nor the cancel came within `test_hold_limit`.
    Timeout,
    /// The release was set, and the wait still ran out: `FixtureRelease.set`
    /// did not wake the run.
    ReleaseDidNotWake,
    /// An earlier held run's release did not wake it, so this one fails at once.
    ReleaseBroken,
};

/// A held fixture run that saw neither its release nor its cancel fails its
/// turn, and says which state it was in.
fn heldRunFailed(err: HoldError) error{ProviderFailed} {
    const state = switch (err) {
        error.OutOfMemory => "out of memory",
        error.Timeout => "neither the release nor the cancel came in time",
        error.ReleaseDidNotWake => "the release was set but did not wake the run, so the fixture's release is broken; every later held run fails at once",
        error.ReleaseBroken => "it failed at once, because an earlier held run's release did not wake it (see the first failure)",
    };
    std.debug.print("MailboxFixture: a held run ended without its release or its cancel: {s}\n", .{state});
    return error.ProviderFailed;
}

/// Set once a held run's release was set and did not wake it. That is a bug
/// in the fixture, not in one test, so it holds for every test in this
/// binary: each later hold fails at once, and a broken release costs the run
/// one wait, not one per held run.
var release_wake_missed: std.atomic.Value(bool) = .init(false);

/// Says that a release did not wake `held` held runs.
fn reportReleaseBroken(held: usize) void {
    std.debug.print("MailboxFixture: the release did not wake {d} held run(s), so the fixture's release is broken; every later held run fails at once\n", .{held});
}

/// Holds a slot thread at a test control until the test sets `go`, for at
/// most `test_hold_limit`, and names `hold` when the test did not.
/// Once a release is known broken it does not hold: each held run fails at
/// once, so the slot can reach the control before the test sends what it
/// meant to send into the gap, and the test would wait on the slot while the
/// slot waits on the test.
fn holdForTest(go: *std.Io.Event, hold: []const u8) void {
    if (release_wake_missed.load(.seq_cst)) return;
    go.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
        std.debug.print("{s}: the test did not let the held slot go in time\n", .{hold});
    };
}

/// `MailboxFixture.release`: an event with `std.Io.Event`'s calls, which a
/// held run waits on together with its cancel. The host's cancel reaches a
/// run through its worker (`stopTurn`, then `WorkerRuntime.requestCancel`
/// broadcasts `worker_cond`), so `set` wakes the workers of the runs that
/// hold as well.
const FixtureRelease = struct {
    event: std.Io.Event = .unset,
    mutex: std.Io.Mutex = .init,
    /// The workers of the runs waiting in `awaitOrCancel`.
    holding: std.ArrayList(*worker_runtime.WorkerRuntime) = .empty,
    /// Signaled as each run leaves `holding`.
    left: std.Io.Condition = .init,

    fn deinit(self: *FixtureRelease) void {
        self.holding.deinit(std.testing.allocator);
    }

    fn set(self: *FixtureRelease, io: std.Io) void {
        self.event.set(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        // Under the worker's lock, so a run between its check and its wait
        // still gets the wake.
        for (self.holding.items) |worker| {
            worker.worker_mutex.lockUncancelable(io);
            defer worker.worker_mutex.unlock(io);
            worker.worker_cond.broadcast(io);
        }
        // Each woken run leaves at once, so one that stays did not get the
        // wake: the release is broken, and the test's next wait would only
        // say that its host did not go quiet.
        const deadline = test_wait_limit.toDeadline(io);
        while (self.holding.items.len > 0) {
            self.left.waitTimeout(io, &self.mutex, deadline) catch {
                if (!release_wake_missed.swap(true, .seq_cst)) reportReleaseBroken(self.holding.items.len);
                return;
            };
        }
    }

    fn reset(self: *FixtureRelease) void {
        self.event.reset();
    }

    fn waitTimeout(self: *FixtureRelease, io: std.Io, timeout: std.Io.Timeout) !void {
        return self.event.waitTimeout(io, timeout);
    }

    /// Blocks a run on `worker` until `set` or until `cancel` is set, for at
    /// most `test_hold_limit`.
    fn awaitOrCancel(self: *FixtureRelease, worker: *worker_runtime.WorkerRuntime, cancel: *const std.atomic.Value(bool)) HoldError!void {
        if (release_wake_missed.load(.seq_cst)) return error.ReleaseBroken;
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            try self.holding.append(std.testing.allocator, worker);
        }
        defer {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.holding.items, 0..) |held, index| if (held == worker) {
                _ = self.holding.swapRemove(index);
                break;
            };
            self.left.broadcast(io);
        }
        const deadline = test_hold_limit.toDeadline(io);
        worker.worker_mutex.lockUncancelable(io);
        defer worker.worker_mutex.unlock(io);
        while (!self.event.isSet() and !cancel.load(.seq_cst)) {
            worker.worker_cond.waitTimeout(io, &worker.worker_mutex, deadline) catch {
                if (!self.event.isSet()) return error.Timeout;
                release_wake_missed.store(true, .seq_cst);
                return error.ReleaseDidNotWake;
            };
        }
    }
};

/// A host whose children run until released, and whose reports and
/// messages are recorded, for the mailbox tests below.
const MailboxFixture = struct {
    /// While set, a run waits for `release` or its cancel.
    hold: bool = false,
    /// While set, a run's turn takes steering, as a model turn's does, so
    /// a message can join it.
    steerable: bool = false,
    /// While set, the first run fails once released.
    fail_first: bool = false,
    /// While set, a hosted run's turn begins and the child's worker then
    /// refuses its message, as the app's does once fx waits to restart for
    /// an upgrade (`startPost`, `src/core/app/app_agents_runtime.zig`).
    refuses_for_restart: bool = false,
    /// With `refuses_for_restart`, the refusal reaches the slot only once the
    /// quit's teardown has set its cancel and cancelled the turn on the
    /// child's worker, as when fx's quit begins after the main loop refused
    /// the run and before its slot thread saw it. `refusing` is set when a
    /// run starts to wait so, and `refused_after_cancel` once the refusal
    /// went back with the cancel set.
    refuses_once_cancelled: bool = false,
    refusing: std.Io.Event = .unset,
    refused_after_cancel: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run's start fails after its turn took the work's
    /// messages, for a cause other than fx's restart, as the app's does when
    /// the child's session does not attach (`startPost`,
    /// `src/core/app/app_agents_runtime.zig`). `start_failing` is set once a
    /// run fails so. The failure reaches the slot only when the test nudges
    /// the child's worker, or when the quit's teardown cancels the turn on it.
    start_fails: bool = false,
    start_failing: std.Io.Event = .unset,
    /// While set, a cancelled run stays in its turn until `release`, so a
    /// stop meets a turn that is still winding down. It waits at most 10 s: a
    /// run that was never released fails and sets `linger_timed_out`, which the
    /// tests that use `linger` check.
    linger: bool = false,
    linger_timed_out: std.atomic.Value(bool) = .init(false),
    /// While set, each run saves an empty reply.
    empty_reply: bool = false,
    /// While set, the sink takes no report, as when its owner is gone.
    refuse_reports: bool = false,
    /// What each run waits on the user for, through its worker, before it
    /// goes on: a permission request or a question, as a child's tool call
    /// does in the app, or a request to its parent through the turn's own
    /// prompter, as a child's tool call does in fx ask and ACP.
    asks: enum { nothing, permission, question, parent_approval } = .nothing,
    /// Set once a `parent_approval` request is answered.
    approval_answered: std.Io.Event = .unset,
    /// Whether the run's cancel was set when its `parent_approval` request was
    /// answered: the agent loop saves a call answered after its turn's cancel
    /// as cancelled (`src/core/agent/runtime/orchestrator.zig`).
    approval_answered_cancelled: std.atomic.Value(bool) = .init(false),
    /// The worker of the child agent that runs each turn, as the app's does:
    /// set, the runs are hosted (`bind`), and a hosted run saves nothing.
    hosted: ?*worker_runtime.WorkerRuntime = null,
    /// The app's restart phase, which `restartWaits` reads as the app's
    /// does: its ask keeps messages out. A test points the hosted child's
    /// worker at it too, as the app points every agent's.
    restart_phase: ?*worker_runtime.RestartPhase = null,
    /// While set, the next `restartWaits` answers from `restart_phase` and
    /// then asks it, as a Ctrl+G that lands just after the host's admission
    /// check does, and wakes the hosted child's worker to read it, as the
    /// app wakes every agent's (`requestYields`).
    yield_after_next_ask: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run fails to bind to its agent (`bind`), so its work
    /// ends before its worker attaches.
    bind_fails: std.atomic.Value(bool) = .init(false),
    /// While set, a hosted run's bind returns `error.Cancelled` when its cancel
    /// is already set, as the app's does, before it looks at `bind_fails`.
    bind_honors_cancel: bool = false,
    release: FixtureRelease = .{},
    /// How many runs started; `waitForRuns` waits on `runs_changed`.
    runs: std.atomic.Value(usize) = .init(0),
    runs_mutex: std.Io.Mutex = .init,
    runs_changed: std.Io.Condition = .init,
    /// How many runs began with their cancel flag already set: a work that
    /// was stopped before it started.
    cancelled_at_start: std.atomic.Value(usize) = .init(0),
    /// How many runs' turns began. A run a stop ended before its turn began
    /// is counted in `runs` and not here.
    begun: std.atomic.Value(usize) = .init(0),
    mutex: std.Io.Mutex = .init,
    /// The text each run's turn began on, in order. Owned.
    began_contents: std.ArrayList([]u8) = .empty,
    /// Whether each run's turn began in continue mode (`continues_yielded`).
    began_continues_yielded: std.ArrayList(bool) = .empty,
    /// "agent work_id outcome output" per report, in arrival order. Owned.
    reports: std.ArrayList([]u8) = .empty,
    /// Each report's facts, in the same order.
    ends: std.ArrayList(child_state.EndFacts) = .empty,
    /// Whether each report said its subagent is idle, in the same order.
    idles: std.ArrayList(bool) = .empty,
    /// When set, each report is also posted to this worker, as `fx ask`'s sink does.
    worker: ?*worker_runtime.WorkerRuntime = null,

    fn deinit(self: *MailboxFixture) void {
        for (self.began_contents.items) |content| std.testing.allocator.free(content);
        self.began_contents.deinit(std.testing.allocator);
        self.began_continues_yielded.deinit(std.testing.allocator);
        for (self.reports.items) |line| std.testing.allocator.free(line);
        self.reports.deinit(std.testing.allocator);
        self.ends.deinit(std.testing.allocator);
        self.idles.deinit(std.testing.allocator);
        self.release.deinit();
    }

    /// Counts a started run and wakes `waitForRuns`; returns its number.
    fn noteRun(self: *MailboxFixture) usize {
        const io = io_mod.getIo();
        self.runs_mutex.lockUncancelable(io);
        defer self.runs_mutex.unlock(io);
        const number = self.runs.fetchAdd(1, .seq_cst) + 1;
        self.runs_changed.broadcast(io);
        return number;
    }

    fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority.HostResolveError!authority.HostAuthority {
        return authority.HostAuthority.capture(alloc, &.{}, &.{}, .{}, &.{});
    }

    fn restartWaits(raw: ?*anyopaque) bool {
        const self: *MailboxFixture = @ptrCast(@alignCast(raw.?));
        const phase = self.restart_phase orelse return false;
        const waits = phase.waits();
        if (self.yield_after_next_ask.swap(false, .seq_cst)) {
            phase.ask();
            if (self.hosted) |hosted| hosted.noteRestartAsked();
        }
        return waits;
    }

    fn bind(raw: ?*anyopaque, turn: *execution.TurnContext, cancel: *std.atomic.Value(bool)) execution.ServiceError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (self.bind_honors_cancel and cancel.load(.seq_cst)) return error.Cancelled;
        if (self.bind_fails.load(.seq_cst)) return error.ProviderFailed;
        turn.hosted_worker = self.hosted orelse return error.ProviderFailed;
    }

    /// Blocks on the user as `asks` says, until the answer, or until the
    /// turn is cancelled or the worker stops.
    fn ask(self: *MailboxFixture, turn: *execution.TurnContext, content: []const u8, cancel: *std.atomic.Value(bool)) void {
        const alloc = std.testing.allocator;
        const worker = turn.workerRuntime();
        // Only a message that starts with "ask" does.
        if (!std.mem.startsWith(u8, content, "ask")) return;
        switch (self.asks) {
            .nothing => {},
            .parent_approval => {
                var response = turn.permissionPrompter().request(alloc, .{ .label = "Run it?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null) catch return;
                response.deinit();
                self.approval_answered_cancelled.store(cancel.load(.seq_cst), .seq_cst);
                self.approval_answered.set(io_mod.getIo());
            },
            .permission => {
                var response = worker.requestPermissionBlocking(alloc, .{ .label = "Run it?" }) catch return;
                response.deinit();
            },
            .question => {
                const options = [_]types.QuestionOption{.{ .label = "Yes", .description = null }};
                const entries = [_]types.QuestionBatchEntry{.{ .question = "Continue?", .options = &options }};
                const answers = worker.requestQuestionBatchAnswerBlocking(alloc, &entries) catch return;
                for (answers orelse return) |answer| alloc.free(answer);
                alloc.free(answers.?);
            },
        }
    }

    fn run(raw: ?*anyopaque, turn: *execution.TurnContext, message: domain.QueuedMessage, _: domain.AdmissionSnapshot, cancel: *std.atomic.Value(bool)) execution.ServiceError!execution.RunOutcome {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        if (fixture_run_hook) |hook| hook();
        if (cancel.load(.seq_cst)) _ = self.cancelled_at_start.fetchAdd(1, .seq_cst);
        // The app's main loop asks `hostedTurnBegins` as it starts a hosted run
        // (`startPost`, `src/core/app/app_agents_runtime.zig`): a cancel that is
        // already set answers no, so no turn begins.
        if (turn.isHosted() and !turn.hostedTurnBegins()) return error.Cancelled;
        if (self.refuses_for_restart) {
            if (self.refuses_once_cancelled) {
                self.refusing.set(io_mod.getIo());
                // The teardown sets the cancel and then cancels the turn on
                // the child's worker (`Owner.deinit`), which ends this wait.
                _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
                self.refused_after_cancel.store(cancel.load(.seq_cst), .seq_cst);
            }
            return error.ReceiverRestarting;
        }
        if (self.start_fails) {
            self.start_failing.set(io_mod.getIo());
            _ = turn.workerRuntime().waitForPostOrNudgeTimeout(test_hold_limit);
            return error.ProviderFailed;
        }
        // The worker took the turn, as `startPost` tells the slot once its
        // start succeeded.
        if (turn.isHosted()) turn.hostedTurnTaken();
        const worker = turn.workerRuntime();
        // Counted once its turn has begun, so a test that waits for the run
        // can message it. A run that takes no steering is a turn past its
        // last step, as a model turn's final answer is: it processes with
        // steering closed, so a message waits for the next turn.
        const turn_id = self.runs.load(.seq_cst) + 1;
        const processing = worker.beginDirectProcessing(turn_id);
        defer if (processing) worker.finishProcessing();
        if (processing) {
            _ = self.begun.fetchAdd(1, .seq_cst);
            self.noteBegan(message.content, message.continues_yielded);
        }
        if (processing and !self.steerable) {
            var boundary = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer boundary.deinit();
            _ = worker.takeSteeringBoundaryInto(std.testing.allocator, boundary.allocator(), turn_id, .finalizing) catch return error.ProviderFailed;
        }
        const run_number = self.noteRun();
        self.ask(turn, message.content, cancel);
        if (self.hold) self.release.awaitOrCancel(worker, cancel) catch |err| return heldRunFailed(err);
        if (self.linger and cancel.load(.seq_cst)) {
            self.release.waitTimeout(io_mod.getIo(), test_hold_limit) catch {
                self.linger_timed_out.store(true, .seq_cst);
                return error.ProviderFailed;
            };
        }
        if (cancel.load(.seq_cst)) return error.Cancelled;
        if (self.fail_first and run_number == 1) return error.ProviderFailed;
        if (turn.isHosted()) return .completed;
        const reply = if (self.empty_reply)
            std.testing.allocator.dupe(u8, "") catch return error.ProviderFailed
        else
            std.testing.allocator.print("DONE {s}", .{message.content}) catch return error.ProviderFailed;
        defer std.testing.allocator.free(reply);
        turn.commit(turn.active_work_id.?, .{ .assistant = .{
            .user = .{ .text = if (message.continues_yielded) @constCast("work") else message.content },
            .assistant = reply,
        } }) catch return error.ProviderFailed;
        return .completed;
    }

    fn noteBegan(self: *MailboxFixture, content: []const u8, continues_yielded: bool) void {
        const copy = std.testing.allocator.dupe(u8, content) catch return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.began_contents.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
            return;
        };
        // The two lists must stay the same length for the test's checks.
        self.began_continues_yielded.append(std.testing.allocator, continues_yielded) catch @panic("test fixture out of memory");
    }

    fn post(raw: ?*anyopaque, _: *Runtime, delivery: Delivery) PostReportError!void {
        const self: *@This() = @ptrCast(@alignCast(raw.?));
        // A `parent_approval` request's note to the parent is not a report.
        const report = switch (delivery) {
            .report => |value| value,
            .message => return,
        };
        if (self.refuse_reports) return error.AgentGone;
        const line = if (report.dropped > 0)
            try std.testing.allocator.print("{s} {s} {s} {s} {s} dropped={d}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output, report.dropped })
        else
            try std.testing.allocator.print("{s} {s} {s} {s} {s}", .{ report.agent, report.call_id, report.work_id, @tagName(report.outcome), report.output });
        errdefer std.testing.allocator.free(line);
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        try self.ends.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.idles.ensureUnusedCapacity(std.testing.allocator, 1);
        try self.reports.append(std.testing.allocator, line);
        self.ends.appendAssumeCapacity(report.end);
        self.idles.appendAssumeCapacity(report.idle);
        if (self.worker) |worker| {
            worker.postMail(std.testing.allocator, .{
                .prompt = try std.testing.allocator.dupe(u8, line),
                .images = &.{},
                .model = &.{},
                .api_key = &.{},
                .permission_mode = .ask,
                .history = &.{},
                .grants = &.{},
                .author = .child,
            }) catch return error.AgentGone;
        }
    }
};

/// A host whose children run on an agent of their own, as the app's do.
fn hostedMailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .bind_fn = MailboxFixture.bind, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

fn mailboxRuntime(alloc: Allocator, fixture: *MailboxFixture, parent: *child_state.TestParent) !*Runtime {
    const runtime = try Runtime.create(alloc, &parent.children, .{ .resolve_fn = MailboxFixture.resolve }, .{ .context = fixture, .run_fn = MailboxFixture.run, .restart_waits_fn = MailboxFixture.restartWaits });
    runtime.report_sink = .{ .context = fixture, .post_fn = MailboxFixture.post };
    return runtime;
}

/// One call of the subagent tool from the root, as its model would make it.
fn callTool(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) ![]const u8 {
    return (try callToolResult(runtime, arena, input, invocation_id, worker)).body;
}

fn callToolResult(runtime: *Runtime, arena: Allocator, input: model_contract.RequestInput, invocation_id: []const u8, worker: ?*worker_runtime.WorkerRuntime) !ManagedExecutionResult {
    var request = try model_contract.validateRequest(std.testing.allocator, input);
    defer request.deinit(std.testing.allocator);
    return runtime.executeManaged(arena, &request, .{
        .caller_id = runtime.root_id,
        .invocation_id = invocation_id,
        .defaults = .{ .provider = .gateway, .model = "test", .effort = .auto, .conversation_language = session.ConversationLanguage.literal("en") },
        .max_result_bytes = 4096,
        .timestamp_ms = 1,
        .caller_worker = worker,
    });
}

/// What a `wait` that a nudge ended returns: a subagent's turn ended without
/// a report, or fx asked the caller's turn to stop for an upgrade's restart,
/// which the subagents pause for too (`WorkerRuntime.requestYield`). A prompt
/// sent before fx exits puts that restart off and the turn goes on with this
/// result, so it never says the restart is under way (`tests/e2e/tui-resume.test.ts`
/// "upgrade ctrl-g put off by a prompt does not tell the waiting model that fx is restarting").
fn nudgedWaitResult(restarting: bool) []const u8 {
    return if (restarting)
        "An upgrade restart ended this wait early. If fx restarts now, subagents pause and resume after it; if the restart is put off, they keep working. Their reports still arrive either way; wait again to read them."
    else
        "A subagent's turn ended without a report. Call status to see where things stand, or wait again.";
}

/// Release test builds turn error tracing off (`build.zig`), so without these
/// prints a failed test says only "failed without output".
fn waitForRuns(fixture: *MailboxFixture, count: usize) !void {
    const io = io_mod.getIo();
    const deadline = test_wait_limit.toDeadline(io);
    fixture.runs_mutex.lockUncancelable(io);
    defer fixture.runs_mutex.unlock(io);
    while (fixture.runs.load(.seq_cst) < count) {
        fixture.runs_changed.waitTimeout(io, &fixture.runs_mutex, deadline) catch {
            std.debug.print("waitForRuns: {d} runs did not start in time\n", .{count});
            return error.Timeout;
        };
    }
}

/// How long a test waits for the host or a fixture to reach a state: the
/// limit of such waits here and in `src/main.zig`. The 30 s that
/// `waitForSlotEnd` gives the owner's own wait, and `testing_event.setInTime`'s
/// own 5 s are apart.
pub const test_wait_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } };

/// How long a fixture thread that a test holds waits to be let go before it
/// fails. Longer than `test_wait_limit`, so a test whose own wait ran out
/// lets its holds go before they run out too.
pub const test_hold_limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

/// A thread that a test starts, joined on every way out of the test (R3.9):
/// `defer thread.end()` goes right after `start`. On a way out before the
/// test joined it, such as a failed check, `end` lets the thread go with
/// `release` and joins it, so it never waits for a hold that the check left
/// set, nor outlives what it points to. `join` joins without letting go, as
/// a test that needs the thread's end does; `end` then does nothing.
const TestThread = struct {
    thread: ?std.Thread,
    release: Release,

    /// What lets a held thread go: `run(context)`.
    const Release = struct {
        context: *anyopaque = undefined,
        run: *const fn (*anyopaque) void = noRelease,

        /// For a thread that waits on no hold.
        const none: Release = .{};

        fn noRelease(_: *anyopaque) void {}

        /// Calls `release`, such as a static hold's own.
        fn call(comptime release: fn () void) Release {
            return .{ .run = struct {
                fn run(_: *anyopaque) void {
                    release();
                }
            }.run };
        }

        /// Calls `release(context)`.
        fn with(context: anytype, comptime release: fn (@TypeOf(context)) void) Release {
            return .{ .context = @ptrCast(@constCast(context)), .run = struct {
                fn run(raw: *anyopaque) void {
                    release(@ptrCast(@alignCast(raw)));
                }
            }.run };
        }

        /// Sets `go`, the event a held thread waits on.
        fn event(go: *std.Io.Event) Release {
            return with(go, setEvent);
        }

        fn setEvent(go: *std.Io.Event) void {
            go.set(io_mod.getIo());
        }
    };

    fn start(release: Release, comptime function: anytype, args: anytype) std.Thread.SpawnError!TestThread {
        return .{ .thread = try std.Thread.spawn(.{}, function, args), .release = release };
    }

    fn join(self: *TestThread) void {
        const thread = self.thread orelse return;
        thread.join();
        self.thread = null;
    }

    fn end(self: *TestThread) void {
        if (self.thread == null) return;
        self.release.run(self.release.context);
        self.join();
    }
};

/// What `expectStartWaitEndsAtOnce` saw, for its test to name when it fails.
const StartWaitSeen = struct {
    waited_ms: i64 = 0,
    buf: [512]u8 = undefined,
    len: usize = 0,

    fn answer(self: *const StartWaitSeen) []const u8 {
        return self.buf[0..self.len];
    }
};

fn reviewerId(runtime: *Runtime, arena: Allocator) ![]const u8 {
    var lock = runtime.managed.state_store.acquireLock();
    defer lock.release();
    var registry = try runtime.managed.state_store.load(arena);
    return try arena.dupe(u8, registry.findPersistent("reviewer").?.id);
}

/// Holds the thread that settles a close just before it writes the close,
/// until a test lets it go, so the test can look at the host while the close
/// is not written yet (`close_test_controls`).
const CloseHold = struct {
    var settles = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm(write_error: ?anyerror) void {
        settles.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        close_test_controls.test_write_error = write_error;
        close_test_controls.test_hold = hold;
    }

    /// Lets a held thread go, and stops holding.
    fn disarm() void {
        close_test_controls.test_hold = null;
        close_test_controls.test_write_error = null;
        go.set(io_mod.getIo());
    }

    /// Holds the first close's write; a later close's goes straight on.
    fn hold(_: []const u8) void {
        if (settles.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

/// A working subagent `reviewer` that its parent has closed, with its close
/// held just before the write: the child is closing and the registry still
/// holds it. Initialized in place, since the host points into it.
const ClosingSubagent = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,
    /// Set by a test that leaves a thread of the host blocked for good: the
    /// host is not torn down, since that would wait for the thread.
    abandoned: bool = false,

    fn init(self: *ClosingSubagent, alloc: Allocator, write_error: ?anyerror) !void {
        self.* = .{ .arena_state = .init(alloc), .parent = undefined, .fixture = .{ .hold = true }, .runtime = undefined, .child_id = undefined };
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        try waitForRuns(&self.fixture, 1);
        self.child_id = try reviewerId(self.runtime, arena);
        CloseHold.arm(write_error);
        errdefer CloseHold.disarm();
        _ = try callTool(self.runtime, arena, .{ .close = .{ .agent = "reviewer" } }, "call-2", null);
        if (!testing_event.setInTime(&CloseHold.reached)) return error.Timeout;
    }

    fn deinit(self: *ClosingSubagent) void {
        CloseHold.disarm();
        if (!self.abandoned) {
            self.runtime.deinit();
            self.fixture.deinit();
            self.parent.deinit();
        }
        self.arena_state.deinit();
    }
};

/// One message to `reviewer` made on a thread of its own, so a call that
/// blocks fails its test instead of hanging it.
const MessageToClosing = struct {
    runtime: *Runtime,
    answer: ?[]u8 = null,
    returned: std.Io.Event = .unset,

    fn run(self: *MessageToClosing) void {
        defer self.returned.set(io_mod.getIo());
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        const body = callTool(self.runtime, arena_state.allocator(), .{ .message = .{ .agent = "reviewer", .message = "after the close" } }, "call-3", null) catch |err| {
            self.answer = std.testing.allocator.print("error {s}", .{@errorName(err)}) catch null;
            return;
        };
        self.answer = std.testing.allocator.dupe(u8, body) catch null;
    }
};

/// An allocator for the thread that makes it, which fails one allocation:
/// the `fail_at`-th it counts, from 0. It counts every allocation of that
/// thread, or only those of `len` bytes when `len` is set, and it passes the
/// other threads' through, so a slot thread's own allocations never move the
/// count. It refuses in-place growth, so the sequence is the same every run
/// (`src/core/shared/testing_allocator.zig`).
const FaultAllocator = struct {
    backing: Allocator,
    thread: std.Thread.Id,
    len: usize = 0,
    fail_at: usize = std.math.maxInt(usize),
    count: usize = 0,
    fired: bool = false,

    fn allocator(self: *FaultAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(raw: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        if (std.Thread.getCurrentId() == self.thread and (self.len == 0 or len == self.len)) {
            const index = self.count;
            self.count += 1;
            if (index == self.fail_at) {
                self.fired = true;
                return null;
            }
        }
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn free(raw: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FaultAllocator = @ptrCast(@alignCast(raw));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

/// A host whose allocations, and its owner's, fail at one index of the
/// calling thread's. `install` puts the fault allocator in place once, before
/// any slot thread of the host runs and with no allocation set to fail, so no
/// field the slot threads read is written again: `arm` and `disarm` only set
/// `fail_at`, `count` and `fired`, which `FaultAllocator.alloc` reads only on
/// the thread that made it. `deinit` frees the host, and may be called earlier
/// to end it before a restart.
const FaultedHost = struct {
    runtime: ?*Runtime,
    fault: FaultAllocator,

    fn arm(self: *FaultedHost, fail_at: usize) void {
        self.fault.count = 0;
        self.fault.fired = false;
        self.fault.fail_at = fail_at;
    }

    fn disarm(self: *FaultedHost) void {
        self.fault.fail_at = std.math.maxInt(usize);
    }

    fn deinit(self: *FaultedHost) void {
        if (self.runtime) |runtime| runtime.deinit();
        self.runtime = null;
    }
};

/// Holds a subagent's slot after its work ended and the host's end hook
/// returned, until a test lets it go, so the test can send a stop or a close
/// into the gap before the slot goes on (`publish_test_controls`).
const PublishHold = struct {
    var holds = std.atomic.Value(u32).init(0);
    var reached: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        holds.store(0, .seq_cst);
        reached = .unset;
        go = .unset;
        publish_test_controls.test_hold = hold;
    }

    /// Lets a held slot go.
    fn release() void {
        go.set(io_mod.getIo());
    }

    /// Stops holding. Call it once no slot thread runs any more, since a
    /// slot reads the hook when each of its works ends.
    fn clear() void {
        publish_test_controls.test_hold = null;
    }

    /// Holds the first end, for at most `test_hold_limit`; a later
    /// one goes straight on.
    fn hold(_: []const u8) void {
        if (holds.fetchAdd(1, .seq_cst) != 0) return;
        reached.set(io_mod.getIo());
        holdForTest(&go, "PublishHold");
    }
};

/// A subagent `reviewer` whose first work has ended, with its slot held
/// before it goes on. With `next_waits`, a second message waited for it, so
/// the host chose that message's turn as the slot's next work; otherwise the
/// child is idle. With `hosted`, the turns run on a child agent's own worker,
/// as the app's do. Initialized in place, since the host points into it.
const EndedSubagent = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    child_id: []const u8,

    fn init(self: *EndedSubagent, alloc: Allocator, next_waits: bool, hosted: bool) !void {
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{ .hold = next_waits, .hosted = if (hosted) &self.hosted_worker else null },
            .runtime = undefined,
            .child_id = undefined,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        PublishHold.arm();
        // Undone in reverse: the slot is let go, its threads end with the
        // runtime, and only then is the hook cleared.
        errdefer PublishHold.clear();
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        errdefer PublishHold.release();
        const arena = self.arena_state.allocator();
        _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "first" } }, "call-1", null);
        if (next_waits) {
            try waitForRuns(&self.fixture, 1);
            _ = try callTool(self.runtime, arena, .{ .message = .{ .agent = "reviewer", .message = "second" } }, "call-2", null);
            self.fixture.release.set(io_mod.getIo());
        }
        if (!testing_event.setInTime(&PublishHold.reached)) return error.Timeout;
        self.child_id = try reviewerId(self.runtime, arena);
        if (!next_waits) try waitUntilQuiet(self.runtime);
    }

    fn deinit(self: *EndedSubagent) void {
        PublishHold.release();
        self.runtime.deinit();
        PublishHold.clear();
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }
};

/// A report sink that keeps each report in a hand-off until the test gives
/// it to the caller's worker, as the app's does until its main loop runs
/// (`deliverReports` in src/core/app/app_agents_runtime.zig).
const HandOffSink = struct {
    worker: *worker_runtime.WorkerRuntime,
    held: std.atomic.Value(bool) = .init(false),
    /// Set once a report is held, for the test to wait on.
    posted: std.Io.Event = .unset,

    fn post(raw: ?*anyopaque, _: *Runtime, _: Delivery) PostReportError!void {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        self.held.store(true, .seq_cst);
        self.posted.set(io_mod.getIo());
    }

    fn waiting(raw: ?*anyopaque, _: *Runtime) bool {
        const self: *HandOffSink = @ptrCast(@alignCast(raw.?));
        return self.held.load(.seq_cst);
    }
};

/// Holds the host in the gap where it has told the owner a work ended and
/// has not yet cleared the child's busy flag (`end_test_controls.zig`).
const SettleGap = struct {
    var entered: std.Io.Event = .unset;
    var go: std.Io.Event = .unset;

    fn arm() void {
        entered = .unset;
        go = .unset;
        end_test_controls.test_settle_hold = hold;
    }

    fn disarm() void {
        end_test_controls.test_settle_hold = null;
    }

    fn hold(_: []const u8) void {
        entered.set(io_mod.getIo());
        go.waitUncancelable(io_mod.getIo());
    }
};

/// A trace file for the `mailbox` scope, which the host's trace lines go to in
/// these tests.
const GapTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(self: *GapTrace, alloc: Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        defer alloc.free(root);
        self.path = try std.Io.Dir.path.join(alloc, &.{ root, "gap.log" });
        errdefer alloc.free(self.path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, self.path, "mailbox");
    }

    fn deinit(self: *GapTrace, alloc: Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }

    /// Reads the first 64 KiB, which holds every line a test of this scope
    /// writes. The host appends to the file while a test polls it, so this
    /// reads from offset 0 into a fixed buffer.
    fn has(self: *const GapTrace, needle: []const u8) bool {
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{}) catch return false;
        defer file.close(io_mod.getIo());
        var buf: [64 * 1024]u8 = undefined;
        const n = file.readPositionalAll(io_mod.getIo(), &buf, 0) catch return false;
        return std.mem.find(u8, buf[0..n], needle) != null;
    }
};

/// What every gap test builds: a parent log, main's worker, a fixture that
/// runs the children, and the host. Its parts point at each other, so it stays
/// where `init` built it.
const GapFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    armed: bool,

    const Options = struct {
        /// The first run of a child waits for its release.
        hold: bool = false,
        /// The report sink takes nothing, as when the owner is gone.
        refuse_reports: bool = false,
        /// Hold the host in the gap at every end. A test that needs an end
        /// first arms the hold itself, with `arm`.
        armed: bool = true,
    };

    fn init(self: *GapFixture, options: Options) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.worker = .{};
        errdefer self.worker.deinit(alloc);
        self.fixture = .{ .hold = options.hold, .worker = &self.worker, .refuse_reports = options.refuse_reports };
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        errdefer self.runtime.deinit();
        self.armed = false;
        if (options.armed) self.arm();
    }

    /// Releases a held host first, so the runtime can join it.
    fn deinit(self: *GapFixture) void {
        const alloc = std.testing.allocator;
        SettleGap.go.set(io_mod.getIo());
        if (self.armed) SettleGap.disarm();
        self.runtime.deinit();
        self.fixture.deinit();
        self.worker.deinit(alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arm(self: *GapFixture) void {
        SettleGap.arm();
        self.armed = true;
    }

    fn arena(self: *GapFixture) Allocator {
        return self.arena_state.allocator();
    }

    /// Calls the subagent tool as main's model would.
    fn call(self: *GapFixture, input: model_contract.RequestInput, invocation_id: []const u8) ![]const u8 {
        return callTool(self.runtime, self.arena(), input, invocation_id, null);
    }
};

/// One `wait` call on its own thread, as main's worker makes it.
const GapWait = struct {
    runtime: *Runtime,
    worker: *worker_runtime.WorkerRuntime,
    /// A child the registry must no longer list when the wait returns. The
    /// wait's own thread reads the registry as it returns, in `listed_at_return`.
    child_id: ?[]const u8 = null,
    listed_at_return: bool = false,
    body: ?[]u8 = null,
    done: std.Io.Event = .unset,
    thread: std.Thread = undefined,

    fn run(self: *GapWait) void {
        var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena_state.deinit();
        if (callTool(self.runtime, arena_state.allocator(), .wait, "gap-wait", self.worker)) |text| {
            self.body = std.testing.allocator.dupe(u8, text) catch null;
        } else |_| {}
        if (self.child_id) |id| self.listed_at_return = registryLists(self.runtime, id);
        self.done.set(io_mod.getIo());
    }

    fn start(self: *GapWait) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    /// Joins the wait's thread and returns what it said, which the caller
    /// frees. Fails with `error.WaitBlockedWhileNothingWorks` when it has not
    /// returned within `test_wait_limit`; it is then cancelled so the test can
    /// finish.
    fn finish(self: *GapWait) ![]u8 {
        self.done.waitTimeout(io_mod.getIo(), test_wait_limit) catch {
            self.worker.requestCancel();
            self.thread.join();
            std.debug.print("wait stayed blocked after the end settled\n", .{});
            return error.WaitBlockedWhileNothingWorks;
        };
        self.thread.join();
        return self.body orelse error.WaitFailed;
    }
};

/// Whether the registry lists `child_id`. An unreadable registry counts as
/// listing it.
fn registryLists(runtime: *Runtime, child_id: []const u8) bool {
    var registry = runtime.managed.state_store.load(std.testing.allocator) catch return true;
    defer registry.deinit(std.testing.allocator);
    return registry.findById(child_id) != null;
}

/// Waits, in a test, until no child of `runtime` works and no message waits
/// for one, at most `test_wait_limit`, and says so when it ran out. Every
/// test that waits for a host to go quiet uses it, here and in `src/main.zig`.
/// A close of a working child is not written by then: its slot writes the
/// close once the work has ended and stopped counting as working, so a test
/// that reads the registry after such a close waits with `waitUntilClosed`
/// too.
pub fn waitUntilQuiet(runtime: *Runtime) !void {
    runtime.waitQuiet(test_wait_limit) catch |err| {
        std.debug.print("the subagent host did not go quiet in time\n", .{});
        return err;
    };
}

/// A host over one hosted subagent, as the app runs them, for a test where the
/// subagent waits for the user. `deinit` releases a wait that is still open, so
/// a test that fails does not hang the join in `Runtime.deinit`.
const HostedAskHost = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,

    /// In place, since the host points at the fields.
    fn init(self: *HostedAskHost, asks: @FieldType(MailboxFixture, "asks")) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.hosted = .{};
        errdefer self.hosted.deinit(alloc);
        self.fixture = .{ .asks = asks, .hosted = &self.hosted };
        errdefer self.fixture.deinit();
        self.runtime = try hostedMailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    fn arena(self: *HostedAskHost) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *HostedAskHost) void {
        self.hosted.requestStop();
        self.runtime.deinit();
        self.fixture.deinit();
        self.hosted.deinit(std.testing.allocator);
        self.parent.deinit();
        self.arena_state.deinit();
    }
};

fn formatFailedResult(alloc: Allocator, failure: ?[]const u8, partial: ?[]const u8) ![]u8 {
    const reason = failure orelse "failure reason unavailable";
    const text = partial orelse "";
    return alloc.print("Subagent failed: {s}. Earlier tool calls may have completed; their effects are not rolled back.{s}{s}", .{
        reason,
        if (text.len > 0) "\n\nPartial result:\n" else "",
        text,
    });
}

/// How often a message that waits for a starting work's turn asks again.
/// How often a message waiting for its child's start looks again at main's
/// cancel and at fx's wait to restart, which send no signal.
const start_wait_recheck_ms = 50;

/// A continuation work saved at the open whose slot has not started
/// (`Runtime.held_continues`). Owns its ids.
const HeldContinue = struct {
    child_id: []u8,
    old_work_id: []u8,
    work_id: []u8,

    fn deinit(self: *HeldContinue, alloc: Allocator) void {
        alloc.free(self.child_id);
        alloc.free(self.old_work_id);
        alloc.free(self.work_id);
    }
};

/// One message waiting for its child's starting turn (`Runtime.start_waits`).
/// A child being closed for good (`Runtime.closing`).
const Closing = struct {
    id: []u8,
    /// Whether a thread is writing its close, so no other writes it too.
    settling: bool = false,
    /// Whether the thread writing the close nudges the owner's `wait`
    /// once its write returns: a user's turn that ended meanwhile found
    /// the close being written and left its own nudge to that thread.
    nudge_after: bool = false,
};

/// What names a close's work in the log; the child's id follows.
const close_work_prefix = "fxclose:";

const StartWait = struct {
    child_id: []const u8,
    closed: bool = false,
};
const sent_result_bytes = 256 + domain.max_agent_name_bytes;

/// `message`'s answer when the child takes it now. Main is told not to wait,
/// since each report starts its next turn and a wait keeps the user out. A
/// subagent's turn end sends its own report, so it may still wait for its
/// children.
fn sentResult(buf: []u8, agent: []const u8, owner_has_parent: bool) []const u8 {
    if (owner_has_parent) return std.mem.print(buf, "Sent to {s}, which works on it now. Its report arrives on its own when the work ends; keep working or end your turn.", .{agent}) catch "Sent.";
    return std.mem.print(buf, "Sent to {s}, which works on it now. Do not call wait. Do any other work you have, then end your turn with a short status. Its report starts your next turn when the work ends.", .{agent}) catch "Sent.";
}

const start_failed_result_bytes = 512 + domain.max_agent_name_bytes;

/// Why a start failed, in words for the model, from the name of its error,
/// which the finish saves with the work, so a report posted after a restart
/// says the same (`managed_owner.WorkEnd.startFailure`). An error with no
/// words here is named as it is.
fn startCauseText(name: []const u8) []const u8 {
    const causes = [_]struct { []const u8, []const u8 }{
        .{ @errorName(error.ThreadSpawnFailed), "fx could not start a thread for it" },
        .{ @errorName(error.OutOfMemory), "fx ran out of memory" },
        .{ @errorName(error.OwnerClosed), "fx is closing" },
        .{ @errorName(error.ChildBusy), "its record still holds an earlier work" },
        .{ @errorName(error.ReceiverRestarting), "fx is restarting for an upgrade" },
    };
    for (causes) |cause| if (std.mem.eql(u8, name, cause[0])) return cause[1];
    return name;
}

/// `end` with the count of the parent's messages its work carried when its
/// turn never began.
fn endWithUnrun(end: child_state.EndFacts, messages: usize) child_state.EndFacts {
    var with = end;
    with.unrun_messages = messages;
    return with;
}

/// `message`'s answer when the subagent's slot could not start the work and
/// the work was ended, so the subagent is idle (`Owner.endUnstarted`).
fn startFailedResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run. {s} is idle, so send the message again if it is still needed.", .{ agent, cause, agent }) catch "The subagent did not start, and your message did not run. It is idle, so send the message again if it is still needed.";
}

/// What `startFailedStuckResult` says when its buffer is too small for the
/// names in it.
const start_failed_stuck_fallback = "The subagent did not start, and your message did not run. It refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that the subagent needs an fx restart.";

/// `message`'s answer when the slot could not start the work and its end
/// could not be recorded: the registry keeps the work running with no slot, so
/// the subagent refuses messages until fx restarts, and a close of it cannot
/// be saved either. It names what main can do: the work goes to a subagent
/// with another name, and only the user can restart fx.
fn startFailedStuckResult(buf: []u8, agent: []const u8, cause: []const u8) []const u8 {
    return std.mem.print(buf, "{s} did not start: {s}. Your message did not run, and fx could not reset {s}: it refuses messages until fx restarts, and a close of it cannot be saved either. Send the work to a subagent with another name, and tell the user that {s} needs an fx restart.", .{ agent, cause, agent, agent }) catch start_failed_stuck_fallback;
}

/// A report's text for a work whose slot could not start: its messages never
/// ran, one or the `messages` that joined it. It does not say whether the
/// subagent is idle, which the host reads after it builds this text, and the
/// report's `next` says when it is. When `held`, the last sentence says to call
/// `status` before the message is sent again, because the subagent's record
/// still holds an earlier work. Allocated in `a`.
fn startFailedReport(a: Allocator, cause: []const u8, messages: usize, held: bool) ![]const u8 {
    // A continuation carries no message: the upgrade restart stopped the turn
    // partway, and nothing resumes it until the owner writes again.
    if (messages == 0) {
        if (held) return a.print("The subagent could not continue the turn that the upgrade restart stopped: {s}. Call status before you send it a message to go on.", .{cause});
        return a.print("The subagent could not continue the turn that the upgrade restart stopped: {s}. Send it a message to go on.", .{cause});
    }
    if (messages > 1) {
        if (held) return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Call status before you send them again.", .{ messages, cause });
        return a.print("The subagent could not start the work your {d} messages made: {s}. They never ran. Send them again if they are still needed.", .{ messages, cause });
    }
    if (held) return a.print("The subagent could not start the work your message made: {s}. It never ran. Call status before you send the message again.", .{cause});
    return a.print("The subagent could not start the work your message made: {s}. It never ran. Send the message again if it is still needed.", .{cause});
}

/// A failed start's report when fx cannot build `startFailedReport`'s text: it
/// names no cause and no count, and is true for any of them.
const start_failed_report_fallback = "The subagent could not start the work you sent it. It never ran. Call status before you send it again.";

/// The most lines an open tells the user of the children it left out
/// (`Runtime.tellUnread`), so that a log with many of them does not fill the
/// screen on each open.
const max_unread_notices = 5;

/// Pure: how many of `count` left-out children an open names, one line each.
/// When they do not all fit in `max_unread_notices` lines, the last line
/// counts the others (`unreadRestNotice`).
fn namedUnreadCount(count: usize) usize {
    return if (count <= max_unread_notices) count else max_unread_notices - 1;
}

/// Pure: what the user is told of the `count` children an open left out past
/// the ones it names (`namedUnreadCount`). `alloc` owns the result.
fn unreadRestNotice(alloc: Allocator, count: usize) Allocator.Error![]u8 {
    return alloc.print("fx can't read what this session's log saved for {d} more of its subagents, so it left them out too. Their own logs are still saved.", .{count});
}

/// Pure: what the user is told of `child`, which the registry left out
/// (`Runtime.tellUnread`). It names the child, so a later child of the same
/// name is not the one it speaks of. `alloc` owns the result.
fn unreadNotice(alloc: Allocator, child: child_state.Unread) Allocator.Error![]u8 {
    if (child.agent) |name| return alloc.print("fx can't read what this session's log saved for its subagent {s} ({s}), so it left that subagent out. That subagent's own log is still saved.", .{ name, child.id });
    return alloc.print("fx can't read what this session's log saved for one of its subagents ({s}), so it left that subagent out. That subagent's own log is still saved.", .{child.id});
}

/// What decides whether a child is idle once its work's report goes
/// (`Runtime.idleFactsAfterEnd`).
const IdleFacts = struct {
    /// The parent's messages the ended turn never took, which become its
    /// next work.
    leftovers: bool = false,
    /// The user closed the child, which ended the work.
    user_closed: bool = false,
    /// A close of the child is under way.
    closing: bool = false,
    /// A message from the parent waits to start the child's next turn.
    waiting: bool = false,
    /// A turn the parent didn't start waits to open.
    turn_waiting: bool = false,
    /// The child is still in the registry.
    open: bool = false,
    /// Every later message to the child fails the same way, as when its
    /// profile cannot be loaded, so there is nothing to keep it for.
    unusable: bool = false,
    /// The report says a message could not start, and the registry still
    /// holds an earlier work for the child, so messages to it are refused.
    holds_work: bool = false,

    fn idle(self: IdleFacts) bool {
        return self.open and !self.leftovers and !self.user_closed and !self.closing and !self.waiting and !self.turn_waiting and !self.unusable and !self.holds_work;
    }
};

/// An idle subagent a new subagent's start names, with what it is for.
const IdleEntry = struct {
    name: []const u8,
    purpose: ?[]const u8 = null,
};

/// What the owner is told, after naming the idle subagents or listing all
/// of them: judgment, not a rule. A subagent's context is worth keeping
/// while related work may come; the owner closes one whose work is done,
/// and asks the user when only the user knows.
const manage_guidance =
    "Give related work to the one whose context fits instead of a new name. Keep or close each as its work requires, and ask the user when you cannot tell.";

/// `message`'s answer when it starts a new child: `sent`, then, when the
/// user closed the child that had its name or other subagents are idle,
/// that it starts with no history, and up to `Runtime.max_named_idle` of
/// the idle ones, each with what it is for, and a count of the rest. A
/// parent tends to start a new subagent for each task and leave the
/// finished ones idle; this keeps them in view at the moment it chooses.
/// Caller owns the result.
fn startedResult(alloc: Allocator, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) ![]const u8 {
    if (!user_closed and idle.len == 0) return alloc.dupe(u8, sent);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // An allocating writer fails only when it cannot grow.
    writeStarted(&out.writer, sent, agent, user_closed, idle) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeStarted(writer: *std.Io.Writer, sent: []const u8, agent: []const u8, user_closed: bool, idle: []const IdleEntry) std.Io.Writer.Error!void {
    if (user_closed) {
        try writer.print("{s} The user closed the earlier {s}, so this one starts with no history.", .{ sent, agent });
    } else {
        try writer.print("{s} {s} is new and starts with no history.", .{ sent, agent });
    }
    if (idle.len == 0) return;
    try writer.writeAll(" Idle subagents, each with its own context:");
    const named = @min(idle.len, Runtime.max_named_idle);
    for (idle[0..named]) |entry| {
        try writer.print("\n- {s}", .{entry.name});
        if (entry.purpose) |purpose| try writer.print(": {s}", .{purpose});
    }
    if (idle.len > named) try writer.print("\n- and {d} more", .{idle.len - named});
    try writer.print("\n{s}", .{manage_guidance});
}

/// One subagent in its owner's list (`Runtime.teamNote`).
const TeamRow = struct {
    name: []const u8,
    state: []const u8,
    outcome: ?[]const u8 = null,
    purpose: ?[]const u8 = null,
};

const team_head = "Runtime context: your subagents. Each keeps its own conversation until you close it.";
const team_guidance =
    "Manage them with judgment, as a lead manages a team: give related work to an idle one that already has the context, keep one while related work is likely to follow, and close one whose work is done when nothing ahead needs its context. When you cannot tell which ones the user still needs, ask the user at a natural point, such as when your list grows or the task ends, with your suggestion for each. Do not close one only to shorten this list.";

/// Pure: the owner's list of `rows`, up to `max_listed` of them with a
/// count of the rest, and how to manage them. Caller owns the result.
fn teamNoteText(alloc: Allocator, rows: []const TeamRow, max_listed: usize) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeTeam(&out.writer, rows, max_listed) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeTeam(writer: *std.Io.Writer, rows: []const TeamRow, max_listed: usize) std.Io.Writer.Error!void {
    try writer.writeAll(team_head);
    const listed = @min(rows.len, max_listed);
    for (rows[0..listed]) |row| {
        try writer.print("\n- {s}: {s}", .{ row.name, row.state });
        if (row.outcome) |outcome| try writer.print(", last work {s}", .{outcome});
        try writer.writeByte('.');
        if (row.purpose) |purpose| try writer.print(" For: {s}", .{purpose});
    }
    if (rows.len > listed) try writer.print("\n- and {d} more; status lists every one.", .{rows.len - listed});
    try writer.print("\n{s}", .{team_guidance});
}

/// `message`'s refusal when the child's running turn already holds as many
/// unread messages as it takes.
fn capacityResult(buf: []u8, agent: []const u8) []const u8 {
    return std.mem.print(buf, "{s} already has {d} unread messages from you. Its next step reads them; send this one again after that, or wait for its report.", .{ agent, managed_owner.max_unread_feedback }) catch "The subagent already has too many unread messages from you.";
}

/// `message`'s answer when the child is busy and the message waits.
fn queuedResult(buf: []u8, agent: []const u8) []const u8 {
    return std.mem.print(buf, "{s} is busy, so the message waits and starts its next turn. Its report arrives on its own.", .{agent}) catch "Queued.";
}

/// What a cancelled work's report says about its end.
fn cancelledSentence(cause: ?child_state.Cause) []const u8 {
    const known = cause orelse return "Its turn was cancelled before it finished.";
    return switch (known) {
        .user_stop => "The user stopped its turn before it finished.",
        .fx_quit => "fx quit before it finished.",
        .user_close => "The user closed it before it finished. A later message to its name starts a new one.",
    };
}

/// `note`, then the text the subagent had written, when it wrote any.
fn withPartial(a: Allocator, note: []const u8, partial: ?[]const u8) ![]const u8 {
    const text = partial orelse return note;
    return a.print("{s}\n\nWhat it had written:\n{s}", .{ note, text });
}

/// A crash lost the work before the child started it (D33).
const lost_result = "fx stopped before this message reached the subagent, so it never ran. Send it again if it is still needed.";

fn managedAdmissionReady(
    alloc: Allocator,
    child_id: []const u8,
    created: bool,
) !Runtime.ManagedAdmission {
    return .{ .ready = .{ .child_id = try alloc.dupe(u8, child_id), .created = created } };
}

fn managedAdmissionRejected(
    alloc: Allocator,
    child_id: ?[]const u8,
    why: refusal.Refusal,
) !Runtime.ManagedAdmission {
    return .{ .rejected = .{
        .child_id = if (child_id) |value| try alloc.dupe(u8, value) else null,
        .refusal = why,
    } };
}

fn makeManagedWork(
    alloc: Allocator,
    operation_id: []const u8,
    request_fingerprint: [32]u8,
    request: model_contract.Request,
    options: ExecuteOptions,
) !child_state.ActiveWork {
    const message = request.message.message;
    const id = try alloc.dupe(u8, operation_id);
    errdefer alloc.free(id);
    const owned_message = try alloc.dupe(u8, message);
    errdefer alloc.free(owned_message);
    const root_context = if (options.root_user_intent_context.len == 0)
        &.{}
    else
        try alloc.dupe(u8, options.root_user_intent_context);
    errdefer if (root_context.len > 0) alloc.free(root_context);
    return .{
        .id = id,
        .request_fingerprint = request_fingerprint,
        .message = owned_message,
        .root_user_intent_context = @constCast(root_context),
        .root_user_messages = try cloneStrings(alloc, options.root_user_messages),
        .root_user_evidence_complete = options.root_user_evidence_complete,
        .permission_mode = options.parent_permission_mode,
        .created_at_ms = options.timestamp_ms,
    };
}

fn assistantTextForWork(
    history: []const types.HistoryTurn,
    work_id: []const u8,
) ?[]const u8 {
    return switch (turnForWork(history, work_id) orelse return null) {
        .assistant => |value| value.assistant,
        .interrupted => |value| value.assistant orelse "",
        .compacted_summary => null,
    };
}

/// The newest saved turn of work `work_id`.
fn turnForWork(history: []const types.HistoryTurn, work_id: []const u8) ?types.HistoryTurn {
    var index = history.len;
    while (index > 0) {
        index -= 1;
        const candidate_work_id = session.historyTurnWorkId(history[index]) orelse continue;
        if (std.mem.eql(u8, candidate_work_id, work_id)) return history[index];
    }
    return null;
}

/// The files `files` changed, each path once, as one list; null when none.
/// Only the file tools record changes, so a shell command's are not in it.
fn listChangedFiles(a: Allocator, files: []const types.FileEvidence) !?[]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (files) |file| {
        if (file.status != .success or !execution_memory.isMutationFileAction(file.action)) continue;
        for (paths.items) |known| {
            if (std.mem.eql(u8, known, file.path)) break;
        } else try paths.append(a, file.path);
    }
    if (paths.items.len == 0) return null;
    return try std.mem.join(a, ", ", paths.items);
}

/// Builds the parent-facing guidance for a rejected model override.
fn modelOverrideFailureMessage(
    alloc: Allocator,
    comptime kind: enum { ambiguous, unknown },
    raw_model: []const u8,
    candidates: []const []const u8,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    // An allocating writer fails only when it cannot grow.
    writeModelOverrideFailureMessage(&out.writer, kind, raw_model, candidates) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeModelOverrideFailureMessage(
    writer: *std.Io.Writer,
    comptime kind: anytype,
    raw_model: []const u8,
    candidates: []const []const u8,
) std.Io.Writer.Error!void {
    switch (kind) {
        .ambiguous => {
            try writer.print("model override '{s}' matches multiple catalog models: ", .{raw_model});
            for (candidates, 0..) |candidate, index| {
                if (index > 0) try writer.writeAll(", ");
                try writer.writeAll(candidate);
            }
            try writer.writeAll(". Retry with an exact catalog model ID from `fx models ls --json`.");
        },
        .unknown => {
            try writer.print("unknown model override '{s}'", .{raw_model});
            if (candidates.len > 0) {
                try writer.writeAll(". Closest catalog matches: ");
                for (candidates, 0..) |candidate, index| {
                    if (index > 0) try writer.writeAll(", ");
                    try writer.writeAll(candidate);
                }
                try writer.writeByte('.');
            } else {
                try writer.writeAll("; no catalog model names match it.");
            }
            try writer.writeAll(" Run `fx models ls --json` to list the exact IDs, or omit model to inherit the parent's model.");
        },
    }
}

/// Resolves the defaults used to seed a new child session. When the override
/// passed catalog resolution, `resolved_model` is the canonical catalog ID and
/// wins over the raw override text. The returned value borrows the override or
/// resolved model; the request, the resolved model, and the original defaults
/// must outlive the result.
fn effectiveDefaults(
    defaults: Defaults,
    override: model_contract.Override,
    resolved_model: ?[]const u8,
) Defaults {
    var resolved = defaults;
    if (override.model) |model| resolved.model = resolved_model orelse model;
    if (override.effort) |effort| resolved.effort = effort;
    return resolved;
}

fn captureAdmission(
    raw: ?*anyopaque,
    alloc: Allocator,
    request: execution.CaptureRequest,
) execution.ServiceError!domain.AdmissionSnapshot {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    var snapshot = self.authority_resolver.resolve(alloc, request.child_id) catch
        return error.AdmissionFailed;
    defer snapshot.deinit(alloc);
    return admissionFrom(alloc, request, &snapshot);
}

/// A child's admission from its resolved authority and `request`'s saved
/// preferences.
fn admissionFrom(
    alloc: Allocator,
    request: execution.CaptureRequest,
    snapshot: *const authority.Snapshot,
) execution.ServiceError!domain.AdmissionSnapshot {
    return domain.captureAdmission(alloc, .{
        .parent_id = request.parent_id,
        .source_id = request.source_id,
        .model = request.preferences.model,
        .provider = request.preferences.provider,
        .effort = request.preferences.effort,
        .ultrafast_mode = request.preferences.ultrafast_mode,
        .permission_mode = snapshot.permission_mode,
        .tool_names = snapshot.tools,
        .rules = snapshot.rules,
        .grants = snapshot.grants,
        .permission_state = snapshot.permission_state,
        .integration_names = snapshot.integrations,
        .mcp_view = snapshot.mcp_view,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AdmissionFailed,
    };
}

/// Relays a child's approval request to its parent, for the owner's hook.
fn noteApprovalHook(raw: *anyopaque, child_id: []const u8, name: []const u8, label: []const u8) bool {
    const self: *Runtime = @ptrCast(@alignCast(raw));
    return self.noteChildApproval(child_id, name, label);
}

fn bindChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!void {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    const bind_fn = self.child_runner.bind_fn orelse return;
    return bind_fn(self.child_runner.context, turn, cancel);
}

fn runChild(
    raw: ?*anyopaque,
    turn: *execution.TurnContext,
    message: domain.QueuedMessage,
    admission: domain.AdmissionSnapshot,
    cancel: *std.atomic.Value(bool),
) execution.ServiceError!execution.RunOutcome {
    const self: *Runtime = @ptrCast(@alignCast(raw.?));
    return self.child_runner.run_fn(
        self.child_runner.context,
        turn,
        message,
        admission,
        cancel,
    );
}

const YieldedCandidate = enum {
    skip,
    no_saved_admission,
    ready,
};

fn yieldedContinuationCandidate(child: child_state.Child, closing: bool) YieldedCandidate {
    if (closing) return .skip;
    if (child.kind != .persistent) return .skip;
    switch (child.phase) {
        .idle, .interrupted => {},
        .running, .awaiting_approval, .finished => return .skip,
    }
    if (child.active != null) return .skip;
    const outcome = child.last_outcome orelse return .skip;
    if (outcome != .cancelled and outcome != .interrupted) return .skip;
    if (child.last_work_id == null) return .skip;
    if (child.last_admission == null) return .no_saved_admission;
    return .ready;
}

fn cloneStrings(
    alloc: Allocator,
    source: []const []const u8,
) ![][]u8 {
    const result = try alloc.alloc([]u8, source.len);
    var built: usize = 0;
    errdefer {
        for (result[0..built]) |value| alloc.free(value);
        alloc.free(result);
    }
    for (source) |value| {
        result[built] = try alloc.dupe(u8, value);
        built += 1;
    }
    return result;
}

pub const ModePolicy = union(enum) {
    full,
    active: struct {
        registry: mode_registry.Registry,
        id: []const u8,
    },

    fn allows(
        self: ModePolicy,
        tool_set: tool_set_contract.ToolSet,
        tool_name: []const u8,
    ) bool {
        return switch (self) {
            .full => true,
            .active => |active| active.registry.toolAllowed(
                tool_set,
                active.id,
                tool_name,
            ),
        };
    }
};

pub const CapabilityPolicy = struct {
    tool_set: tool_set_contract.ToolSet,
    mode: ModePolicy,
};

pub fn captureHostAuthorityWithMcpView(
    alloc: Allocator,
    policy: CapabilityPolicy,
    integration_names: []const []const u8,
    rules: types.PermissionRuleSet,
    grants: []const types.PermissionGrant,
    permission_state: session_permission_state.State,
    mcp_view: ?*const mcp_access.View,
) !authority.HostAuthority {
    var tool_names: std.ArrayList([]const u8) = .empty;
    defer tool_names.deinit(alloc);
    for (policy.tool_set.registry.tools) |registered_tool| {
        if (!policy.mode.allows(policy.tool_set, registered_tool.name)) continue;
        if (permissions.rulesDenyAllTargetsForTool(rules, registered_tool.name)) continue;
        try tool_names.append(alloc, registered_tool.name);
    }
    // toolbox's open and search are decided under the names of the tools
    // they replaced, so a child's profile can keep or drop each one.
    if (toolbox_core.isAdvertised(tool_names.items)) for (toolbox_core.replaced) |name| {
        if (permissions.rulesDenyAllTargetsForTool(rules, name)) continue;
        try tool_names.append(alloc, name);
    };
    return authority.HostAuthority.captureWithPermissionStateAndMcpView(
        alloc,
        tool_names.items,
        integration_names,
        rules,
        grants,
        permission_state,
        mcp_view,
    );
}

/// What each stop, close and quit test builds: a parent log, a fixture that
/// runs the children, and the host. Its parts point at each other, so it stays
/// where `init` built it. A test whose host a quit already tore down sets
/// `torn_down`, and `deinit` leaves the host alone.
const StopFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    fixture: MailboxFixture,
    runtime: *Runtime,
    torn_down: bool = false,

    fn init(self: *StopFixture, options: MailboxFixture) !void {
        const alloc = std.testing.allocator;
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        self.fixture = options;
        errdefer self.fixture.deinit();
        self.runtime = try mailboxRuntime(alloc, &self.fixture, &self.parent);
        self.torn_down = false;
    }

    fn deinit(self: *StopFixture) void {
        if (!self.torn_down) self.runtime.deinit();
        self.fixture.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *StopFixture) Allocator {
        return self.arena_state.allocator();
    }
};

/// One hold of a slot at a point an inline test chose: the first slot that
/// reaches it waits until `release`, and the test learns it is there with
/// `waitHeld`. The controls' hooks in `end_test_controls.zig` and
/// `start_test_controls.zig` call `once`.
const TestHold = struct {
    held: std.Io.Event = .unset,
    go: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    fn reset(self: *TestHold) void {
        self.held = .unset;
        self.go = .unset;
        self.calls.store(0, .seq_cst);
    }

    fn once(self: *TestHold) void {
        if (self.calls.fetchAdd(1, .seq_cst) != 0) return;
        self.held.set(io_mod.getIo());
        holdForTest(&self.go, "TestHold");
    }

    fn release(self: *TestHold) void {
        self.go.set(io_mod.getIo());
    }

    fn waitHeld(self: *TestHold) !void {
        self.held.waitTimeout(io_mod.getIo(), test_wait_limit) catch return error.Timeout;
    }
};

/// A hold at the control `field` of `Controls`, whose hook takes the child's
/// id.
fn HeldAt(comptime Controls: type, comptime field: []const u8) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8) void {
            hold.once();
        }

        fn arm() void {
            hold.reset();
            @field(Controls, field) = at;
        }

        /// Stops holding. Call it once no slot thread runs any more, since a
        /// slot reads the hook when each of its works ends.
        fn clear() void {
            @field(Controls, field) = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

/// The start of a work, before its worker attaches.
const HeldStart = HeldAt(start_test_controls, "test_hold");

/// A hold at `end_test_controls.test_hold_run`, which `recorded` picks: after a
/// work's turn ended, before the slot records its end (false), or after it
/// recorded the end, before the host's end hook runs (true).
fn HeldRun(comptime recorded: bool) type {
    return struct {
        var hold = TestHold{};

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded == recorded) hold.once();
        }

        fn arm() void {
            hold.reset();
            end_test_controls.test_hold_run = at;
        }

        /// Stops holding. Call it once no slot thread runs any more, since a
        /// slot reads the hook when each of its works ends.
        fn clear() void {
            end_test_controls.test_hold_run = null;
        }

        fn release() void {
            hold.release();
        }

        fn waitHeld() !void {
            try hold.waitHeld();
        }
    };
}

/// A work whose end is recorded, before the host's end hook runs.
const HeldRecorded = HeldRun(true);

/// Waits for the slot of `child_id` to end its last work, which is the slot's
/// `done` event: the slot sets it after its end hook returned, so every write
/// that end makes is in by then, the close of a closing child included.
/// `waitUntilQuiet` is not enough for a test that reads that state: the host
/// stops counting a closing child as working (`endClosingWorkLocked`) before it
/// writes the close (`settleClose`).
fn waitForSlotEnd(runtime: *Runtime, child_id: []const u8) !void {
    _ = runtime.managed.wait(child_id, .{ .clock = .awake, .raw = .fromSeconds(30) }) catch |err| {
        // A closed child is gone from the registry once its slot ends.
        if (err != error.ChildUnavailable) return err;
    };
    try std.testing.expect(!runtime.managed.hasRunningChild(child_id));
}

/// What a stop hook did. A hook counts itself as entered only once the wait it
/// makes for the slot has succeeded. A wait that ran out is counted apart and
/// says what it waited for, so a test or cell that checks both fails when the
/// slot never went on, and does not read on as if it had.
const InStopCount = struct {
    entered: std.atomic.Value(u32) = .init(0),
    timed_out: std.atomic.Value(u32) = .init(0),

    fn reset(self: *InStopCount) void {
        self.entered.store(0, .seq_cst);
        self.timed_out.store(0, .seq_cst);
    }

    /// Notes how a hook's wait for `what` ended.
    fn note(self: *InStopCount, waited: anyerror!void, what: []const u8) void {
        waited catch {
            _ = self.timed_out.fetchAdd(1, .seq_cst);
            std.debug.print("a stop's hook waited 10 s and {s}\n", .{what});
            return;
        };
        _ = self.entered.fetchAdd(1, .seq_cst);
    }
};

/// The slot's end and the host's hold in a parent's stop or close
/// (`end_test_controls.test_hold_stop`): the slot waits after its turn ended and
/// before it records the end, and again once it has. From its hook the stop or
/// close lets the slot go and waits until the end is recorded, so the end runs
/// right after the owner stopped the turn.
const EndInStop = struct {
    var before = TestHold{};
    var after = TestHold{};
    var count = InStopCount{};

    fn heldAt(_: []const u8, recorded: bool) void {
        if (recorded) after.once() else before.once();
    }

    fn inStop(_: []const u8) void {
        before.release();
        count.note(after.waitHeld(), "the slot's end was not recorded");
    }

    fn arm() void {
        before.reset();
        after.reset();
        count.reset();
        end_test_controls.test_hold_run = heldAt;
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        before.release();
        after.release();
    }
};

/// The same for a work the slot starts or the host chose, held before its
/// worker attaches: the hook lets the worker attach and waits until it has, so
/// the attach runs right after the owner stopped the work.
const AttachInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        HeldStart.release();
        count.note(AttachedHold.first.waitHeld(), "the work's worker did not attach");
    }

    fn arm() void {
        count.reset();
        HeldStart.arm();
        AttachedHold.arm(0);
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        HeldStart.clear();
        fixture_run_hook = null;
        end_test_controls.test_hold_stop = null;
    }

    fn release() void {
        HeldStart.release();
        AttachedHold.release();
    }
};

/// The same for a work the host chose that ends before its worker attaches: the
/// hook lets the slot go on and waits until the work's end is recorded.
const EndedInStop = struct {
    var count = InStopCount{};

    fn inStop(_: []const u8) void {
        PublishHeldTwice.first.release();
        count.note(HeldRecorded.waitHeld(), "the work's end was not recorded");
    }

    fn arm() void {
        count.reset();
        HeldRecorded.arm();
        end_test_controls.test_hold_stop = inStop;
    }

    fn clear() void {
        end_test_controls.test_hold_run = null;
        end_test_controls.test_hold_stop = null;
    }
};

// ---------------------------------------------------------------------------
// The accounting table.
//
// The rule, for each message `m` that main sent to a subagent
// (`tests/tla/subagent/StopMessage.tla` NoSilentLoss and CountedNeverRead).
// An account of `m` is one of: (i) `m`'s turn began; (ii) a count includes `m`,
// the N of a stop's or close's answer or of a user's note the host delivered;
// (iii) the report of `m`'s own work says the work failed or was cancelled.
//
//   R1, never false: if (ii) or (iii) holds for `m`, its turn never begins.
//   R2, never silent: if `m`'s turn never begins, (ii) or (iii) holds.
//   R3, once: `m` has exactly one account. A count beside the report of a work
//   that failed for another cause is two; so are two counts.
//
// Every cell below puts one subagent in one window of its slot, has one actor
// or two in a row act there, lets everything finish, and checks the three
// rules from what main reads and what ran. The cells that no key press or
// production caller reaches stay in the table as the host's contracts: the
// user's stop in any slot window (`Runtime.userStopped` is called only while
// the child's run is in flight or the user's own turn runs, and both have
// ended before the slot goes on), and a work cancelled before it attaches on
// its own (`Owner.cancel` has no production caller).

const Scenario = enum {
    /// A turn is running and one message of the parent's joined it unread.
    running_unread,
    /// The first work's turn returned and its end is not recorded yet: nothing
    /// else waits (`_clean`), or a message joined its turn and is kept.
    returned_clean,
    returned_kept,
    /// The second work, chosen from a waiting message, ended before its worker
    /// attached, and its end is not recorded yet: its bind failed, or it was
    /// cancelled before it attached.
    returned_failed,
    returned_cancelled,
    /// The same, with the end recorded and the host's end hook not run yet; a
    /// message waits, which the hook installs as the next work.
    recorded_clean,
    recorded_kept,
    recorded_waiting,
    recorded_failed,
    recorded_cancelled,
    /// The hook returned and the slot has not gone on: nothing is next.
    gap_idle,
    gap_after_failed,
    gap_after_cancelled,
    /// The hook chose a next work of one message, or of two joined, which has
    /// no worker yet. It would run, its bind would fail, or it was cancelled.
    next_one,
    next_two,
    next_one_failed,
    next_two_failed,
    next_one_cancelled,
    next_two_cancelled,
    /// The user's turn ended and the waiting message, or two, started a new
    /// slot that has bound and not attached its worker.
    starting_one,
    starting_two,
    /// Two works in a row, each ending with a message unread, the first one's
    /// dropped by a stop before the second began.
    two_works_unread,
    /// The first work fails with a message kept: its end is recorded and the
    /// host's hook has not run.
    recorded_kept_failed_first,
    /// The first work fails with a message waiting, and the hook has chosen it.
    gap_next_failed_first,
    /// The first work's worker attached, and its turn has not begun.
    attached_not_begun,
    /// The same for the work the host chose from a waiting message.
    next_attached_not_begun,

    /// A hosted run binds to the child agent's own worker, as the app's do;
    /// the cells that make a work fail or cancel before it attaches need it.
    fn hosted(self: Scenario) bool {
        return switch (self) {
            .running_unread,
            .returned_failed,
            .returned_cancelled,
            .recorded_failed,
            .recorded_cancelled,
            .gap_after_failed,
            .gap_after_cancelled,
            .next_one_failed,
            .next_two_failed,
            .next_one_cancelled,
            .next_two_cancelled,
            => true,
            else => false,
        };
    }

    /// Whether the first work's run waits for a release.
    fn holdsFirstWork(self: Scenario) bool {
        return switch (self) {
            .returned_clean, .recorded_clean, .gap_idle, .starting_one, .starting_two, .attached_not_begun => false,
            else => true,
        };
    }

    fn steerable(self: Scenario) bool {
        return switch (self) {
            .running_unread, .returned_kept, .recorded_kept, .two_works_unread, .recorded_kept_failed_first => true,
            else => false,
        };
    }
};

/// The first and the second hold of each kind a cell uses: after a work's turn
/// returned (`recorded` false) or after its end is recorded (true), and after
/// the host's end hook returned.
fn HeldRunTwice(comptime recorded: bool) type {
    return struct {
        var first = TestHold{};
        var second = TestHold{};
        var calls = std.atomic.Value(u32).init(0);

        fn at(_: []const u8, now_recorded: bool) void {
            if (now_recorded != recorded) return;
            switch (calls.fetchAdd(1, .seq_cst)) {
                0 => first.once(),
                1 => second.once(),
                else => {},
            }
        }

        fn arm() void {
            first.reset();
            second.reset();
            calls.store(0, .seq_cst);
            end_test_controls.test_hold_run = at;
        }

        fn release() void {
            first.release();
            second.release();
        }
    };
}

const RunHeld = HeldRunTwice(false);
const RecordedHeld = HeldRunTwice(true);

/// The hold at the top of the fixture's `run`: a work's worker has attached
/// and its turn has not begun. It holds the run with the index `armed_for`:
/// 0 is the first work, 1 the one the host chooses next.
const AttachedHold = struct {
    var first = TestHold{};
    var calls = std.atomic.Value(u32).init(0);
    var armed_for: u32 = 0;

    fn at() void {
        if (calls.fetchAdd(1, .seq_cst) == armed_for) first.once();
    }

    fn arm(run_index: u32) void {
        first.reset();
        calls.store(0, .seq_cst);
        armed_for = run_index;
        fixture_run_hook = at;
    }

    fn release() void {
        first.release();
    }
};

/// Test builds run it at the top of `MailboxFixture.run`, before the run looks at
/// its cancel; null unless a cell holds the attached work.
var fixture_run_hook: ?*const fn () void = null;

const PublishHeldTwice = struct {
    var first = TestHold{};
    var second = TestHold{};
    var calls = std.atomic.Value(u32).init(0);

    fn at(_: []const u8) void {
        switch (calls.fetchAdd(1, .seq_cst)) {
            0 => first.once(),
            1 => second.once(),
            else => {},
        }
    }

    fn arm() void {
        first.reset();
        second.reset();
        calls.store(0, .seq_cst);
        publish_test_controls.test_hold = at;
    }

    fn release() void {
        first.release();
        second.release();
    }
};

/// One cell's subagent: a parent log, a fixture that runs its children, and
/// the host, which point at each other, so it stays where `init` built it.
const AccountCell = struct {
    alloc: Allocator,
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    hosted_worker: worker_runtime.WorkerRuntime,
    fixture: MailboxFixture,
    runtime: *Runtime,
    scenario: Scenario,
    /// Whether a parent's stop or close lets the slot go inside it, right after
    /// the owner stopped the work (`end_test_controls.test_hold_stop`).
    in_stop: bool,
    child_id: []const u8 = "",
    user_work: ?[]u8 = null,
    /// What each stop's and close's answer said, in order.
    answers: std.ArrayList([]const u8) = .empty,

    fn init(self: *AccountCell, scenario: Scenario, hosted_path: bool, in_stop: bool) !void {
        const alloc = std.testing.allocator;
        const hosted = scenario.hosted() or hosted_path;
        self.* = .{
            .alloc = alloc,
            .arena_state = .init(alloc),
            .parent = undefined,
            .hosted_worker = .{},
            .fixture = .{
                .hold = scenario.holdsFirstWork(),
                .steerable = scenario.steerable(),
                // A cancelled turn of `running_unread` stays in its run until the
                // cell lets it go, so a second action meets a turn that is still
                // ending, with its worker attached and the message unread. Left to
                // return at once, it ended within a millisecond of the first
                // action, and whether the second one met the turn, a detached
                // worker or an ended work depended on the timing. Those orders
                // have cells of their own: `returned_kept`, `recorded_kept`, and
                // the same windows with the slot let go inside the stop.
                .linger = scenario == .running_unread,
                .hosted = if (hosted) &self.hosted_worker else null,
                .bind_honors_cancel = hosted,
                .fail_first = scenario == .recorded_kept_failed_first or scenario == .gap_next_failed_first,
            },
            .runtime = undefined,
            .scenario = scenario,
            .in_stop = in_stop,
        };
        errdefer self.arena_state.deinit();
        errdefer self.hosted_worker.deinit(alloc);
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        errdefer self.fixture.deinit();
        self.armHolds();
        errdefer clearAccountHooks();
        // A message to a work that has not taken steering yet waits for its
        // turn, 5 ms at a time, for up to 10 s (`message_waits_start`), which
        // is about half a second a cell. The cells only need it to wait for
        // the next turn, so they shorten the limit.
        start_test_controls.test_wait_limit_ms = 2;
        self.runtime = if (hosted)
            try hostedMailboxRuntime(alloc, &self.fixture, &self.parent)
        else
            try mailboxRuntime(alloc, &self.fixture, &self.parent);
    }

    /// Undone in reverse: every hold is let go, the slot's thread ends with the
    /// runtime, and only then are the hooks cleared.
    fn deinit(self: *AccountCell) void {
        self.releaseHolds();
        self.runtime.deinit();
        clearAccountHooks();
        if (self.user_work) |id| self.alloc.free(id);
        self.answers.deinit(self.alloc);
        self.fixture.deinit();
        self.hosted_worker.deinit(self.alloc);
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn armHolds(self: *AccountCell) void {
        switch (self.scenario) {
            .running_unread => {},
            .returned_kept => if (self.in_stop) EndInStop.arm() else RunHeld.arm(),
            .returned_clean, .returned_failed => RunHeld.arm(),
            .returned_cancelled => {
                RunHeld.arm();
                PublishHeldTwice.arm();
            },
            .recorded_clean, .recorded_kept, .recorded_waiting, .recorded_failed, .two_works_unread => RecordedHeld.arm(),
            .recorded_cancelled => {
                RecordedHeld.arm();
                PublishHeldTwice.arm();
            },
            .gap_idle, .gap_after_failed, .gap_after_cancelled, .next_one, .next_two, .next_one_failed, .next_two_failed, .next_one_cancelled, .next_two_cancelled => PublishHeldTwice.arm(),
            // Armed once the first work has ended, so the hold meets the slot
            // the waiting message starts and not the first one.
            .starting_one, .starting_two => if (self.in_stop) {
                AttachedHold.arm(1);
                AttachInStop.count.reset();
                end_test_controls.test_hold_stop = AttachInStop.inStop;
            },
            .recorded_kept_failed_first => RecordedHeld.arm(),
            .gap_next_failed_first => PublishHeldTwice.arm(),
            .attached_not_begun => AttachedHold.arm(0),
            .next_attached_not_begun => AttachedHold.arm(1),
        }
        if (self.in_stop and self.scenario == .next_one_failed) {
            EndedInStop.count.reset();
            end_test_controls.test_hold_stop = EndedInStop.inStop;
        }
    }

    fn releaseHolds(self: *AccountCell) void {
        // A lingering turn leaves only when released.
        self.fixture.release.set(io_mod.getIo());
        EndInStop.release();
        HeldRecorded.release();
        RunHeld.release();
        RecordedHeld.release();
        PublishHeldTwice.release();
        HeldStart.release();
        AttachedHold.release();
    }

    fn arena(self: *AccountCell) Allocator {
        return self.arena_state.allocator();
    }

    fn childId(self: *AccountCell) ![]const u8 {
        if (self.child_id.len == 0) self.child_id = try reviewerId(self.runtime, self.arena());
        return self.child_id;
    }

    /// Lets everything go and waits until the slot has ended its last work.
    fn finish(self: *AccountCell) !void {
        self.releaseHolds();
        try waitForSlotEnd(self.runtime, try self.childId());
        try waitUntilQuiet(self.runtime);
    }

    fn print(self: *AccountCell, name: []const u8, ledger: AccountLedger, verdict: AccountVerdict) void {
        std.debug.print("\nTABLE {s}: {s}. Messages whose turn never began {d}; accounted by their own work's failed or cancelled report {d}; counted dropped {d}.\n", .{ name, @tagName(verdict), ledger.never_began, ledger.by_report, ledger.counted });
        for (self.answers.items, 0..) |answer, i| std.debug.print("TABLE   answer[{d}]: {s}\n", .{ i, answer });
        self.fixture.mutex.lockUncancelable(io_mod.getIo());
        defer self.fixture.mutex.unlock(io_mod.getIo());
        for (self.fixture.reports.items, 0..) |line, i| std.debug.print("TABLE   report[{d}]: {s}\n", .{ i, line });
        for (self.fixture.began_contents.items) |content| std.debug.print("TABLE   turn began on: {s}\n", .{content});
        for (self.runtime.user_dropped.items) |drop| std.debug.print("TABLE   user note still held: count={d}\n", .{drop.count});
    }
};

fn clearAccountHooks() void {
    fixture_run_hook = null;
    start_test_controls.test_wait_limit_ms = null;
    end_test_controls.test_hold_run = null;
    end_test_controls.test_hold_stop = null;
    publish_test_controls.test_hold = null;
    start_test_controls.test_hold = null;
}

const AccountLedger = struct {
    ran: usize = 0,
    never_began: usize = 0,
    by_report: usize = 0,
    counted: usize = 0,
    count_beside_failed_report: bool = false,
};

const AccountVerdict = enum {
    ok,
    /// R2: a message whose turn never began has no account.
    silent,
    /// R1 or R3: more accounts than messages that never ran.
    over_counted,
    /// R3: a count beside the report of a work that failed.
    count_beside_failed_report,
};

/// The worker route of a subagent waiting on an approval. It records the
/// answer it accepts, as the child's worker would deliver it.
const ApprovalWorker = struct {
    decision: ?types.ToolPermissionDecision = null,
    feedback_buf: [256]u8 = undefined,
    feedback_len: usize = 0,
    released: usize = 0,

    fn cancel(_: *anyopaque) void {}

    fn release(raw: *anyopaque) void {
        const self: *ApprovalWorker = @ptrCast(@alignCast(raw));
        self.released += 1;
    }
};

/// A host whose store holds an open, idle subagent named reviewer, so an
/// approval can be registered against it as its turn would.
const ApprovalFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    parent: child_state.TestParent,
    mailbox: MailboxFixture,
    worker: ApprovalWorker,
    runtime: *Runtime,

    fn init(self: *ApprovalFixture) !void {
        const alloc = std.testing.allocator;
        self.mailbox = .{};
        self.worker = .{};
        self.arena_state = std.heap.ArenaAllocator.init(alloc);
        errdefer self.arena_state.deinit();
        try self.parent.init(alloc);
        errdefer self.parent.deinit();
        var registry = try child_state.Registry.init(alloc, self.parent.parent.id());
        defer registry.deinit(alloc);
        try registry.appendPersistent(alloc, "child-1", "reviewer", "", .{ .id = @constCast("work-1"), .message = @constCast("old task"), .created_at_ms = 1 });
        try registry.finish(alloc, "child-1", "work-1", .completed, null);
        try self.parent.stateStore().save(alloc, registry);
        self.runtime = try mailboxRuntime(alloc, &self.mailbox, &self.parent);
    }

    fn deinit(self: *ApprovalFixture) void {
        self.runtime.deinit();
        self.mailbox.deinit();
        self.parent.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *ApprovalFixture) Allocator {
        return self.arena_state.allocator();
    }
};

/// A stand-in for main's own permission check: it records whether it was
/// given the registered call, then allows, refuses with a reason, or fails.
const FakeApprovalCheck = struct {
    expected_name: []const u8,
    expected_arguments: []const u8,
    verdict: ?[]const u8 = null,
    fail: bool = false,
    saw_call: bool = false,

    fn check(raw: *anyopaque, _: Allocator, call: types.ToolCall) anyerror!?[]const u8 {
        const self: *FakeApprovalCheck = @ptrCast(@alignCast(raw));
        self.saw_call = std.mem.eql(u8, call.name, self.expected_name) and
            std.mem.eql(u8, call.arguments_json, self.expected_arguments);
        if (self.fail) return error.ReviewUnavailable;
        return self.verdict;
    }

    fn hook(self: *FakeApprovalCheck) ApprovalCheck {
        return .{ .context = self, .check_fn = check };
    }
};

/// Posts a note to the owner as child `child_id`'s own message, and traces one
/// the sink lost, naming the kind of note and the error (`R3.8`).
fn postNote(runtime: *Runtime, sink: ReportSink, child_id: []const u8, name: []const u8, text: []const u8, kind: []const u8) void {
    sink.post(runtime, .{ .message = .{ .to = .owner, .agent = name, .child_id = child_id, .text = text } }) catch |err|
        debug_trace.logf("mailbox", "note lost child={s} kind={s} err={s}", .{ child_id, kind, @errorName(err) });
}

/// The sentence both notes to the owner end with: the person's view is where
/// the item is continued, so the parent tells them rather than answering.
const needs_user_tail = "Only the user can continue it from their view, so tell them.";

/// The note that tells a parent its subagent waits for the person, for the
/// fixed `reason` of the kind. It carries no question, field value or URL.
pub fn waitingNoteText(alloc: Allocator, reason: []const u8, resend: bool) ![]u8 {
    if (resend) {
        return alloc.print("fx: my last request failed and waits for a follow-up ({s}). A message from you sends it again.", .{reason});
    }
    return alloc.print("fx: my last request failed and waits for the user ({s}). {s}", .{ reason, needs_user_tail });
}

/// The note for an item that needs the person without a failed request, such
/// as an MCP server's question. `reason` names the kind only.
pub fn needsUserNoteText(alloc: Allocator, reason: []const u8) ![]u8 {
    return alloc.print("fx: I wait for you ({s}). {s}", .{ reason, needs_user_tail });
}

const SingleShotFailAllocator = struct {
    backing: Allocator,
    fail_from: ?usize = null,
    fail_count: usize = 0,
    calls: usize = 0,

    fn allocator(self: *SingleShotFailAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn disarm(self: *SingleShotFailAllocator) void {
        self.fail_from = null;
        self.fail_count = 0;
    }

    fn shouldFail(self: *SingleShotFailAllocator) bool {
        const index = self.calls;
        self.calls += 1;
        const from = self.fail_from orelse return false;
        return index >= from and index < from + self.fail_count;
    }

    const vtable: Allocator.VTable = .{
        .alloc = allocFn,
        .resize = resizeFn,
        .remap = remapFn,
        .free = freeFn,
    };

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.shouldFail()) return null;
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *SingleShotFailAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};
