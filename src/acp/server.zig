const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const build_options = @import("build_options");
const managed_execution = @import("../core/execution/managed_execution.zig");
const acp_runner = @import("../core/cli/acp_runner.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const io_mod = @import("../core/shared/io.zig");
const host_target = @import("../core/hosts/target.zig");
const hooks_host = @import("../core/hooks_host/hooks_host.zig");
const closer = @import("../core/agent/runtime/closer.zig");
const runtime_user_hooks = @import("../core/agent/runtime/user_hooks.zig");
const runtime_lifecycle = @import("../core/agent/runtime/lifecycle.zig");
const sandbox_policy = if (host_target.is_wasm) struct {} else @import("../core/runner/runner.zig");
const runtime_profile = @import("../core/hosts/runtime_profile.zig");

/// Only hosts with `durable_sessions` enabled open an fx v2 session store.
/// Every wasm surface sets `.durable_sessions = false`, so v2 accepted-input
/// records and notices compile out of all wasm builds under that shared rule.
pub const has_v2_session_store = runtime_profile.host.durable_sessions;
const jsonrpc = @import("jsonrpc.zig");
const input_watch = @import("input_watch.zig");
const catalog_update = @import("catalog_update.zig");
const acp_types = @import("types.zig");
const sessions = @import("sessions.zig");
const prompt_handler = @import("prompt.zig");
const prompt_test_controls = @import("prompt_test_controls.zig");
const startup_state = @import("../core/config/startup_state.zig");
const skill_loading = @import("../core/skills/skill_loading.zig");
const settings_catalog = @import("../core/config/settings_catalog.zig");
const setting_change = @import("../core/config/setting_change.zig");
const builtin_skills = @import("../builtins/skills.zig");
const builtin_tools = @import("../builtins/tools.zig");
const credentials = @import("../core/auth/credentials.zig");
const secret = @import("../core/auth/secret.zig");
const auth_runtime = @import("../core/auth/auth_runtime.zig");
const command_auth = if (build_options.libfx) struct {} else @import("../core/auth/command_auth.zig");
const model_provider = @import("../core/config/model_provider.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const gateway_provider = @import("../core/gateway/gateway_provider.zig");
const token_pass = @import("../core/gateway/token_pass.zig");
const token_pass_check = @import("../core/gateway/token_pass_check.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");
const catalog_failure_text = @import("../core/gateway/catalog_failure_text.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const hooks = @import("../core/hooks/hooks.zig");
const mcp_host = @import("../core/mcp_host/host.zig");
const mcp_call_bridge = @import("../core/mcp_host/mcp_call_bridge.zig");
pub const mcp_call_lease = @import("mcp_call_lease.zig");
const mode_registry = @import("../core/modes/mode_registry.zig");
const skill_runtime = @import("../core/skills/skill_runtime.zig");
const session_codec = @import("../core/session/session_codec.zig");
const session_adapter = @import("../core/session/session_adapter.zig");
const session_sink = @import("../core/session/session_sink.zig");
const turn_capture = @import("../core/workspace/turn_capture.zig");
const session_runtime = @import("../core/session/session.zig");
const session_title_generation = @import("../core/session/session_title_generation.zig");
const worker_runtime = @import("../core/agent/worker_runtime.zig");
pub const AgentTurnSettings = worker_runtime.AgentTurnSettings;
const terminal_client_runtime = @import("../core/terminal/client.zig");
const subagent_tool_host = @import("../core/subagent/tool_host.zig");
const subagent_reports = @import("../core/subagent/reports.zig");
const subagent_child_state = @import("../core/subagent/child_state.zig");
const subagent_authority = @import("../core/subagent/authority.zig");
const types = @import("../core/shared/types.zig");
const context_contract = @import("../core/workspace/context_contract.zig");
const workspace_access = @import("../core/workspace/workspace_access.zig");
const web_fetch_runtime = @import("../core/tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("../core/tooling/web_search_runtime.zig");
const elicitation = @import("../core/mcp/elicitation.zig");
const tool_mcp_runtime = @import("../core/tooling/tool_mcp_runtime.zig");
const permissions = @import("../core/permissions/permissions.zig");
const host_tool_runtime = @import("../core/tooling/host_tool_runtime.zig");
const tool_dispatch = @import("../core/tooling/tool_dispatch.zig");
const agent_checkpoint = @import("../core/agent/runtime/checkpoint.zig");
const host_attachments = @import("../core/hosts/host_attachments.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const libfx_steering = @import("libfx_steering.zig");
const journal_events = @import("../core/agent/runtime/journal.zig");
const libfx_journal = @import("libfx_journal.zig");
const tool_call_identities = @import("../core/mcp/tool_call_identities.zig");
const mcp_access_policy = @import("../core/mcp/access_policy.zig");

const Allocator = std.mem.Allocator;
const ErrorCode = jsonrpc.ErrorCode;
const writeJsonStr = jsonrpc.writeJsonStr;
const legacy_url_completion_timeout_ms: i64 = 10 * 60 * 1000;
const libfx_provider_tools = [_]tool_dispatch.Tool{
    host_tool_runtime.providerProjection(builtin_tools.web_search),
};
const libfx_provider_tool_registry = tool_dispatch.Registry{ .tools = &libfx_provider_tools };

const AcpMethod = enum {
    request_cancel,
    initialize,
    session_cancel,
    session_new,
    session_load,
    session_resume,
    session_close,
    session_list,
    session_remove,
    session_prompt,
    session_set_config_option,
    session_set_mode,
    libfx_checkpoint,
    libfx_restore,
    libfx_new,
    libfx_steer,
    libfx_withdraw,
    libfx_handoff,
    libfx_yield,
    libfx_follow_up,
    libfx_snapshot,
    libfx_journal_open,
    libfx_journal_images,
    mcp_message,
    unknown,

    fn parse(method: []const u8) AcpMethod {
        if (std.mem.eql(u8, method, "$/cancel_request")) return .request_cancel;
        if (std.mem.eql(u8, method, "initialize")) return .initialize;
        if (std.mem.eql(u8, method, "session/cancel")) return .session_cancel;
        if (std.mem.eql(u8, method, "session/new")) return .session_new;
        if (std.mem.eql(u8, method, "session/load")) return .session_load;
        if (std.mem.eql(u8, method, "session/resume")) return .session_resume;
        if (std.mem.eql(u8, method, "session/close")) return .session_close;
        if (std.mem.eql(u8, method, "session/list")) return .session_list;
        if (std.mem.eql(u8, method, "session/remove")) return .session_remove;
        if (std.mem.eql(u8, method, "session/prompt")) return .session_prompt;
        if (std.mem.eql(u8, method, "session/set_config_option")) return .session_set_config_option;
        if (std.mem.eql(u8, method, "session/set_mode")) return .session_set_mode;
        if (std.mem.eql(u8, method, "libfx/checkpoint")) return .libfx_checkpoint;
        if (std.mem.eql(u8, method, "libfx/restore")) return .libfx_restore;
        if (std.mem.eql(u8, method, "libfx/new")) return .libfx_new;
        if (std.mem.eql(u8, method, "libfx/steer")) return .libfx_steer;
        if (std.mem.eql(u8, method, "libfx/withdraw")) return .libfx_withdraw;
        if (std.mem.eql(u8, method, "libfx/handoff")) return .libfx_handoff;
        if (std.mem.eql(u8, method, "libfx/yield")) return .libfx_yield;
        if (std.mem.eql(u8, method, "libfx/follow_up")) return .libfx_follow_up;
        if (std.mem.eql(u8, method, "libfx/snapshot")) return .libfx_snapshot;
        if (std.mem.eql(u8, method, "libfx/journal_open")) return .libfx_journal_open;
        if (std.mem.eql(u8, method, "libfx/journal_images")) return .libfx_journal_images;
        if (std.mem.eql(u8, method, "mcp/message")) return .mcp_message;
        return .unknown;
    }

    fn waitsForActivePrompt(self: AcpMethod) bool {
        return switch (self) {
            .initialize,
            .request_cancel,
            .session_cancel,
            .session_set_mode,
            .session_new,
            .session_load,
            .session_resume,
            .session_close,
            .libfx_new,
            .libfx_steer,
            .libfx_withdraw,
            .libfx_handoff,
            .libfx_yield,
            .libfx_follow_up,
            => false,
            .session_list,
            .session_remove,
            .session_prompt,
            .session_set_config_option,
            .libfx_checkpoint,
            .libfx_restore,
            .libfx_snapshot,
            .libfx_journal_open,
            .libfx_journal_images,
            .mcp_message,
            .unknown,
            => true,
        };
    }

    fn isLibfx(self: AcpMethod) bool {
        return switch (self) {
            .libfx_checkpoint, .libfx_restore, .libfx_new, .libfx_steer, .libfx_withdraw, .libfx_handoff, .libfx_yield, .libfx_follow_up, .libfx_snapshot, .libfx_journal_open, .libfx_journal_images => true,
            else => false,
        };
    }
};

const SessionTargetDecision = enum {
    exact,
    missing,
    inactive,
    mismatch,
};

fn decideSessionTarget(active_session_id: ?[]const u8, supplied: ?std.json.Value) SessionTargetDecision {
    const active = active_session_id orelse return .inactive;
    const value = supplied orelse return .missing;
    if (value != .string or value.string.len == 0) return .missing;
    return if (std.mem.eql(u8, active, value.string)) .exact else .mismatch;
}

pub const Config = acp_runner.Config;

pub const OutboundKind = enum {
    permission,
    elicitation,
    host_tool,
    /// MCP over ACP request to a client-served MCP server.
    mcp_message,
    /// libfx journal flush: the host answers once it holds every event.
    journal,
};

pub const OutboundResponse = struct {
    result_json: ?[]u8 = null,
    error_json: ?[]u8 = null,
    cancelled: bool = false,

    pub fn deinit(self: *OutboundResponse, alloc: Allocator) void {
        if (self.result_json) |value| alloc.free(value);
        if (self.error_json) |value| alloc.free(value);
        self.* = undefined;
    }
};

const PendingOutbound = struct {
    kind: OutboundKind,
    response: ?OutboundResponse = null,
    /// A permission request of a command's `fx mcp call`, which its turn's
    /// end takes back (`cancelBridgePermissionRequests`).
    from_bridge: bool = false,
};

const max_pending_outbound = 32;

const PendingLegacyUrl = struct {
    server_name: []u8,
    source_id: []u8,
    acp_id: []u8,
    session_id: []u8,
    tool_call_id: []u8,
    binding: elicitation.Binding,
    accepted: bool = false,
    completed: bool = false,

    fn deinit(self: *PendingLegacyUrl, alloc: Allocator) void {
        alloc.free(self.server_name);
        alloc.free(self.source_id);
        alloc.free(self.acp_id);
        alloc.free(self.session_id);
        alloc.free(self.tool_call_id);
        self.* = undefined;
    }
};

pub const ActiveSessionState = struct {
    observer_hooks: ?@import("libfx_hooks.zig").Config = null,
    session_id: []u8,
    /// Where the session's facts are kept: the native session log, or none
    /// on the wasm host, which keeps `wasm_state`, and for a libfx session,
    /// which keeps `journal`.
    sink: session_sink.SessionSink = .none,
    /// The home of the session store while workspace captures are on, set
    /// as each prompt starts; null when they are off (D98).
    capture_home: ?[]const u8 = null,
    /// The current turn's workspace captures.
    turn_capture: turn_capture.TurnCapture = .{},
    wasm_state: ?session_codec.DurableSessionState = null,
    wasm_revision: ?[]u8 = null,
    session_write_mutex: std.Io.Mutex = .init,
    /// Input plus output tokens of the latest main-model completion, the
    /// context `usage_update` reports; 0 until a completion reports both.
    /// `usize` keeps it atomic on wasm32.
    context_used: std.atomic.Value(usize) = .init(0),
    model: []u8,
    provider: model_provider.ProviderId = .gateway,
    mode: []const u8,
    workspace_root: []const u8,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    credential_refresh_after_ms: ?i64 = null,
    account_id: ?[]const u8 = null,
    agent_step_limit: usize,
    /// The settings this session's turns run with: the server's, with the
    /// session's own speeds, effort, and folder limits. Its lists borrow the
    /// server's, which outlive every session.
    turn_settings: AgentTurnSettings,
    permission_mode: types.PermissionMode,
    permission_rules: types.PermissionRuleSet,
    /// Runtime-only "allow for this session" grants. Never persisted to
    /// profile or project configuration.
    session_grants: []types.PermissionGrant = &.{},
    session_rt: session_runtime.SessionRuntime,
    title_task: ?*session_title_generation.Task = null,
    /// The session's MCP servers; null when it has none.
    mcp_host: ?*mcp_host.Host = null,
    /// Session-scoped client system prompt, appended after fx's instructions.
    /// Owned by the server allocator; empty when the client supplied none.
    client_system_prompt: []u8 = &.{},
    /// MCP identities shown for earlier tool calls, for session/load replay.
    tool_identities: tool_call_identities.Record = .{},
    cancel_flag: std.atomic.Value(bool),
    /// Set with `cancel_flag` only by a cancel that stops the turn: the
    /// client's `session/cancel`, its closed steering, or a host tool it
    /// cancelled. A steer that cuts the reply short sets `cancel_flag` alone,
    /// so the turn's workspace captures, which watch this, keep running (D98).
    /// Cleared as each prompt starts.
    turn_cancel: std.atomic.Value(bool) = .init(false),
    /// Set only by the client's own cancel of the running turn
    /// (`handleUserCancel`), never by the end of input, a close, or a
    /// session switch: the v2 session writes the turn's durable cancel mark
    /// when it is set (D108, `session_adapter.Session.watchCancel`). Cleared
    /// as each prompt starts, before its turn opens.
    cancel_intent: std.atomic.Value(bool) = .init(false),
    /// The host asked the running libfx turn to stop at its next safe point
    /// (`libfx/yield`). Cleared when a prompt starts.
    yield_requested: std.atomic.Value(bool) = .init(false),
    pending_prompt_id: ?jsonrpc.RequestId,
    steering: libfx_steering.Runtime = .{},
    /// Set when the host passed a journal; every state change is sent to it.
    journal: ?libfx_journal.Journal = null,
    /// Images the host staged from its store for the journal it opens next.
    /// Owned by the server allocator; cleared once the journal opens.
    staged_images: session_codec.StagedImages = .{},
    /// What the last open that found images missing needs staged, all told:
    /// an open turn's tool images can take a session past one window and one
    /// prompt, and what a running session held must reopen.
    staging_needed: StagedTotals = .{},

    pub fn retainGrant(self: *ActiveSessionState, alloc: Allocator, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        for (self.session_grants) |*grant| {
            if (!std.mem.eql(u8, grant.tool_name, tool_name) or
                !std.mem.eql(u8, grant.target_path, target_path)) continue;
            permissions.advanceGrantShellEpoch(grant, shell_epoch);
            return;
        }

        const name_copy = try alloc.dupe(u8, tool_name);
        errdefer alloc.free(name_copy);
        const target_copy = try alloc.dupe(u8, target_path);
        errdefer alloc.free(target_copy);
        const next = try alloc.alloc(types.PermissionGrant, self.session_grants.len + 1);
        errdefer alloc.free(next);
        if (self.session_grants.len > 0) {
            @memmove(next[0..self.session_grants.len], self.session_grants);
            alloc.free(self.session_grants);
        }
        next[next.len - 1] = .{ .tool_name = name_copy, .target_path = target_copy, .shell_epoch = shell_epoch };
        self.session_grants = next;
    }
};

const ActivePrompt = struct {
    state: *ServerState,
    alloc: Allocator,
    msg: jsonrpc.Message,
    /// Mode and permission policy captured when the prompt was dispatched.
    /// Mid-turn mode changes apply to the next prompt, never the running one.
    mode: []const u8,
    permission_mode: types.PermissionMode,
    accepts_steering: bool = true,
    v2_input_id: ?u64 = null,
    /// The usage of every turn the prompt ran, its own and each report turn
    /// after it. The response reports it. Written by the prompt's own thread.
    usage: types.Usage = .{},
    thread: if (host_target.is_wasm) void else std.Thread = if (host_target.is_wasm) {} else undefined,
    reapable: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;

/// A startup note from config, such as a refused `FX_GATEWAY_BASE_URL`, owned by `ServerState` until a session shows it.
pub const StartupNote = struct {
    text: []u8,
    warning: bool,
};

pub const ServerState = struct {
    configured_providers: @import("../core/config/configured_provider.zig").Registry = .{},
    alloc: Allocator,
    cfg: Config,
    writer: jsonrpc.Writer,
    /// The client's input while `runWithTransport` reads it, and the request
    /// it handles, so a wait on the reader's thread can watch the input
    /// (`inputWatch`).
    input_reader: ?*jsonrpc.Reader = null,
    handled_request: ?*const jsonrpc.Message = null,
    initialized: bool = false,
    /// The startup notes, owned here, until the first session shows them.
    startup_notes: std.ArrayList(StartupNote) = .empty,
    /// The notices the subagent host gave while its session opened, such as
    /// of a subagent it left out, owned here until the open sends them
    /// after the history it replays (`prompt.sendHeldStoreNotices`).
    store_notices: std.ArrayList([]u8) = .empty,
    /// Selects fx's terminal or embedded base prompt for this connection.
    terminal_ui: bool = true,
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    /// The client applies `config_option_update` (`clientCapabilities._meta.fx.configOptionUpdates`),
    /// so setup replies answer before the model catalog and its options follow
    /// in an update (`catalog_update`). Without it, they wait for the catalog.
    client_config_option_updates: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    api_key: []u8 = &.{},
    credential_source: ?types.CredentialSource = null,
    gateway_source_preference: ?types.CredentialSource = null,
    credential_refresh_after_ms: ?i64 = null,
    account_id: ?[]u8 = null,
    gateway_team: ?[]u8 = null,
    selected_model: []u8 = &.{},
    provider: model_provider.ProviderId = .gateway,
    configured_model: []u8 = &.{},
    process_model_override: bool = false,
    /// Whether the credential's team has Token Pass: the check that asks.
    token_pass_run: ?token_pass_check.Check = null,
    /// The profile's speeds, kept while nothing chose the model, so new
    /// sessions follow the team's start model (`token_pass.startModel`), and
    /// the answer that start model was last set for.
    token_pass_start: ?struct { fast_mode: bool, ultrafast_mode: bool, has_pass: bool = false } = null,
    process_provider_override: bool = false,
    permission_mode: types.PermissionMode = .ask,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize = 0,
    context_limits: config_runtime.context_limits.Values = .{},
    /// The built-in tools offered through toolbox, fixed for the server.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    /// The turn settings startup resolved, owning its lists; each new
    /// session starts from a copy.
    turn_settings: AgentTurnSettings = .{},
    configured_ultrafast_mode: bool = false,
    process_ultrafast_override: ?bool = null,
    context_enabled: bool = true,
    session_titles: bool = true,
    cache_warming: bool = true,
    /// `experimental.workspace_capture`, from startup.
    workspace_capture: bool = false,
    /// The sandbox policy, loaded when `experimental.sandbox_execution` is on.
    /// Host only: the WASM core runs no sandbox.
    sandbox_policy: if (host_target.is_wasm) void else ?*sandbox_policy.Policy = if (host_target.is_wasm) {} else null,
    active_session: ?ActiveSessionState = null,
    active_prompt: ?*ActivePrompt = null,
    /// `fx acp`'s own process, which ends when its input ends. False inside
    /// libfx, whose process is the host's.
    owns_process: bool = false,
    subagent_authority_mutex: std.Io.Mutex = .init,
    skills: skill_runtime.Runtime = .{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    worker: worker_runtime.WorkerRuntime = .{},
    /// What each report queued in `worker` answers, oldest first, so the
    /// prompt can show it on the subagent call that sent the work (decision
    /// 26). Guarded by `report_mutex`, which also covers posting the report,
    /// so both stay in the same order.
    report_calls: std.ArrayList(ReportCall) = .empty,
    report_mutex: std.Io.Mutex = .init,
    terminal_client: terminal_client_runtime.Runtime = .{},
    managed_executions: managed_execution.Runtime = managed_execution.Runtime.init(std.heap.c_allocator),
    /// A v2 session's children (D22), borrowed by `subagent_host`.
    subagent_v2_children: ?*subagent_child_state.V2Children = null,
    subagent_host: ?*subagent_tool_host.Runtime = null,
    /// Open for the whole connection on native hosts; the wasm host keeps
    /// its sessions in the JS host's snapshot store (D63).
    sessions_v2: ?session_adapter.Store = null,
    /// The v1 roots of the paged `session/list` in progress, owned by `sessions.zig`.
    session_listing: ?sessions.SessionListing = null,
    capability_resolver: gateway_provider.CapabilityResolver = .{},
    /// The setup reply that waits for the catalog's load, owned here.
    catalog_follow_up: ?catalog_update.FollowUp = null,
    /// Wakes the reader when a catalog load ends; closed after the resolver.
    catalog_wake: catalog_update.Wake = .{},
    terminate_connection: bool = false,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{}),
    lifecycle_runtime: hooks.Runtime = hooks.Runtime.init(std.heap.c_allocator),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    /// The user's hooks runtime for this connection, or null when hooks are off or on Wasm.
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    /// Set when the connection ends, so the sessions it closes report the reason exit.
    ending: bool = false,
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},
    outbound_mutex: std.Io.Mutex = .init,
    outbound_cond: std.Io.Condition = .init,
    outbound_closed: bool = false,
    next_outbound_request_id: u64 = 1,
    pending_outbound: std.AutoHashMapUnmanaged(u64, PendingOutbound) = .empty,
    legacy_url_mutex: std.Io.Mutex = .init,
    pending_legacy_urls: std.ArrayList(PendingLegacyUrl) = .empty,
    /// The open session's agent for its commands' `fx mcp call`, and the
    /// prompter its running prompt turn lends them.
    mcp_call_lease: mcp_call_lease.TurnLease = .{},

    /// The hooks runtime this connection owns, or null (also on Wasm, which runs none).
    pub fn hooksRuntime(self: *ServerState) ?*runtime_lifecycle.UserHooksRuntime {
        if (comptime host_target.is_wasm) {
            return null;
        } else {
            return if (self.user_hooks) |*rt| rt else null;
        }
    }

    /// Frees the startup notes that no session has shown yet.
    pub fn clearStartupNotes(self: *ServerState) void {
        for (self.startup_notes.items) |note| self.alloc.free(note.text);
        self.startup_notes.clearAndFree(self.alloc);
    }

    /// Frees the store notices that no open has sent yet.
    pub fn clearStoreNotices(self: *ServerState) void {
        for (self.store_notices.items) |text| self.alloc.free(text);
        self.store_notices.clearAndFree(self.alloc);
    }

    pub fn deinit(self: *ServerState) void {
        self.ending = true;
        self.clearStartupNotes();
        self.clearStoreNotices();
        // Terminals end with this process. Ending them first also releases
        // an active prompt waiting on one.
        if (self.cfg.allowsNativeTools()) self.terminal_client.closeOwnedTerminals();
        reapActivePrompt(self, true);
        // After the prompt's thread, which can wait on the check.
        if (self.token_pass_run) |*check| check.finish(self.alloc, "shutdown");
        // A subagent inside a command uses `managed_executions` until it stops. Ended first, the runtime
        // leaves that subagent waiting for ever on the ended runtime's mutex while `closeActiveSession` waits
        // for it, or fails the assert that no operation is in flight. So the subagents stop first, as in
        // `fx ask`. A prompt that is still running, or a `session/cancel` that left one at work, can leave a
        // subagent inside a command here.
        disableSubagentHost(self);
        if (self.cfg.allowsNativeTools()) {
            self.managed_executions.deinit();
            self.terminal_client.deinit();
        }
        closeActiveSession(self) catch |err| {
            debug_trace.logf(
                "session",
                "failed to flush ACP session usage during shutdown err={s}",
                .{@errorName(err)},
            );
        };
        // A host `session/load` replaced may still be stopping its servers;
        // they end before this process does.
        if (comptime !host_target.is_wasm) if (self.cfg.allowsAcpMcp()) mcp_host.waitRetired();
        if (comptime !build_options.libfx) command_auth.shutdown();
        // Retention's maintenance, if one runs, ends with the server.
        if (comptime turn_capture.supported) turn_capture.finishMaintenance();
        // The prompts, subagents, and worker that could place a command have ended.
        if (comptime !host_target.is_wasm) {
            if (self.sandbox_policy) |loaded| loaded.destroy();
            self.sandbox_policy = null;
        }
        if (self.sessions_v2) |*store| store.deinit(self.alloc);
        if (self.session_listing) |*listing| listing.deinit(self.alloc);
        self.workspace_access.deinit(self.alloc);
        if (self.workspace_root.len > 0) self.alloc.free(self.workspace_root);
        if (self.api_key.len > 0) secret.zeroAndFree(self.alloc, self.api_key);
        if (self.gateway_team) |team| self.alloc.free(team);
        if (self.account_id) |account_id| self.alloc.free(account_id);
        if (self.selected_model.len > 0) self.alloc.free(self.selected_model);
        if (self.configured_model.len > 0) self.alloc.free(self.configured_model);
        self.turn_settings.deinit(self.alloc);
        self.permission_rules.deinit(self.alloc);
        if (!self.cfg.minimalKernel()) self.skills.deinit(self.alloc);
        self.context_snapshot.deinit(self.alloc);
        self.worker.deinit(std.heap.c_allocator);
        for (self.report_calls.items) |*call| call.deinit(std.heap.c_allocator);
        self.report_calls.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.lifecycle_runtime.deinit();
        if (comptime !host_target.is_wasm) {
            if (self.user_hooks) |*rt| rt.deinit();
        }
        self.host_tools.deinit();
        if (self.host_instructions.len > 0) self.alloc.free(self.host_instructions);
        self.capability_resolver.deinit(self.alloc);
        // The resolver joined every load that writes to it.
        self.catalog_wake.close();
        catalog_update.clear(self);
        var pending = self.pending_outbound.valueIterator();
        while (pending.next()) |entry| {
            if (entry.response) |*response| response.deinit(self.alloc);
        }
        self.pending_outbound.deinit(self.alloc);
        clearPendingLegacyUrls(self);
        self.pending_legacy_urls.deinit(self.alloc);
        self.configured_providers.deinit(self.alloc);
    }
};

fn credentialMatchesProvider(
    source: ?types.CredentialSource,
    provider: model_provider.ProviderId,
) bool {
    return model_provider.authorizesCredential(provider, source);
}

pub fn missingCredentialMessage(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => credentials.missing_credential_message,
        .codex => credentials.missing_chatgpt_credential_message,
        .grok => credentials.missing_grok_credential_message,
        .google => credentials.missing_google_credential_message,
        .configured => "Configured provider authentication is unavailable",
    };
}

fn credentialReadyAt(
    source: ?types.CredentialSource,
    token: []const u8,
    refresh_after_ms: ?i64,
    now_ms: i64,
) bool {
    if (source == null or (token.len == 0 and source != .configured)) return false;
    if (credentials.sourceRefreshable(source.?) and
        refresh_after_ms != null and refresh_after_ms.? <= now_ms)
    {
        return false;
    }
    return true;
}

/// Transfers credential storage after the caller has stopped its prior borrowers.
/// Makes `credential` the server's and the active session's. It frees the
/// credential it replaces, which a subagent's turn reads from its own copy
/// (`ModelRoute`); call it with `subagent_authority_mutex` held.
pub fn adoptServerCredential(state: *ServerState, credential: *credentials.Credential) void {
    const previous_key = state.api_key;
    const previous_team = state.gateway_team;
    const previous_account = state.account_id;
    if (state.active_session) |*active| active.api_key = &.{};

    state.api_key = credential.token;
    credential.token = &.{};
    state.credential_source = credential.source;
    state.credential_refresh_after_ms = credential.refresh_after_ms;
    state.account_id = credential.account_id;
    credential.account_id = null;
    state.gateway_team = if (credential.team_id) |team| team else credential.team_slug;
    if (credential.team_id != null) {
        credential.team_id = null;
        if (credential.team_slug) |slug| state.alloc.free(slug);
        credential.team_slug = null;
    } else {
        credential.team_slug = null;
    }
    if (state.active_session) |*active| {
        active.api_key = state.api_key;
        active.credential_source = state.credential_source;
        active.credential_refresh_after_ms = state.credential_refresh_after_ms;
        active.account_id = state.account_id;
    }
    // The web search runtime borrows the key and the team, so it points at the new ones first.
    pointWebSearchAtSession(state);
    if (previous_key.len > 0) secret.zeroAndFree(state.alloc, previous_key);
    if (previous_team) |team| state.alloc.free(team);
    if (previous_account) |account_id| state.alloc.free(account_id);
}

/// Points the web search runtime at the active session's credential and
/// worker model again. The runtime borrows them, and a switch of the model or
/// of the credential frees what it borrowed. Call with
/// `subagent_authority_mutex` held.
fn pointWebSearchAtSession(state: *ServerState) void {
    const session = if (state.active_session) |*active| active else return;
    state.web_search_runtime.configure(.{
        .api_key = session.api_key,
        .credential_source = session.credential_source,
        .gateway_team = state.gateway_team,
        .worker_model = session.model,
        .gateway_retry_count = state.cfg.gateway_retry_count,
        .gateway_chat_url = state.cfg.gateway_chat_url,
    });
}

/// Ensures the process and active ACP session use a credential authorized for
/// the final model route. Returns false when that route has no credential.
pub fn selectCredentialForProvider(
    state: *ServerState,
    provider: model_provider.ProviderId,
) !bool {
    if (state.cfg.auth_mode == .host_managed) {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        state.credential_source = .host_managed;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
        if (state.active_session) |*active| {
            active.credential_source = .host_managed;
            active.credential_refresh_after_ms = null;
            active.api_key = &.{};
            active.account_id = null;
        }
        return true;
    }
    var prepared = prepareCredentialForProvider(state, provider) catch |err| {
        if (err == error.ProviderCredentialUnavailable) return false;
        return err;
    };
    defer if (prepared) |*credential| credential.deinit(state.alloc);
    if (prepared) |*credential| {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        adoptServerCredential(state, credential);
    }
    return true;
}

/// True when requests on the provider's route carry no credential from this
/// server because the host authorizes them at its fetch edge.
fn hostManagesRoute(cfg: Config, provider: model_provider.ProviderId) bool {
    return model_provider.hostManagesRoute(provider, hostManagesProviderRoutes(cfg));
}

/// True for a libfx host that adds provider credentials at its fetch edge.
pub fn hostManagesProviderRoutes(cfg: Config) bool {
    return cfg.provider_auth_mode == .host_managed;
}

/// A tokenless credential that marks a route as authorized by the host.
fn hostManagedCredential() credentials.Credential {
    return .{ .token = &.{}, .source = .host_managed };
}

/// Stages authorization without changing any in-flight credential storage.
/// The caller owns a non-null credential; null retains the current authorization.
pub fn prepareCredentialForProvider(state: *ServerState, provider: model_provider.ProviderId) !?credentials.Credential {
    if (state.cfg.auth_mode == .host_managed) return null;
    if (hostManagesRoute(state.cfg, provider)) return hostManagedCredential();
    const now_ms = io_mod.milliTimestamp();
    {
        // The credential in use is read under the lock a subagent's refresh publishes under.
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        // Through a pointer: a copy would read the session's cancel flags,
        // which the reader stores without this lock on `session/cancel`.
        if (state.active_session) |*active| {
            if (provider != .configured and credentialMatchesProvider(active.credential_source, provider) and
                credentialReadyAt(
                    active.credential_source,
                    active.api_key,
                    active.credential_refresh_after_ms,
                    now_ms,
                )) return null;
        }
        if (provider != .configured and credentialMatchesProvider(state.credential_source, provider) and
            credentialReadyAt(
                state.credential_source,
                state.api_key,
                state.credential_refresh_after_ms,
                now_ms,
            )) return null;
    }

    return if (provider == .gateway and state.cfg.credential_override != null)
        credentials.Credential{
            .token = try state.alloc.dupe(u8, state.cfg.credential_override.?),
            .source = .ai_gateway_api_key,
        }
    else blk: {
        break :blk (try auth_runtime.prepareCredential(
            state.alloc,
            state.cfg.gateway_provider.oauth_transport,
            state.cfg.secret_store,
            provider,
            if (provider == .gateway)
                state.gateway_source_preference
            else if (model_provider.authorizesCredential(provider, state.credential_source))
                state.credential_source
            else
                null,
        )) orelse return error.ProviderCredentialUnavailable;
    };
}

pub fn streamProviderFor(
    state: *const ServerState,
    provider: model_provider.ProviderId,
) @import("../core/agent/stream_provider.zig").Provider {
    return state.cfg.provider_set.select(provider).agent_stream_or_unavailable();
}

pub fn catalogProviderFor(
    state: *const ServerState,
    provider: model_provider.ProviderId,
) ?@import("../core/gateway/model_catalog.zig").Provider {
    return state.cfg.provider_set.select(provider).model_catalog;
}

pub fn refreshModelCredential(
    raw: *anyopaque,
    alloc: Allocator,
    source: types.CredentialSource,
    mode: auth_runtime.CredentialRefreshMode,
    expected_account_id: ?[]const u8,
    rejected_token: ?[]const u8,
) !?[]u8 {
    const state: *ServerState = @ptrCast(@alignCast(raw));
    if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
        debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
        return null;
    }
    var refreshed = (try auth_runtime.refreshCredentialForAccount(
        state.cfg.gateway_provider.oauth_transport,
        state.alloc,
        source,
        mode,
        expected_account_id,
        rejected_token,
    )) orelse return null;
    defer refreshed.deinit(state.alloc);

    const worker_token = try alloc.dupe(u8, refreshed.token);
    errdefer secret.zeroAndFree(alloc, worker_token);
    try publishRefreshedCredential(
        state,
        &refreshed,
        expected_account_id,
        source == .fx_login,
    );
    return worker_token;
}

fn publishRefreshedCredential(
    state: *ServerState,
    refreshed: *credentials.Credential,
    expected_account_id: ?[]const u8,
    check_team: bool,
) !void {
    // A subagent's turn refreshes from its own thread, and the server's credential, team and
    // account are what a switch of the provider replaces, so the checks, the reads of the team
    // included, and the adoption are one step under the lock.
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    if (state.credential_source != refreshed.source) {
        debug_trace.logf("auth", "ACP credential publication rejected stage=state_source", .{});
        return error.CredentialAuthorityChanged;
    }
    if (expected_account_id) |expected| {
        const refreshed_account = refreshed.accountId() orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        const state_account = state.account_id orelse {
            debug_trace.logf("auth", "ACP credential publication rejected stage=state_account_missing", .{});
            return error.ChatGptAccountChanged;
        };
        if (!std.mem.eql(u8, expected, refreshed_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=refreshed_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
        if (!std.mem.eql(u8, expected, state_account)) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=state_account_changed", .{});
            return error.ChatGptAccountChanged;
        }
    }
    if (check_team) {
        const refreshed_team = refreshed.gatewayTeam() orelse return error.CredentialAuthorityChanged;
        const state_team = state.gateway_team orelse return error.CredentialAuthorityChanged;
        if (!std.mem.eql(u8, state_team, refreshed_team)) return error.CredentialAuthorityChanged;
    }
    if (state.active_session) |active| {
        if (active.credential_source != refreshed.source) {
            debug_trace.logf("auth", "ACP credential publication rejected stage=active_source", .{});
            return error.CredentialAuthorityChanged;
        }
        if (expected_account_id) |expected| {
            const active_account = active.account_id orelse {
                debug_trace.logf("auth", "ACP credential publication rejected stage=active_account_missing", .{});
                return error.ChatGptAccountChanged;
            };
            if (!std.mem.eql(u8, expected, active_account)) {
                debug_trace.logf("auth", "ACP credential publication rejected stage=active_account_changed", .{});
                return error.ChatGptAccountChanged;
            }
        }
    }
    adoptServerCredential(state, refreshed);
}

/// The native session store; null when it could not open (no `HOME`). The
/// wasm host keeps sessions in the JS host's snapshot store instead.
pub fn sessionsStore(state: *ServerState) ?*session_adapter.Store {
    return if (state.sessions_v2) |*store| store else null;
}

pub fn releaseActiveSession(state: *ServerState) !void {
    clearPendingLegacyUrls(state);
    if (state.active_session == null) return;
    disableSubagentHost(state);
    destroyActiveSession(state);
}

fn closeActiveSession(state: *ServerState) !void {
    if (state.active_session == null) return;
    disableSubagentHost(state);
    destroyActiveSession(state);
}

/// The client leaves the active session for another, or closes it: its
/// subagents stop as cancelled and owe no report, and nothing they posted for
/// it stays for the session that follows (D41, D97; the app does the same in
/// `stopSet`). The tree closes first, so no work the stop ends owes a report,
/// and the host is joined before the queue is dropped, so nothing posts after
/// it. A quit leaves reports owed and loses no queue it could keep, so it calls
/// neither this nor `stopSubagentsForReopen`. A reload of the same session
/// under the same `cwd` keeps what the session holds and opens nothing again,
/// so it calls neither either. Call this before `releaseActiveSession` or
/// `closeActiveSession`.
pub fn stopSubagentsForSwitch(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    if (state.cfg.allowsNativeTools()) if (state.subagent_host) |host| host.closeTree();
    disableSubagentHost(state);
    dropQueuedMail(state, active.session_id, .all, "session_switch");
}

/// The client loads the active session again under another `cwd`: the session
/// is released and opened again from its log. It is the same session, so its
/// subagents stop as a quit stops them, and what they owe stays owed. The
/// open log hands each owed report out once, as a restart's does, so the
/// reports the host queued, before the load or while it stopped, are dropped
/// once the host is joined, and each runs once. A message or notice a child
/// sent is in no log, so it stays queued, in its order, and runs as a turn of
/// the reopened session. Call this before `releaseActiveSession`.
pub fn stopSubagentsForReopen(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    disableSubagentHost(state);
    dropQueuedMail(state, active.session_id, .owed_reports, "session_reload");
}

/// What a drop takes of the mail `postAcpReport` queued.
const DropScope = enum {
    /// Every item: the session goes, and its mail with it.
    all,
    /// The reports the session's log still owes, those with a work id. A
    /// message or notice, and a report with no work id, is in no log.
    owed_reports,

    fn takes(scope: DropScope, call: ?*const ReportCall) bool {
        return switch (scope) {
            .all => true,
            .owed_reports => if (call) |value| value.outcome != null and value.work_id.len > 0 else false,
        };
    }
};

/// Drops the mail `postAcpReport` queued for `session_id` that no prompt took
/// and `scope` names, and names each item in the trace with `reason`. A
/// report that was owed stays owed in the session's log, which posts it again
/// when the session opens. A message a child sent is in no log of the parent,
/// so a drop of it leaves only the child's own log and the trace line.
fn dropQueuedMail(state: *ServerState, session_id: []const u8, scope: DropScope, reason: []const u8) void {
    const alloc = std.heap.c_allocator;
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    const Drop = struct {
        state: *ServerState,
        session_id: []const u8,
        scope: DropScope,
        reason: []const u8,

        fn decide(self: *@This(), place: usize, queued: *const worker_runtime.QueuedPrompt) bool {
            const call: ?*const ReportCall = if (place < self.state.report_calls.items.len) &self.state.report_calls.items[place] else null;
            if (!self.scope.takes(call)) return false;
            debug_trace.logf("acp", "event=subagent_mail_dropped session={s} kind={s} child={s} work={s} reason={s}", .{
                self.session_id,
                @tagName(queued.mail),
                if (call) |value| value.child_id else "",
                if (call) |value| value.work_id else "",
                self.reason,
            });
            return true;
        }
    };
    var drop: Drop = .{ .state = state, .session_id = session_id, .scope = scope, .reason = reason };
    _ = state.worker.discardQueuedWhere(alloc, &drop, Drop.decide);
    // The calls of the mail that stays keep their places, one for one.
    var kept: usize = 0;
    for (state.report_calls.items) |*call| {
        if (scope.takes(call)) {
            call.deinit(alloc);
        } else {
            state.report_calls.items[kept] = call.*;
            kept += 1;
        }
    }
    state.report_calls.shrinkRetainingCapacity(kept);
}

/// Loads the process's sandbox policy once. A second `initialize` keeps the policy the first one loaded:
/// active sessions hold its pointer, and loading again would leave the first policy unreleased.
fn loadSandboxPolicyOnce(state: *ServerState) void {
    if (comptime host_target.is_wasm) return;
    if (state.sandbox_policy != null) return;
    state.sandbox_policy = sandbox_policy.loadForProcess(state.alloc);
}

fn destroyActiveSession(state: *ServerState) void {
    if (state.active_session == null) return;
    // Before anything of the session goes: a command's call may still use it.
    endMcpCallAgent(state);
    const active = if (state.active_session) |*session| session else return;
    // Every ACP session end comes here, including a session that a new one replaces. The user's
    // SessionEnd hooks see it while its id is still alive.
    if (comptime !host_target.is_wasm) {
        if (state.hooksRuntime()) |rt| rt.endSession(active.session_id, if (state.ending) "exit" else "other");
    }
    if (active.title_task) |task| {
        debug_trace.logf("session", "event=title_generation_dropped reason=session_release", .{});
        task.destroy();
    }
    state.alloc.free(active.session_id);
    state.alloc.free(active.model);
    if (active.client_system_prompt.len > 0) state.alloc.free(active.client_system_prompt);
    active.tool_identities.deinit(state.alloc);
    active.steering.deinit(state.alloc);
    if (active.journal) |*journal| journal.deinit(state.alloc);
    active.staged_images.deinit(state.alloc);
    types.freePermissionGrantSlice(state.alloc, active.session_grants);
    if (comptime !host_target.is_wasm) {
        if (state.cfg.allowsAcpMcp()) if (active.mcp_host) |h| h.destroy();
        if (state.sandbox_policy) |policy| policy.remote.forgetSession(active.session_id);
    }
    active.session_rt.deinit(state.alloc);
    // Before the session closes: a start capture still running uses it.
    active.turn_capture.deinit();
    if (comptime has_v2_session_store) active.sink.close();
    if (active.wasm_state) |*wasm_state| wasm_state.deinit(state.alloc);
    if (active.wasm_revision) |revision| state.alloc.free(revision);
    state.active_session = null;
}

pub fn enableSubagentHost(state: *ServerState) void {
    if (!state.cfg.allowsNativeTools()) return;
    disableSubagentHost(state);
    const active = if (state.active_session) |*session| session else return;
    const log = active.sink.childLog() orelse return;
    enableSubagentHostV2(state, active, log);
}

/// Subagents on v2 keep their state in the session's log (D22). A host that
/// cannot start leaves them off and says why, as on v1.
fn enableSubagentHostV2(state: *ServerState, active: *ActiveSessionState, log: *session_adapter.Session) void {
    const children = state.alloc.create(subagent_child_state.V2Children) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        return;
    };
    children.* = subagent_child_state.V2Children.init(state.alloc, log, active.workspace_root);
    state.subagent_host = subagent_tool_host.Runtime.create(
        state.alloc,
        children,
        .{ .context = state, .resolve_fn = resolveSubagentAuthority },
        .{ .context = state, .run_fn = prompt_handler.runSubagentChild },
    ) catch |err| {
        debug_trace.logf("acp", "subagent host unavailable session={s} err={s}", .{ active.session_id, @errorName(err) });
        children.deinit();
        state.alloc.destroy(children);
        return;
    };
    // A child whose profile lists a tool kept behind toolbox keeps toolbox.
    state.subagent_host.?.authority_resolver.toolbox_behind = &state.toolbox_behind;
    state.subagent_host.?.report_sink = .{ .context = state, .post_fn = postAcpReport };
    state.subagent_v2_children = children;
    // What a restart left owed reaches the session as its next turns. The
    // notice of a subagent the host left out is held until the open sends
    // it after the history it replays (`prompt.sendHeldStoreNotices`).
    state.clearStoreNotices();
    const kept = log.store.notice;
    if (kept == null) log.store.notice = .{ .context = state, .emit = holdStoreNotice };
    defer log.store.notice = kept;
    state.subagent_host.?.resumeReports(log);
}

/// Keeps a store notice in `ServerState.store_notices` until the open sends
/// it. One that can't be kept is dropped, with a trace.
fn holdStoreNotice(context: ?*anyopaque, text: []const u8) void {
    const state: *ServerState = @ptrCast(@alignCast(context.?));
    const copy = state.alloc.dupe(u8, text) catch {
        debug_trace.logf("acp", "dropped a store notice: bytes={d} reason=out_of_memory", .{text.len});
        return;
    };
    state.store_notices.append(state.alloc, copy) catch {
        state.alloc.free(copy);
        debug_trace.logf("acp", "dropped a store notice: bytes={d} reason=out_of_memory", .{text.len});
    };
}

/// The host's report sink: queues the report or message for the prompt,
/// which runs it as the session's next turn once its own turn ends.
fn postAcpReport(
    raw: ?*anyopaque,
    _: *subagent_tool_host.Runtime,
    delivery: subagent_tool_host.Delivery,
) subagent_tool_host.PostReportError!void {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    const alloc = std.heap.c_allocator;
    const text = switch (delivery) {
        .report => |report| try subagent_reports.message(alloc, report, state.turn_settings.max_tool_result_bytes),
        .message => |message| try subagent_reports.messageText(alloc, message.agent, message.child_id, message.text, state.turn_settings.max_tool_result_bytes, null, message.user_typed),
    };
    var owns_text = true;
    defer if (owns_text) alloc.free(text);
    var call = try ReportCall.init(alloc, delivery);
    var owns_call = true;
    defer if (owns_call) call.deinit(alloc);
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    try state.report_calls.append(alloc, call);
    owns_call = false;
    state.worker.postMail(alloc, .{
        .prompt = text,
        .images = &.{},
        .model = &.{},
        .api_key = &.{},
        .permission_mode = .ask,
        .history = &.{},
        .grants = &.{},
        .author = .child,
        .mail = if (delivery == .report) .report else .message,
    }) catch |err| {
        var dropped = state.report_calls.pop().?;
        dropped.deinit(alloc);
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.QueueFull => error.QueueFull,
            else => error.AgentGone,
        };
    };
    owns_text = false;
}

/// What a queued report answers. All strings are owned (`std.heap.c_allocator`).
pub const ReportCall = struct {
    /// The subagent call that sent the work; empty for a message a child sent.
    call_id: []u8,
    child_id: []u8,
    work_id: []u8,
    /// How the work ended; null for a message.
    outcome: ?subagent_child_state.Outcome,

    fn init(alloc: Allocator, delivery: subagent_tool_host.Delivery) !ReportCall {
        const call_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.call_id,
            .message => "",
        });
        errdefer alloc.free(call_id);
        const child_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.child_id,
            .message => |message| message.child_id,
        });
        errdefer alloc.free(child_id);
        const work_id = try alloc.dupe(u8, switch (delivery) {
            .report => |report| report.work_id,
            .message => "",
        });
        return .{ .call_id = call_id, .child_id = child_id, .work_id = work_id, .outcome = switch (delivery) {
            .report => |report| report.outcome,
            .message => null,
        } };
    }

    pub fn deinit(self: *ReportCall, alloc: Allocator) void {
        alloc.free(self.call_id);
        alloc.free(self.child_id);
        alloc.free(self.work_id);
    }
};

/// What the oldest queued report answers, owned by the caller. Null when
/// the queue holds none.
pub fn takeReportCall(state: *ServerState) ?ReportCall {
    state.report_mutex.lockUncancelable(io_mod.getIo());
    defer state.report_mutex.unlock(io_mod.getIo());
    if (state.report_calls.items.len == 0) return null;
    return state.report_calls.orderedRemove(0);
}

fn resolveSubagentAuthority(
    raw: ?*anyopaque,
    alloc: Allocator,
    root_id: []const u8,
) subagent_authority.HostResolveError!subagent_authority.HostAuthority {
    const state: *ServerState = @ptrCast(@alignCast(raw.?));
    const active = if (state.active_session) |*value| value else return error.HostAuthorityUnavailable;
    if (!std.mem.eql(u8, active.session_id, root_id)) {
        return error.HostAuthorityUnavailable;
    }
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    defer state.subagent_authority_mutex.unlock(io_mod.getIo());
    const host = if (state.cfg.allowsAcpMcp()) active.mcp_host else null;
    const integrations = if (host) |h|
        h.catalog.snapshotToolNames(alloc)
    else
        alloc.alloc([]u8, 0);
    const owned_integrations = integrations catch return error.OutOfMemory;
    defer {
        for (owned_integrations) |name| alloc.free(name);
        alloc.free(owned_integrations);
    }
    var mcp_view: ?mcp_access_policy.View = if (host) |h|
        try h.catalog.snapshotAccessView(alloc, root_id, root_id)
    else
        null;
    defer if (mcp_view) |*view| view.deinit(alloc);
    var permission_state = active.session_rt.snapshotPermissionState(alloc) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.HostAuthorityUnavailable,
    };
    defer permission_state.deinit(alloc);
    return subagent_tool_host.captureHostAuthorityWithMcpView(
        alloc,
        .{
            .tool_set = builtin_tools.advertisement_set,
            .mode = .{
                .active = .{
                    .registry = state.cfg.mode_registry,
                    .id = active.mode,
                },
            },
        },
        owned_integrations,
        active.permission_rules,
        active.session_grants,
        permission_state,
        if (mcp_view) |*view| view else null,
    );
}

/// Joins the child threads before the session they append to can close
/// (`tests/tla/session_manager/Wiring.tla` ParentOutlivesChildren).
pub fn disableSubagentHost(state: *ServerState) void {
    // The host is never created when native tools are off, so nothing is left to free.
    if (!state.cfg.allowsNativeTools()) return;
    if (state.subagent_host) |host| {
        host.deinit();
        state.subagent_host = null;
    }
    if (state.subagent_v2_children) |children| {
        children.deinit();
        state.alloc.destroy(children);
        state.subagent_v2_children = null;
    }
}

/// `fx acp`: the server on stdin and stdout, in a process of its own.
pub fn run(alloc: Allocator, cfg: Config) !void {
    return serve(alloc, cfg, jsonrpc.Reader.init(), jsonrpc.Writer.init(), true);
}

pub fn runWithTransport(
    alloc: Allocator,
    cfg: Config,
    reader_value: jsonrpc.Reader,
    writer_value: jsonrpc.Writer,
) !void {
    return serve(alloc, cfg, reader_value, writer_value, false);
}

fn serve(
    alloc: Allocator,
    cfg: Config,
    reader_value: jsonrpc.Reader,
    writer_value: jsonrpc.Writer,
    owns_process: bool,
) !void {
    if (cfg.log_file) |path| {
        try debug_trace.configure(.{ .file_path = path });
    }

    var lifecycle_runtime = hooks.Runtime.init(alloc);
    const lifecycle_view = lifecycle_runtime.freeze();
    var state = ServerState{
        .alloc = alloc,
        .cfg = cfg,
        .writer = writer_value,
        .owns_process = owns_process,
        .web_search_runtime = web_search_runtime.Runtime.init(.{
            .provider = cfg.provider_set.gateway.fx_search,
        }),
        .terminal_client = terminal_client_runtime.Runtime.init(
            cfg.process_provider,
        ),
        .managed_executions = managed_execution.Runtime.init(alloc),
        .lifecycle_runtime = lifecycle_runtime,
        .lifecycle_view = lifecycle_view,
    };
    defer state.deinit();
    // The wasm host keeps its sessions in the JS host's store (D63).
    if (comptime !host_target.is_wasm) {
        state.sessions_v2 = (if (cfg.home_override) |home|
            session_adapter.Store.open(alloc, home)
        else
            session_adapter.Store.openFromEnv(alloc)) catch |err| blk: {
            debug_trace.logf("acp", "event=sessions_v2_store_unavailable err={s}", .{@errorName(err)});
            break :blk null;
        };
    }

    var reader = reader_value;
    // Frees a buffer a read ahead grew when the input ends before its lines
    // are taken.
    defer reader.deinit();
    state.input_reader = &reader;
    catalog_update.openWake(&state, &reader);
    while (!state.terminate_connection) {
        reapActivePrompt(&state, false);
        catalog_update.sendLanded(&state, alloc);
        if (catalog_update.waitForInputOrLoad(&state, &reader)) continue;
        const line_result = reader.readLine(alloc) catch break;
        if (line_result == null) break;
        const line = switch (line_result.?) {
            .overflow => {
                // A frame over the limit is a request fx does not take.
                // ACP keeps -32000 to -32099 for codes of its own.
                state.writer.writeError(alloc, null, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Request frame too large",
                }) catch break;
                continue;
            },
            .line => |value| value,
        };
        defer alloc.free(line);

        const frame = jsonrpc.parseFrame(alloc, line) catch |err| {
            const code = switch (err) {
                error.ParseError => ErrorCode.parse_error,
                else => ErrorCode.invalid_request,
            };
            state.writer.writeError(alloc, null, .{ .code = code, .message = "Parse error" }) catch break;
            continue;
        };
        var msg = switch (frame) {
            .message => |message| message,
            .too_deep => |too_deep| {
                defer jsonrpc.freeTooDeep(alloc, too_deep);
                answerTooDeepFrame(&state, alloc, too_deep, line.len) catch break;
                continue;
            },
        };
        defer jsonrpc.freeMessage(alloc, &msg);

        if (msg.isResponse()) {
            handleClientResponse(&state, alloc, &msg);
            continue;
        }

        if (!shouldRespondToMessage(&msg)) {
            dispatchNotification(&state, alloc, &msg) catch {};
            if (state.terminate_connection) break;
            continue;
        }

        state.handled_request = &msg;
        dispatch(&state, alloc, &msg) catch |err| {
            const auth_notice = auth_runtime.preparationFailureNotice(err);
            state.writer.writeError(alloc, msg.id, if (err == error.Cancelled) .{
                .code = ErrorCode.request_cancelled,
                .message = "Request cancelled",
            } else .{
                .code = if (auth_notice != null) ErrorCode.invalid_request else ErrorCode.internal_error,
                .message = auth_notice orelse @errorName(err),
            }) catch break;
        };
        state.handled_request = null;
        if (state.terminate_connection) break;
    }
    endOfInput(&state);
}

/// The reader's last step, once the client's input ends.
fn endOfInput(state: *ServerState) void {
    if (comptime !host_target.is_wasm) {
        if (state.owns_process and promptRuns(state)) closeOnEndOfInput();
    }
    // Close outbound admission before cancelling existing waiters so a prompt
    // entering `beginOutboundRequest` after the sweep cannot block forever
    // (`tests/tla/acp_eof/AcpEof.tla` NoWaitAfterEof).
    closeOutboundOnEof(state);
    handleCancel(state, false);
}

/// A prompt runs that the end of input closes: one the client has not
/// cancelled, which the close leaves open for the next launch, or one the
/// person cancelled, whose cancel mark the close writes, so nothing
/// continues it (`tests/tla/acp_eof/AcpEof.tla` CancelledNeverLeftOpen,
/// `tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel). A prompt whose
/// cancel flag fx set without the person's cancel, such as a steer that cut
/// its reply, is left to end on its own.
fn promptRuns(state: *ServerState) bool {
    const active = state.active_prompt orelse return false;
    if (active.reapable.load(.seq_cst)) return false;
    const session = if (state.active_session) |*value| value else return true;
    // A turn the client cancelled runs until its own end, which can take as
    // long as its slowest tool. The end of input closes it now instead: the
    // close writes its cancel mark within one bounded wait, so no later
    // start continues it (D108, `tests/tla/recovery/HeadlessClose.tla`
    // CloseKeepsCancel).
    if (session.cancel_intent.load(.seq_cst)) return true;
    return !session.cancel_flag.load(.seq_cst);
}

/// The client's input ended while a prompt runs: `fx acp` closes as a closed
/// window does. It saves the request in flight marked clean and ends at
/// once, so the turn stays open and a prompt with `continueRecovery`
/// continues it (`tests/tla/acp_eof/AcpEof.tla` EofLeavesRunningTurnOpen,
/// `tests/tla/recovery/HeadlessClose.tla` CloseResumes). Cancelling, as Esc
/// does, would end the turn for good.
fn closeOnEndOfInput() noreturn {
    // A close signal can come with the end of the input. Only one of the two
    // closes and ends fx: when the signal came first, this waits, and the
    // closer ends fx by it (`tests/tla/recovery/HeadlessClose.tla` OneEnd).
    closer.claimClose(null);
    const saved = closer.saveAndStop();
    debug_trace.logf("acp", "event=closing cause=end_of_input records_saved={d} turn=left_open", .{saved});
    std.c._exit(0);
}

/// Answers a frame whose value nests past the stringify limit. A request gets
/// an Invalid Request that keeps its id, so the client can match it. A
/// notification gets no answer, since JSON-RPC 2.0 forbids a reply to one, and
/// a trace line records it. A frame with no readable id gets a null id.
fn answerTooDeepFrame(state: *ServerState, alloc: Allocator, too_deep: jsonrpc.TooDeep, frame_len: usize) !void {
    switch (too_deep) {
        .notification => |method| {
            const shown = method[0..@min(method.len, 64)];
            debug_trace.logf("acp", "too-deep notification dropped method={s} bytes={d} reason=nests deeper than {d} levels", .{ shown, frame_len, jsonrpc.max_value_depth });
        },
        .answer => |id| try state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_request,
            .message = "Frame nests too deeply",
        }),
    }
}

fn shouldRespondToMessage(msg: *const jsonrpc.Message) bool {
    return !msg.isResponse() and msg.id != null;
}

pub fn handleClientResponse(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) void {
    const id = msg.id orelse return;
    const numeric_id: u64 = switch (id) {
        .integer => |value| if (value > 0) @intCast(value) else return,
        else => return,
    };
    const result_copy = if (msg.result_raw) |raw| alloc.dupe(u8, raw) catch return else null;
    const error_copy = if (msg.error_raw) |raw| alloc.dupe(u8, raw) catch {
        if (result_copy) |value| alloc.free(value);
        return;
    } else null;

    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    const pending = state.pending_outbound.getPtr(numeric_id) orelse {
        if (result_copy) |value| alloc.free(value);
        if (error_copy) |value| alloc.free(value);
        return;
    };
    if (pending.response != null) {
        if (result_copy) |value| alloc.free(value);
        if (error_copy) |value| alloc.free(value);
        return;
    }
    pending.response = .{
        .result_json = result_copy,
        .error_json = error_copy,
    };
    state.outbound_cond.broadcast(io_mod.getIo());
}

fn parsePermissionDecision(root: std.json.Value) ?types.ToolPermissionDecision {
    if (root != .object) return null;
    const outcome = root.object.get("outcome") orelse return null;
    if (outcome != .object) return null;
    const kind = outcome.object.get("outcome") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "cancelled")) return .deny;
    if (!std.mem.eql(u8, kind.string, "selected")) return null;
    const option = outcome.object.get("optionId") orelse return null;
    if (option != .string) return null;
    if (std.mem.eql(u8, option.string, "allow_once")) return .once;
    if (std.mem.eql(u8, option.string, "allow_always")) return .always;
    if (std.mem.eql(u8, option.string, "reject_once")) return .deny;
    return null;
}

fn outboundRefusedLocked(state: *const ServerState) bool {
    if (state.outbound_closed) return true;
    const session = if (state.active_session) |*active| active else return false;
    return session.cancel_flag.load(.seq_cst);
}

pub fn closeOutboundOnEof(state: *ServerState) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    state.outbound_closed = true;
}

pub fn outboundClosedOrCancelled(state: *ServerState) bool {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    return outboundRefusedLocked(state);
}

pub fn beginOutboundRequest(state: *ServerState, kind: OutboundKind) !?u64 {
    return beginOutboundRequestFrom(state, kind, false);
}

fn beginOutboundRequestFrom(state: *ServerState, kind: OutboundKind, from_bridge: bool) !?u64 {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    if (outboundRefusedLocked(state) or
        state.pending_outbound.count() >= max_pending_outbound or
        state.next_outbound_request_id > @as(u64, @intCast(std.math.maxInt(i64))))
    {
        return null;
    }
    const id = state.next_outbound_request_id;
    state.next_outbound_request_id += 1;
    try state.pending_outbound.put(state.alloc, id, .{ .kind = kind, .from_bridge = from_bridge });
    return id;
}

pub fn awaitOutboundResponse(state: *ServerState, id: u64, kind: OutboundKind) ?OutboundResponse {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    while (true) {
        const pending = state.pending_outbound.getPtr(id) orelse return null;
        if (pending.kind != kind) return null;
        if (pending.response) |response| {
            _ = state.pending_outbound.remove(id);
            return response;
        }
        state.outbound_cond.wait(io_mod.getIo(), &state.outbound_mutex) catch {
            _ = cancelOutboundRequestLocked(state, id);
        };
    }
}

/// Takes the event of an `awaitOutboundResponse` task in `select` after
/// `cancelOutboundRequest` made it return, and frees any response. Call when
/// that event is the only one outstanding; `select` then has nothing left to
/// cancel. `select` must hold a `response: ?OutboundResponse` event.
pub fn takeCancelledResponse(state: *ServerState, select: anytype) void {
    const item = select.queue.getOneUncancelable(select.io) catch |err| switch (err) {
        // Only Select.cancel and cancelDiscard close the queue, and they leave
        // nothing outstanding.
        error.Closed => return,
    };
    switch (item) {
        .response => |maybe_response| if (maybe_response) |owned| {
            var response = owned;
            response.deinit(state.alloc);
        },
        else => {},
    }
    std.debug.assert(select.cancel() == null);
}

/// Forgets a request that was never written to the client.
pub fn discardOutboundRequest(state: *ServerState, id: u64) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    defer state.outbound_mutex.unlock(io_mod.getIo());
    if (state.pending_outbound.fetchRemove(id)) |entry| {
        if (entry.value.response) |response| {
            var owned = response;
            owned.deinit(state.alloc);
        }
    }
}

pub fn cancelOutboundRequest(state: *ServerState, id: u64) void {
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    const changed = cancelOutboundRequestLocked(state, id);
    state.outbound_mutex.unlock(io_mod.getIo());
    if (changed) publishRequestCancellation(state, id);
}

fn cancelOutboundRequestLocked(state: *ServerState, id: u64) bool {
    const pending = state.pending_outbound.getPtr(id) orelse return false;
    if (pending.response != null) return false;
    pending.response = .{ .cancelled = true };
    state.outbound_cond.broadcast(io_mod.getIo());
    return true;
}

fn cancelPendingOutbound(state: *ServerState, notify_client: bool) void {
    var cancelled_ids: [max_pending_outbound]u64 = undefined;
    var cancelled_count: usize = 0;
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    var pending = state.pending_outbound.iterator();
    while (pending.next()) |entry| {
        if (entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        cancelled_ids[cancelled_count] = entry.key_ptr.*;
        cancelled_count += 1;
    }
    state.outbound_cond.broadcast(io_mod.getIo());
    state.outbound_mutex.unlock(io_mod.getIo());

    if (!notify_client) return;
    for (cancelled_ids[0..cancelled_count]) |id| publishRequestCancellation(state, id);
}

fn publishRequestCancellation(state: *ServerState, id: u64) void {
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer params.deinit();
    params.writer.print("{{\"requestId\":{d}}}", .{id}) catch |err| {
        debug_trace.logf("acp", "request cancellation serialization failed id={d} err={s}", .{ id, @errorName(err) });
        return;
    };
    state.writer.writeNotification(
        state.alloc,
        "$/cancel_request",
        params.writer.buffered(),
    ) catch |err| {
        debug_trace.logf("acp", "request cancellation publication failed id={d} err={s}", .{ id, @errorName(err) });
    };
}

pub fn reserveLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    source_id: []const u8,
    acp_id: []const u8,
    session_id: []const u8,
    tool_call_id: []const u8,
) !bool {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    const now_ms = serverAwakeMillis();
    var pending_index: usize = 0;
    while (pending_index < state.pending_legacy_urls.items.len) {
        const pending = &state.pending_legacy_urls.items[pending_index];
        const stale_generation = std.mem.eql(u8, pending.server_name, origin.server_name) and
            (pending.binding.runtime_generation != origin.runtime_generation or
                pending.binding.connection_generation != origin.connection_generation or
                pending.binding.client_generation != origin.client_generation or
                pending.binding.auth_generation != origin.auth_generation);
        if (pending.binding.deadline_ms >= now_ms and !stale_generation) {
            pending_index += 1;
            continue;
        }
        var expired = state.pending_legacy_urls.swapRemove(pending_index);
        expired.deinit(state.alloc);
    }
    if (state.pending_legacy_urls.items.len >= max_pending_outbound) return false;
    for (state.pending_legacy_urls.items) |pending| {
        if (std.mem.eql(u8, pending.server_name, origin.server_name) and
            std.mem.eql(u8, pending.source_id, source_id)) return false;
    }

    const server_name = try state.alloc.dupe(u8, origin.server_name);
    errdefer state.alloc.free(server_name);
    const owned_source_id = try state.alloc.dupe(u8, source_id);
    errdefer state.alloc.free(owned_source_id);
    const owned_acp_id = try state.alloc.dupe(u8, acp_id);
    errdefer state.alloc.free(owned_acp_id);
    const owned_session_id = try state.alloc.dupe(u8, session_id);
    errdefer state.alloc.free(owned_session_id);
    const owned_tool_call_id = try state.alloc.dupe(u8, tool_call_id);
    errdefer state.alloc.free(owned_tool_call_id);
    try state.pending_legacy_urls.append(state.alloc, .{
        .server_name = server_name,
        .source_id = owned_source_id,
        .acp_id = owned_acp_id,
        .session_id = owned_session_id,
        .tool_call_id = owned_tool_call_id,
        .binding = .{
            .server_name = server_name,
            .scope = .{ .acp_session = .{
                .session_id = owned_session_id,
                .tool_call_id = owned_tool_call_id,
            } },
            .runtime_generation = origin.runtime_generation,
            .connection_generation = origin.connection_generation,
            .client_generation = origin.client_generation,
            .catalog_generation = origin.catalog_generation,
            .request_generation = origin.request_generation,
            .auth_generation = origin.auth_generation,
            .deadline_ms = std.math.add(i64, now_ms, legacy_url_completion_timeout_ms) catch
                std.math.maxInt(i64),
        },
    });
    return true;
}

pub fn removeLegacyUrl(
    state: *ServerState,
    acp_id: []const u8,
) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        var removed = state.pending_legacy_urls.swapRemove(index);
        removed.deinit(state.alloc);
        return;
    }
}

pub fn acceptLegacyUrl(
    state: *ServerState,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    var owned_acp_id: ?[]u8 = null;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    const result = result: for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.acp_id, acp_id)) continue;
        if (pending.binding.runtime_generation != origin.runtime_generation or
            pending.binding.connection_generation != origin.connection_generation or
            pending.binding.client_generation != origin.client_generation or
            pending.binding.catalog_generation != origin.catalog_generation or
            pending.binding.request_generation != origin.request_generation or
            pending.binding.auth_generation != origin.auth_generation)
        {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
        }
        pending.accepted = true;
        if (!pending.completed) {
            break :result tool_mcp_runtime.LegacyUrlAcceptTransition.awaiting_completion;
        }
        var removed = state.pending_legacy_urls.swapRemove(index);
        owned_acp_id = removed.acp_id;
        removed.acp_id = &.{};
        removed.deinit(state.alloc);
        break :result tool_mcp_runtime.LegacyUrlAcceptTransition{ .completed = owned_acp_id.? };
    } else tool_mcp_runtime.LegacyUrlAcceptTransition.missing;
    state.legacy_url_mutex.unlock(io_mod.getIo());
    return result;
}

fn clearPendingLegacyUrls(state: *ServerState) void {
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    defer state.legacy_url_mutex.unlock(io_mod.getIo());
    for (state.pending_legacy_urls.items) |*pending| pending.deinit(state.alloc);
    state.pending_legacy_urls.clearRetainingCapacity();
}

pub fn legacyUrlCompletionSink(state: *ServerState) tool_mcp_runtime.LegacyUrlCompletionSink {
    return .{
        .context = @ptrCast(state),
        .accept = acceptLegacyUrlFromSink,
        .consume = consumeLegacyUrlCompletion,
        .publish = publishLegacyUrlCompletionFromSink,
    };
}

fn acceptLegacyUrlFromSink(
    raw_context: *anyopaque,
    origin: tool_mcp_runtime.InputOrigin,
    acp_id: []const u8,
) tool_mcp_runtime.LegacyUrlAcceptTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    return acceptLegacyUrl(state, origin, acp_id);
}

fn consumeLegacyUrlCompletion(
    raw_context: *anyopaque,
    completion: tool_mcp_runtime.LegacyUrlCompletion,
) tool_mcp_runtime.LegacyUrlConsumeTransition {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    var acp_id: ?[]u8 = null;
    var matched = false;
    state.legacy_url_mutex.lockUncancelable(io_mod.getIo());
    for (state.pending_legacy_urls.items, 0..) |*pending, index| {
        if (!std.mem.eql(u8, pending.server_name, completion.server_name) or
            !std.mem.eql(u8, pending.source_id, completion.elicitation_id)) continue;
        if (pending.binding.runtime_generation != completion.runtime_generation or
            pending.binding.connection_generation != completion.connection_generation or
            pending.binding.client_generation != completion.client_generation or
            pending.binding.auth_generation != completion.auth_generation) break;
        const transition = elicitation.decideTransition(
            .pending,
            pending.binding,
            .{
                .server_name = completion.server_name,
                .scope = pending.binding.scope,
                .runtime_generation = completion.runtime_generation,
                .connection_generation = completion.connection_generation,
                .client_generation = completion.client_generation,
                .catalog_generation = pending.binding.catalog_generation,
                .request_generation = pending.binding.request_generation,
                .auth_generation = completion.auth_generation,
            },
            serverAwakeMillis(),
            true,
        );
        matched = true;
        switch (transition) {
            .consume => {
                if (pending.accepted) {
                    var removed = state.pending_legacy_urls.swapRemove(index);
                    acp_id = removed.acp_id;
                    removed.acp_id = &.{};
                    removed.deinit(state.alloc);
                } else {
                    pending.completed = true;
                }
            },
            .reject => {
                var removed = state.pending_legacy_urls.swapRemove(index);
                removed.deinit(state.alloc);
            },
        }
        break;
    }
    state.legacy_url_mutex.unlock(io_mod.getIo());

    return if (matched)
        .{ .consumed = acp_id }
    else
        .missing;
}

fn publishLegacyUrlCompletionFromSink(raw_context: *anyopaque, id: []u8) void {
    const state: *ServerState = @ptrCast(@alignCast(raw_context));
    publishLegacyUrlCompletion(state, id);
}

fn publishLegacyUrlCompletion(state: *ServerState, id: []u8) void {
    defer state.alloc.free(id);
    var params: std.Io.Writer.Allocating = .init(state.alloc);
    defer params.deinit();
    params.writer.writeAll("{\"elicitationId\":") catch return;
    text_utils.writeJsonCompact(id, &params.writer) catch return;
    params.writer.writeByte('}') catch return;
    state.writer.writeNotification(
        state.alloc,
        "elicitation/complete",
        params.writer.buffered(),
    ) catch {};
}

fn serverAwakeMillis() i64 {
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const milliseconds = @divFloor(now.raw.nanoseconds, std.time.ns_per_ms);
    return std.math.cast(i64, milliseconds) orelse if (milliseconds < 0)
        std.math.minInt(i64)
    else
        std.math.maxInt(i64);
}

/// Permission compatibility wrapper over the shared outbound registry.
pub fn beginPermissionRequest(state: *ServerState) ?u64 {
    return beginOutboundRequest(state, .permission) catch null;
}

pub fn awaitPermissionDecision(state: *ServerState, id: u64) types.ToolPermissionDecision {
    var response = awaitOutboundResponse(state, id, .permission) orelse return .deny;
    defer response.deinit(state.alloc);
    if (response.cancelled or response.error_json != null) return .deny;
    const raw = response.result_json orelse return .deny;
    const parsed = std.json.parseFromSlice(std.json.Value, state.alloc, raw, .{}) catch return .deny;
    defer parsed.deinit();
    return parsePermissionDecision(parsed.value) orelse .deny;
}

pub fn cancelPermissionRequest(state: *ServerState, id: u64) void {
    cancelOutboundRequest(state, id);
}

/// `beginPermissionRequest` for a command's `fx mcp call`, which the turn's
/// end takes back with `cancelBridgePermissionRequests`.
pub fn beginBridgePermissionRequest(state: *ServerState) ?u64 {
    return beginOutboundRequestFrom(state, .permission, true) catch null;
}

/// Takes back every `fx mcp call` permission request still open: each
/// waiting check hears no answer, and the client is told to close each one.
pub fn cancelBridgePermissionRequests(state: *ServerState) void {
    var cancelled_ids: [max_pending_outbound]u64 = undefined;
    var cancelled_count: usize = 0;
    state.outbound_mutex.lockUncancelable(io_mod.getIo());
    var pending = state.pending_outbound.iterator();
    while (pending.next()) |entry| {
        if (!entry.value_ptr.from_bridge or entry.value_ptr.response != null) continue;
        entry.value_ptr.response = .{ .cancelled = true };
        cancelled_ids[cancelled_count] = entry.key_ptr.*;
        cancelled_count += 1;
    }
    state.outbound_cond.broadcast(io_mod.getIo());
    state.outbound_mutex.unlock(io_mod.getIo());
    for (cancelled_ids[0..cancelled_count]) |id| publishRequestCancellation(state, id);
}

/// The open session ends, and with it the agent its commands' `fx mcp call`
/// acts for. Those commands can outlive it, so the bridge lets their
/// requests go, and this returns once none uses the session.
fn endMcpCallAgent(state: *ServerState) void {
    if (comptime !mcp_call_bridge.supported) return;
    state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
    const id = state.mcp_call_lease.endAgent();
    state.subagent_authority_mutex.unlock(io_mod.getIo());
    if (id != 0) mcp_call_bridge.agentEnded(id);
}

fn dispatchNotification(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapActivePrompt(state, false);
    if (!state.initialized) return;
    switch (AcpMethod.parse(msg.method)) {
        .request_cancel => handleRequestCancellation(state, alloc, msg.params_raw),
        .session_cancel => {
            // A notification gets no answer, taken or not.
            if (notificationTargetsActiveSession(state, alloc, msg.params_raw)) {
                _ = handleUserCancel(state);
            }
        },
        .mcp_message => {
            // Request-scoped MCP notifications, such as progress, are not
            // delivered to the running operation yet.
            debug_trace.logf("acp", "dropped mcp/message notification bytes={d}", .{if (msg.params_raw) |raw| raw.len else 0});
        },
        else => {},
    }
}

fn dispatch(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    reapActivePrompt(state, false);
    const method = AcpMethod.parse(msg.method);
    takeTokenPassAnswer(state);

    if (method == .initialize) {
        return handleInitialize(state, alloc, msg);
    }

    if (!state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Not initialized. Call initialize first.",
        });
    }

    if (method == .session_cancel) {
        if (!try requireActiveSessionTarget(state, alloc, msg)) return;
        if (handleUserCancel(state)) return state.writer.writeResponse(alloc, msg.id, "null");
        // fx never answers success for a cancel it did not take, and the
        // client hears why at once, before the closer ends fx.
        return state.writer.writeError(alloc, msg.id, cancel_not_taken_closing);
    }

    if (method.isLibfx() and !state.cfg.minimalKernel()) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        });
    }

    if (method == .session_prompt and state.active_prompt != null) {
        return handleSteeringPrompt(state, alloc, msg);
    }

    if (method.waitsForActivePrompt() and state.active_prompt != null) {
        return writePromptInProgress(state, alloc, msg.id);
    }

    if (comptime host_target.is_wasm) {
        return switch (method) {
            .session_new => sessions.handleNewWasmSession(state, alloc, msg),
            .session_load => sessions.handleLoadWasmSession(state, alloc, msg),
            .session_list => sessions.handleListWasmSessions(state, alloc, msg),
            .session_remove => sessions.handleRemoveWasmSession(state, alloc, msg),
            .session_prompt => startPrompt(state, alloc, msg),
            .session_set_config_option => handleSetConfigOption(state, alloc, msg),
            .session_set_mode => handleSetMode(state, alloc, msg),
            .libfx_checkpoint => handleKernelCheckpoint(state, alloc, msg),
            .libfx_restore => handleKernelRestore(state, alloc, msg),
            .libfx_new => sessions.handleNewLibfxSession(state, alloc, msg),
            .libfx_steer => handleKernelSteer(state, alloc, msg),
            .libfx_withdraw => handleKernelWithdraw(state, alloc, msg),
            .libfx_handoff => handleKernelHandoff(state, alloc, msg),
            .libfx_yield => handleKernelYield(state, alloc, msg),
            .libfx_follow_up => handleKernelFollowUp(state, alloc, msg),
            .libfx_snapshot => handleKernelSnapshot(state, alloc, msg),
            .libfx_journal_open => handleKernelJournalOpen(state, alloc, msg),
            .libfx_journal_images => handleKernelJournalImages(state, alloc, msg),
            else => state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.method_not_found,
                .message = "Method not available in the web core yet",
            }),
        };
    }

    return switch (method) {
        .session_new => sessions.handleNewSession(state, alloc, msg),
        .session_load => sessions.handleLoadSession(state, alloc, msg),
        .session_resume => sessions.handleResumeSession(state, alloc, msg),
        .session_close => handleCloseSession(state, alloc, msg),
        .session_list => sessions.handleListSessions(state, alloc, msg),
        .session_prompt => startPrompt(state, alloc, msg),
        .session_set_config_option => handleSetConfigOption(state, alloc, msg),
        .session_set_mode => handleSetMode(state, alloc, msg),
        .libfx_checkpoint => handleKernelCheckpoint(state, alloc, msg),
        .libfx_restore => handleKernelRestore(state, alloc, msg),
        .libfx_new => sessions.handleNewLibfxSession(state, alloc, msg),
        .libfx_steer => handleKernelSteer(state, alloc, msg),
        .libfx_withdraw => handleKernelWithdraw(state, alloc, msg),
        .libfx_handoff => handleKernelHandoff(state, alloc, msg),
        .libfx_yield => handleKernelYield(state, alloc, msg),
        .libfx_follow_up => handleKernelFollowUp(state, alloc, msg),
        .libfx_snapshot => handleKernelSnapshot(state, alloc, msg),
        .libfx_journal_open => handleKernelJournalOpen(state, alloc, msg),
        .libfx_journal_images => handleKernelJournalImages(state, alloc, msg),
        .initialize,
        .request_cancel,
        .session_cancel,
        .session_remove,
        .mcp_message,
        .unknown,
        => state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.method_not_found,
            .message = "Method not found",
        }),
    };
}

fn requestIdsEqual(lhs: jsonrpc.RequestId, rhs: jsonrpc.RequestId) bool {
    return switch (lhs) {
        .integer => |value| switch (rhs) {
            .integer => |other| value == other,
            else => false,
        },
        .string => |value| switch (rhs) {
            .string => |other| std.mem.eql(u8, value, other),
            else => false,
        },
        .null => rhs == .null,
    };
}

fn requestIdFromValue(value: std.json.Value) ?jsonrpc.RequestId {
    return switch (value) {
        .integer => |id| .{ .integer = id },
        .string => |id| .{ .string = id },
        .null => .null,
        else => null,
    };
}

fn handleRequestCancellation(
    state: *ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) void {
    const raw = params orelse return;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return;
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const value = parsed.value.object.get("requestId") orelse return;
    const requested = requestIdFromValue(value) orelse return;
    if (state.active_prompt) |active| {
        if (active.msg.id) |active_id| {
            if (requestIdsEqual(active_id, requested)) {
                // `$/cancel_request` is a notification: no answer either way.
                _ = handleUserCancel(state);
                return;
            }
        }
    }
    const session = if (state.active_session) |*active| active else return;
    if (state.cfg.minimalKernel()) return;
    const withdrawn = withdrawn: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const queued = session.steering.findQueuedRequest(requested) orelse {
            debug_trace.logf("acp", "event=cancel_steering_not_queued", .{});
            break :withdrawn false;
        };
        if (comptime has_v2_session_store) {
            if (queued.v2_input_id) |input_id| {
                session.sink.inputWithdrawn(input_id) catch |err| {
                    debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ input_id, @errorName(err) });
                    break :withdrawn false;
                };
            }
        }
        if (!session.steering.withdrawRequest(state.alloc, requested)) {
            debug_trace.logf("acp", "event=cancel_steering_not_queued", .{});
            break :withdrawn false;
        }
        break :withdrawn true;
    };
    if (!withdrawn) return;
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    acp_types.writeSteeringPromptResponse(&response.writer, .cancelled, .dropped, .of(state.cfg.minimalKernel())) catch |err| {
        debug_trace.logf("acp", "event=cancel_steering_response_encode_failed err={s}", .{@errorName(err)});
        return;
    };
    state.writer.writeResponse(alloc, requested, response.written()) catch |err| {
        debug_trace.logf("acp", "event=cancel_steering_response_failed err={s}", .{@errorName(err)});
    };
}

fn libfxSessionId(alloc: Allocator, msg: *const jsonrpc.Message) !std.json.Parsed(std.json.Value) {
    const raw = msg.params_raw orelse return error.InvalidLibfxParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch
        return error.InvalidLibfxParams;
    if (parsed.value != .object) {
        parsed.deinit();
        return error.InvalidLibfxParams;
    }
    return parsed;
}

fn activeLibfxSession(
    state: *ServerState,
    params: std.json.Value,
) ?*ActiveSessionState {
    const session_id = params.object.get("sessionId") orelse return null;
    if (session_id != .string) return null;
    const active = if (state.active_session) |*session| session else return null;
    if (!std.mem.eql(u8, active.session_id, session_id.string)) return null;
    return active;
}

/// Queues libfx steering. A journaled input is recorded as accepted under
/// the session write mutex, which every progress that places an input also
/// takes, so its acceptance always reaches the host first.
fn queueLibfxSteering(
    state: *ServerState,
    alloc: Allocator,
    active: *ActiveSessionState,
    text: []const u8,
    input_id: ?[]const u8,
) !void {
    const id = input_id orelse return active.steering.enqueue(state.alloc, text);
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    try active.steering.enqueueInput(state.alloc, text, id);
    const journal = if (active.journal) |*value| value else return;
    journal.append(alloc, active.session_id, .{ .input_accepted = .{ .id = id, .text = text } }) catch |err| {
        _ = active.steering.withdraw(state.alloc, id);
        return err;
    };
}

/// Takes back a libfx steer the running turn has not handed to the model:
/// `withdrawn`, recorded in the journal, or `already_placed`.
fn handleKernelWithdraw(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx withdraw params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const id = parsed.value.object.get("id") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing input id",
        });
    if (id != .string or !libfx_steering.validInputId(id.string)) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid input id",
    });
    const withdrawn = withdrawn: {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        if (!active.steering.hasInput(id.string)) break :withdrawn false;
        if (active.journal) |*journal| try journal.append(alloc, active.session_id, .{ .input_withdrawn = id.string });
        break :withdrawn active.steering.withdraw(state.alloc, id.string);
    };
    try state.writer.writeResponse(alloc, msg.id, if (withdrawn) "{\"result\":\"withdrawn\"}" else "{\"result\":\"already_placed\"}");
}

/// A libfx steer that cannot join the running turn, such as one with images,
/// ends that turn at its next safe point so the host can run it next.
fn handleKernelHandoff(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx handoff params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    if (active.steering.requestHandoff(&active.cancel_flag)) {
        debug_trace.logf("acp", "libfx handoff interrupts the streaming reply", .{});
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// A host asks the running libfx turn to stop at its next safe point, the save
/// before a model request after the turn's first, so a later process continues
/// it (`tests/tla/sdk/DurableHandOff.tla` Yield). Only a journal can keep the
/// turn, so a session without one cannot yield.
fn handleKernelYield(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx yield params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const journaled = journaled: {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        break :journaled active.journal != null;
    };
    if (!journaled) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "libfx/yield needs a journal to keep the turn in",
    });
    active.yield_requested.store(true, .seq_cst);
    debug_trace.logf("acp", "libfx yield requested", .{});
    try state.writer.writeResponse(alloc, msg.id, "null");
}

pub fn takeSteering(
    state: *ServerState,
    result_alloc: Allocator,
    close_if_empty: bool,
) Allocator.Error!libfx_steering.Drained {
    const active = if (state.active_session) |*session| session else return .{ .texts = &.{}, .request_ids = &.{} };
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    return active.steering.takeAll(state.alloc, result_alloc, close_if_empty);
}

fn writePromptInProgress(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId) !void {
    return state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_request,
        .message = "Prompt already in progress",
    });
}

fn writeSteeringEnqueueError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    err: libfx_steering.EnqueueError,
) !void {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.SteeringNotActive => unreachable,
        error.EmptySteeringMessage => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text cannot be empty",
        }),
        error.SteeringMessageTooLarge => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompt text exceeds the 64 KiB limit",
        }),
        error.SteeringQueueFull => state.writer.writeError(alloc, id, .{
            .code = ErrorCode.invalid_request,
            .message = "Steering queue is full",
        }),
    };
}

fn sessionInputsDurable(session: *const ActiveSessionState) bool {
    const journal = session.journal orelse return false;
    return journal.inputs_durable;
}

/// Joins a `session/prompt` that sets `_meta.fx.steer` to the running turn at
/// its next safe boundary. The response is deferred until that turn ends. A
/// prompt without the opt-in keeps the in-progress rejection. Steering closes
/// only after the turn has fully returned, so joining the finishing worker
/// here never waits on work that needs this reader.
fn handleSteeringPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) !void {
    // libfx kernel hosts steer through `libfx/steer`.
    if (state.cfg.minimalKernel()) return writePromptInProgress(state, alloc, msg.id);
    if (state.active_prompt) |active| if (!active.accepts_steering) {
        return writePromptInProgress(state, alloc, msg.id);
    };
    const params = msg.params_raw orelse return writePromptInProgress(state, alloc, msg.id);
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return writePromptInProgress(state, alloc, msg.id);
    defer parsed.deinit();
    if (parsed.value != .object or !(acp_types.fxMetaBool(parsed.value.object, "steer") orelse false)) {
        return writePromptInProgress(state, alloc, msg.id);
    }
    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value)) return;
    const text = steeringPromptText(alloc, parsed.value.object) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnsupportedSteeringContent => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Steering prompts accept text content blocks only",
        }),
    };
    defer alloc.free(text);
    const session = if (state.active_session) |*active| active else unreachable;
    session.steering.validateEnqueue(text.len) catch |err| switch (err) {
        error.SteeringNotActive => {
            // The running turn already stopped taking input. Let it answer,
            // then run this prompt as the next turn instead of rejecting it.
            debug_trace.logf("acp", "steering prompt arrived after the turn closed input; starting next turn", .{});
            reapActivePrompt(state, true);
            return startPrompt(state, alloc, msg);
        },
        else => return writeSteeringEnqueueError(state, alloc, msg.id, err),
    };
    if (std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), "/compact")) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Compaction cannot steer a running turn",
        });
    }

    const enqueue_result: struct { err: ?libfx_steering.EnqueueError, accepted_id: ?u64 } = blk: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        const accepted_id: ?u64 = if (comptime !has_v2_session_store) null else accept_blk: {
            if (!sessionInputsDurable(session) and session.sink.keeps(.inputs)) {
                break :accept_blk session.sink.inputAccepted(text) catch |err| err_blk: {
                    debug_trace.logf("session", "event=input_accepted_write_failed surface=acp kind=steer bytes={d} err={s}", .{ text.len, @errorName(err) });
                    break :err_blk null;
                };
            }
            break :accept_blk null;
        };
        session.steering.enqueueRequestWithV2Id(state.alloc, text, msg.id, accepted_id) catch |err| {
            if (comptime has_v2_session_store) {
                if (err != error.SteeringNotActive) {
                    if (accepted_id) |id| {
                        session.sink.inputWithdrawn(id) catch |w_err| {
                            debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ id, @errorName(w_err) });
                        };
                    }
                }
            }
            break :blk .{ .err = err, .accepted_id = accepted_id };
        };
        break :blk .{ .err = null, .accepted_id = accepted_id };
    };
    if (enqueue_result.err) |err| switch (err) {
        error.SteeringNotActive => {
            debug_trace.logf("acp", "steering prompt arrived after the turn closed input; starting next turn", .{});
            reapActivePrompt(state, true);
            return startPromptWithInputId(
                state,
                alloc,
                msg,
                if (comptime has_v2_session_store) enqueue_result.accepted_id else null,
            );
        },
        else => return writeSteeringEnqueueError(state, alloc, msg.id, err),
    };
    debug_trace.logf("acp", "queued steering prompt bytes={d}", .{text.len});
}

/// Joins the text blocks of a steering prompt. Caller owns the result.
fn steeringPromptText(
    alloc: Allocator,
    params: std.json.ObjectMap,
) (Allocator.Error || error{UnsupportedSteeringContent})![]u8 {
    const prompt = params.get("prompt") orelse return error.UnsupportedSteeringContent;
    if (prompt != .array) return error.UnsupportedSteeringContent;
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (prompt.array.items) |block| {
        if (block != .object) return error.UnsupportedSteeringContent;
        const kind = block.object.get("type") orelse return error.UnsupportedSteeringContent;
        const value = block.object.get("text") orelse return error.UnsupportedSteeringContent;
        if (kind != .string or !std.mem.eql(u8, kind.string, "text") or value != .string) {
            return error.UnsupportedSteeringContent;
        }
        if (text.items.len > 0) try text.append(alloc, '\n');
        try text.appendSlice(alloc, value.string);
    }
    return text.toOwnedSlice(alloc);
}

/// The host's `checkpointMeta` in libfx `params`, borrowed from them: what a
/// checkpoint records about the agent that saves it. Params without one
/// record none; null when it is malformed.
fn checkpointMetaParam(params: std.json.Value) ?agent_checkpoint.Meta {
    const value = params.object.get("checkpointMeta") orelse return .{};
    return agent_checkpoint.metaFromJson(value) catch null;
}

const invalid_checkpoint_meta: jsonrpc.RpcError = .{
    .code = ErrorCode.invalid_params,
    .message = "Invalid libfx checkpoint meta",
};

fn handleKernelCheckpoint(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx checkpoint params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const unavailable: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_request,
        .message = "libfx checkpoint is unavailable",
    };
    const meta = checkpointMetaParam(parsed.value) orelse return state.writer.writeError(alloc, msg.id, invalid_checkpoint_meta);
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, unavailable);
    const bytes = active.session_rt.agent.checkpoint(alloc, meta) catch
        return state.writer.writeError(alloc, msg.id, unavailable);
    defer alloc.free(bytes);
    // The checkpoint leaves as raw bytes beside the response frame.
    const attachment = store.put(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return state.writer.writeError(alloc, msg.id, unavailable),
    };
    var response: [64]u8 = undefined;
    const written = try std.mem.print(&response, "{{\"checkpointAttachment\":{d}}}", .{attachment});
    try state.writer.writeResponse(alloc, msg.id, written);
}

fn handleKernelRestore(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx restore params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const reference = parsed.value.object.get("checkpointAttachment") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing libfx checkpoint",
        });
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx checkpoint",
    };
    const attachment = host_attachments.idFromJson(reference) orelse
        return state.writer.writeError(alloc, msg.id, invalid);
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
    const bytes = store.take(alloc, attachment, agent_checkpoint.max_checkpoint_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
        error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx checkpoint is too large",
        }),
    };
    defer alloc.free(bytes);
    // A journaled session's history changes only through its journal.
    if (active.journal != null) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "A journaled libfx session cannot restore a checkpoint",
    });
    const saved = active.session_rt.agent.restoreCheckpoint(alloc, bytes) catch |err|
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            // The host reports a newer checkpoint as it reports a newer journal.
            .message = if (err == error.UnsupportedCheckpointVersion)
                "libfx checkpoint was written by a newer fx"
            else
                "Invalid or non-fresh libfx checkpoint",
        });
    defer saved.free(alloc);
    if (saved.isEmpty()) return state.writer.writeResponse(alloc, msg.id, "null");
    // What the checkpoint recorded about the agent that saved it, for the
    // host to compare with its own.
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.writeAll("{\"checkpointMeta\":");
    try saved.writeJson(&response.writer);
    try response.writer.writeByte('}');
    try state.writer.writeResponse(alloc, msg.id, response.written());
}

/// Opens a new libfx session's journal from the events its host stored,
/// passed as one JSON array attachment. No attachment is an empty journal.
fn handleKernelJournalOpen(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "libfx journal is too large",
    };
    var events: ?[]u8 = null;
    defer if (events) |bytes| alloc.free(bytes);
    if (parsed.value.object.get("journalAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return state.writer.writeError(alloc, msg.id, invalid);
        const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        events = store.take(alloc, attachment, libfx_journal.max_load_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
    }

    var snapshot: ?[]u8 = null;
    defer if (snapshot) |bytes| alloc.free(bytes);
    if (parsed.value.object.get("snapshotAttachment")) |reference| {
        const attachment = host_attachments.idFromJson(reference) orelse
            return state.writer.writeError(alloc, msg.id, invalid);
        const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
        snapshot = store.take(alloc, attachment, journal_events.max_snapshot_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
    }

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.journal != null) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx journal is already open",
    });
    // A host that stores every input before handing it in, as libfx's
    // session executor does, needs no wait before a request carries one.
    const inputs_durable = if (parsed.value.object.get("inputsDurable")) |value| switch (value) {
        .bool => |durable| durable,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libfx journal params",
        }),
    } else false;
    // A host with an image store stores each prompt image before it sends
    // it, so the journal names stored images instead of holding their bytes.
    const image_store = if (parsed.value.object.get("imageStore")) |value| switch (value) {
        .bool => |enabled| enabled,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid libfx journal params",
        }),
    } else false;
    const window = imageWindowParam(parsed.value.object.get("imageWindow")) orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal params",
    });
    var images: session_codec.ImageResolver = .{ .alloc = alloc, .staged = &active.staged_images };
    defer images.deinit();
    const journal, const opened = libfx_journal.open(
        alloc,
        state.alloc,
        &state.writer,
        &active.session_rt,
        events orelse "[]",
        snapshot,
        inputs_durable,
        &images,
        image_store,
        window,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The host stages them from its store, then opens again.
        error.ImagesMissing => {
            var needed: StagedTotals = .{ .images = active.staged_images.images.count(), .bytes = active.staged_images.bytes };
            for (images.missing.values()) |size| {
                needed.images +|= 1;
                needed.bytes +|= size;
            }
            active.staging_needed = needed;
            return writeImagesNeeded(state, alloc, msg.id, images.missing.keys());
        },
        error.AgentNotFresh => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "A libfx journal opens only on a new session",
        }),
        error.UnsupportedJournalVersion => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx journal was written by a newer fx",
        }),
        error.OutOfOrderJournalEvent => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "libfx journal events are out of order",
        }),
        error.JournalTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        error.JournalTooManyTurns => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = std.fmt.comptimePrint("libfx journal holds more than {d} turns", .{journal_events.max_history_turns}),
        }),
        error.InvalidJournal => return state.writer.writeError(alloc, msg.id, invalid),
    };
    defer opened.checkpoint_meta.free(alloc);
    active.journal = journal;
    // The history holds its own copies of every staged image it named.
    active.staged_images.clear(state.alloc);
    active.staging_needed = .{};
    // The host runs the follow-ups the journal held, after any resume.
    const follow_ups = active.journal.?.takeFollowUps();
    defer journal_events.freePendingInputs(state.alloc, follow_ups);
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.print("{{\"turns\":{d},\"resumable\":{s}", .{
        opened.turns,
        if (opened.resumable) "true" else "false",
    });
    // The open turn stopped at the host's time, not in a crash.
    if (opened.yielded) try response.writer.writeAll(",\"yielded\":true");
    // The host cancelled the open turn: its resume ends it as cancelled.
    if (opened.cancelled) try response.writer.writeAll(",\"cancelled\":true");
    if (!opened.checkpoint_meta.isEmpty()) {
        try response.writer.writeAll(",\"checkpointMeta\":");
        try opened.checkpoint_meta.writeJson(&response.writer);
    }
    // The host's ids for the open turn and the last one, so a retried prompt
    // can continue or skip its turn instead of running it twice.
    if (opened.open_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"openTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    if (opened.last_turn_id.slice()) |id| {
        try response.writer.writeAll(",\"lastTurnId\":");
        try writeJsonStr(id, &response.writer);
    }
    // The calls the open turn left running, which the host may have the
    // resume run again instead of leaving them to the model. A cancelled
    // turn's resume runs none.
    const running: []const types.ToolCall = if (opened.cancelled) &.{} else active.journal.?.ambiguousCalls();
    if (running.len > 0) {
        try response.writer.writeAll(",\"runningCalls\":[");
        for (running, 0..) |call, index| {
            if (index > 0) try response.writer.writeByte(',');
            try response.writer.writeAll("{\"id\":");
            try writeJsonStr(call.id, &response.writer);
            try response.writer.writeAll(",\"name\":");
            try writeJsonStr(call.name, &response.writer);
            try response.writer.writeAll(",\"arguments\":");
            try writeJsonStr(call.arguments_json, &response.writer);
            try response.writer.writeByte('}');
        }
        try response.writer.writeByte(']');
    }
    try response.writer.writeAll(",\"followUps\":[");
    for (follow_ups, 0..) |follow_up, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.writeAll("{\"id\":");
        try writeJsonStr(follow_up.id, &response.writer);
        try response.writer.writeAll(",\"text\":");
        try writeJsonStr(follow_up.text, &response.writer);
        try response.writer.writeByte('}');
    }
    try response.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, msg.id, response.written());
}

/// Answers an open whose saved history names images the host has not
/// staged: every such name, so one round of staging serves the next open.
fn writeImagesNeeded(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, names: []const session_codec.ImageName) !void {
    var response: std.Io.Writer.Allocating = .init(alloc);
    defer response.deinit();
    try response.writer.writeAll("{\"imagesNeeded\":[");
    for (names, 0..) |name, index| {
        if (index > 0) try response.writer.writeByte(',');
        try response.writer.print("\"{s}\"", .{&name});
    }
    try response.writer.writeAll("]}");
    try state.writer.writeResponse(alloc, id, response.written());
}

/// The most images, and image bytes, a host may stage for one open: those of
/// the largest image window, the newest images a session keeps, and those of
/// the open turn, which the window leaves out and which holds one prompt's
/// images at most.
/// An open that needs more, because its open turn's tools returned images
/// beyond one prompt's, may stage what it reported missing
/// (`ActiveSessionState.staging_needed`).
const max_staged_images = (session_codec.ImageWindow{}).max_images + image_attachments.max_libfx_prompt_images;
const max_staged_image_bytes = (session_codec.ImageWindow{}).max_bytes + image_attachments.max_libfx_prompt_images_bytes;

const StagedTotals = struct { images: usize = 0, bytes: usize = 0 };

/// The image window an open asks for, `{images, bytes}`, each at most the
/// default: a host may keep fewer images, never more than an open stages.
/// Null when the value is not one.
fn imageWindowParam(value: ?std.json.Value) ?session_codec.ImageWindow {
    const defaults: session_codec.ImageWindow = .{};
    const object = switch (value orelse return defaults) {
        .object => |object| object,
        else => return null,
    };
    var window = defaults;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const limit = switch (entry.value_ptr.*) {
            .integer => |integer| std.math.cast(usize, integer) orelse return null,
            else => return null,
        };
        if (limit == 0) return null;
        if (std.mem.eql(u8, entry.key_ptr.*, "images")) {
            window.max_images = @min(limit, defaults.max_images);
        } else if (std.mem.eql(u8, entry.key_ptr.*, "bytes")) {
            window.max_bytes = @min(limit, defaults.max_bytes);
        } else return null;
    }
    return window;
}

/// Stages images from the host's store for the journal the session opens
/// next. `images` is `[{name, attachment}]`; each attachment holds the bytes
/// whose SHA-256 is the name.
fn handleKernelJournalImages(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    const invalid: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx journal images",
    };
    const too_large: jsonrpc.RpcError = .{
        .code = ErrorCode.invalid_params,
        .message = "libfx journal images are too large",
    };
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, invalid);
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, invalid);
    const list = parsed.value.object.get("images") orelse return state.writer.writeError(alloc, msg.id, invalid);
    if (list != .array or list.array.items.len == 0) return state.writer.writeError(alloc, msg.id, invalid);

    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    if (active.journal != null) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx journal is already open",
    });
    for (list.array.items) |item| {
        if (item != .object) return state.writer.writeError(alloc, msg.id, invalid);
        const name_value = item.object.get("name") orelse return state.writer.writeError(alloc, msg.id, invalid);
        if (name_value != .string) return state.writer.writeError(alloc, msg.id, invalid);
        const name = session_codec.imageName(name_value.string) orelse return state.writer.writeError(alloc, msg.id, invalid);
        const reference = item.object.get("attachment") orelse return state.writer.writeError(alloc, msg.id, invalid);
        const attachment = host_attachments.idFromJson(reference) orelse return state.writer.writeError(alloc, msg.id, invalid);
        if (active.staged_images.images.count() >= @max(max_staged_images, active.staging_needed.images)) return state.writer.writeError(alloc, msg.id, too_large);
        const bytes = store.take(state.alloc, attachment, image_attachments.max_image_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.AttachmentUnavailable => return state.writer.writeError(alloc, msg.id, invalid),
            error.AttachmentTooLarge => return state.writer.writeError(alloc, msg.id, too_large),
        };
        if (bytes.len > @max(max_staged_image_bytes, active.staging_needed.bytes) -| active.staged_images.bytes) {
            state.alloc.free(bytes);
            return state.writer.writeError(alloc, msg.id, too_large);
        }
        active.staged_images.add(state.alloc, name, bytes) catch |err| {
            state.alloc.free(bytes);
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.ImageNameMismatch => state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_params,
                    .message = "libfx image does not match its name",
                }),
            };
        };
    }
    const written = try alloc.print("{{\"staged\":{d}}}", .{active.staged_images.images.count()});
    defer alloc.free(written);
    try state.writer.writeResponse(alloc, msg.id, written);
}

/// A snapshot of the session for its journal to store, when it is quiet (no
/// turn open and no follow-up waiting) or at a turn that yielded with nothing
/// waiting for it, which the snapshot then carries. `null` otherwise; the
/// host asks again after a later turn. The snapshot covers every event
/// through `atSeq`.
fn handleKernelSnapshot(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx snapshot params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const store = state.cfg.host_attachments orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "libfx snapshot is unavailable",
    });
    const meta = checkpointMetaParam(parsed.value) orelse return state.writer.writeError(alloc, msg.id, invalid_checkpoint_meta);
    const none = "{\"snapshotAttachment\":null}";
    active.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer active.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (active.journal) |*value| value else return state.writer.writeResponse(alloc, msg.id, none);
    const yielded = journal.yieldedQuiet();
    if (!journal.quiet() and !yielded) return state.writer.writeResponse(alloc, msg.id, none);
    // A session past a snapshot's bounds gets none until compaction brings it
    // back within them; the host learns why. Images the host stored are
    // named, not held.
    const stored = journal.storedImages();
    const encoded = if (stored) |names|
        active.session_rt.agent.checkpointNamingImages(alloc, meta, names)
    else
        active.session_rt.agent.checkpoint(alloc, meta);
    const checkpoint = encoded catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CheckpointTooLarge => return writeSnapshotSkipped(state, alloc, msg.id, if (active.session_rt.agent.history.items.len > journal_events.max_history_turns) .too_many_turns else .too_large),
        else => return writeSnapshotSkipped(state, alloc, msg.id, .invalid),
    };
    defer alloc.free(checkpoint);
    const at_seq = journal.cursor.next_seq - 1;
    var open_turn: std.Io.Writer.Allocating = .init(alloc);
    defer open_turn.deinit();
    var open_turn_names_images = false;
    if (yielded) {
        if (stored) |names| {
            open_turn_names_images = try journal_events.writeOpenTurnNamingImages(&open_turn.writer, journal.open_turn_id.slice(), journal.pending_resume.?, names, journal.open_crashes);
        } else {
            try journal_events.writeOpenTurn(&open_turn.writer, journal.open_turn_id.slice(), journal.pending_resume.?, journal.open_crashes);
            // An image the session dropped is written by name even here.
            open_turn_names_images = session_codec.checkpointNamesImages(journal.pending_resume.?, null, null);
        }
    }
    const snapshot_bytes = if (yielded and session_codec.executionUsesNotesSchema(journal.pending_resume.?.execution))
        journal_events.encodeSnapshotWithNotes(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), open_turn.written(), checkpoint)
    else if (open_turn_names_images)
        journal_events.encodeSnapshotNamingImages(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), open_turn.written(), checkpoint)
    else
        journal_events.encodeSnapshot(alloc, at_seq, journal.cursor.turn, journal.last_turn_id.slice(), if (yielded) open_turn.written() else null, checkpoint);
    const bytes = snapshot_bytes catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SnapshotTooLarge => return writeSnapshotSkipped(state, alloc, msg.id, .too_large),
    };
    defer alloc.free(bytes);
    // A snapshot travels back as one host attachment.
    if (bytes.len > journal_events.max_snapshot_bytes) return writeSnapshotSkipped(state, alloc, msg.id, .too_large);
    const attachment = store.put(bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.AttachmentStoreFull => return state.writer.writeResponse(alloc, msg.id, none),
    };
    if (yielded) journal.noteOpenTurnSnapshot();
    const written = try alloc.print("{{\"snapshotAttachment\":{d},\"atSeq\":{d}}}", .{ attachment, at_seq });
    defer alloc.free(written);
    try state.writer.writeResponse(alloc, msg.id, written);
}

/// Why a session past a snapshot's bounds gets none.
const SnapshotSkip = enum { too_large, too_many_turns, invalid };

fn writeSnapshotSkipped(state: *ServerState, alloc: Allocator, id: ?jsonrpc.RequestId, reason: SnapshotSkip) !void {
    debug_trace.logf("session", "event=libfx_snapshot_skipped reason={s}", .{@tagName(reason)});
    const body = try alloc.print("{{\"snapshotAttachment\":null,\"skipped\":\"{s}\"}}", .{@tagName(reason)});
    defer alloc.free(body);
    try state.writer.writeResponse(alloc, id, body);
}

/// Records a follow-up the host queued behind the running turn, so a journal
/// keeps it across a crash. The host runs it; its turn places it.
fn handleKernelFollowUp(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx follow-up params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const id = parsed.value.object.get("id");
    const text = parsed.value.object.get("text");
    const valid_id = if (id) |value| value == .string and libfx_steering.validInputId(value.string) else false;
    const valid_text = if (text) |value| value == .string and value.string.len > 0 and value.string.len <= libfx_steering.max_message_bytes else false;
    if (!valid_id or !valid_text) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "A follow-up needs a valid id and 1 byte to 64 KiB of text",
    });
    {
        active.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer active.session_write_mutex.unlock(io_mod.getIo());
        if (active.journal) |*journal| try journal.append(alloc, active.session_id, .{ .input_accepted = .{
            .id = id.?.string,
            .text = text.?.string,
            .kind = .follow_up,
        } });
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

fn handleKernelSteer(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !void {
    var parsed = libfxSessionId(alloc, msg) catch return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid libfx steer params",
    });
    defer parsed.deinit();
    const active = activeLibfxSession(state, parsed.value) orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown libfx session",
        });
    const text = parsed.value.object.get("text") orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing steering text",
        });
    if (text != .string) return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Invalid steering text",
    });
    const input_id: ?[]const u8 = if (parsed.value.object.get("id")) |value| switch (value) {
        .string => |id| id,
        .null => null,
        else => return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid input id",
        }),
    } else null;
    queueLibfxSteering(state, alloc, active, text.string, input_id) catch |err| {
        return state.writer.writeError(alloc, msg.id, .{
            .code = switch (err) {
                error.SteeringQueueFull, error.SteeringNotActive => ErrorCode.invalid_request,
                error.EmptySteeringMessage, error.SteeringMessageTooLarge, error.InvalidInputId => ErrorCode.invalid_params,
                else => ErrorCode.internal_error,
            },
            .message = switch (err) {
                error.EmptySteeringMessage => "Steering text cannot be empty",
                error.SteeringMessageTooLarge => "Steering text exceeds the 64 KiB libfx limit",
                error.SteeringQueueFull => "Steering queue is full",
                error.SteeringNotActive => "No prompt is running",
                error.InvalidInputId => "Invalid or repeated input id",
                error.OutOfMemory => "Failed to queue steering text",
                else => "Failed to record steering in the journal",
            },
        });
    };
    // While the model streams a reply, the steer cuts it short, as in the fx
    // CLI. The turn shows the steer when a boundary places it.
    if (active.steering.claimInterrupt(&active.cancel_flag)) {
        debug_trace.logf("acp", "libfx steer interrupts the streaming reply bytes={d}", .{text.string.len});
    }
    try state.writer.writeResponse(alloc, msg.id, "null");
}

fn startPrompt(state: *ServerState, alloc: Allocator, msg: *const jsonrpc.Message) !void {
    return startPromptWithInputId(state, alloc, msg, null);
}

fn startPromptWithInputId(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
    v2_input_id: ?u64,
) !void {
    var unused_v2_input_id = v2_input_id;
    errdefer if (comptime has_v2_session_store) {
        if (unused_v2_input_id) |id| {
            if (state.active_session) |*active_session| {
                if (active_session.sink.keeps(.inputs)) {
                    active_session.session_write_mutex.lockUncancelable(io_mod.getIo());
                    defer active_session.session_write_mutex.unlock(io_mod.getIo());
                    active_session.sink.inputWithdrawn(id) catch |err| {
                        debug_trace.logf("session", "event=input_withdrawn_write_failed surface=acp id={d} err={s}", .{ id, @errorName(err) });
                    };
                }
            }
        }
    };
    if (!try requireActiveSessionTarget(state, alloc, msg)) return;
    try awaitSkills(state);
    // The turn reads the server's catalog, which the setup reply did not
    // wait for. Once the turn runs, the reader leaves the catalog alone.
    catalog_update.beforePrompt(state, alloc);
    const session = if (state.active_session) |*active| active else unreachable;
    const accepts_steering = !try prompt_handler.isManualCompactParams(state, session, alloc, msg.params_raw);
    const active = try alloc.create(ActivePrompt);
    errdefer alloc.destroy(active);
    active.* = .{
        .state = state,
        .alloc = alloc,
        .msg = try cloneMessage(alloc, msg),
        .mode = session.mode,
        .permission_mode = session.permission_mode,
        .accepts_steering = accepts_steering,
        .v2_input_id = if (comptime has_v2_session_store) unused_v2_input_id else null,
    };
    errdefer jsonrpc.freeMessage(alloc, &active.msg);

    session.turn_cancel.store(false, .seq_cst);
    session.cancel_intent.store(false, .seq_cst);
    session.cancel_flag.store(false, .seq_cst);
    if (session.yield_requested.swap(false, .seq_cst)) {
        debug_trace.logf("session", "event=libfx_yield_request_cleared session={s} reason=new_prompt", .{session.session_id});
    }
    if (accepts_steering) {
        session.steering.open(state.alloc);
    }
    if (comptime host_target.is_wasm) {
        unused_v2_input_id = null;
        promptWorkerMain(active);
        jsonrpc.freeMessage(active.alloc, &active.msg);
        active.alloc.destroy(active);
    } else {
        active.thread = try std.Thread.spawn(.{}, promptWorkerMain, .{active});
        unused_v2_input_id = null;
        state.active_prompt = active;
    }
}

fn parsedSessionTargetDecision(state: *const ServerState, root: std.json.Value) SessionTargetDecision {
    const active_id = if (state.active_session) |session| session.session_id else null;
    const supplied = if (root == .object) root.object.get("sessionId") else null;
    return decideSessionTarget(active_id, supplied);
}

fn writeSessionTargetError(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    decision: SessionTargetDecision,
) !void {
    const message: []const u8 = switch (decision) {
        .exact => return,
        .inactive => "No active session",
        .missing => "Missing sessionId",
        .mismatch => "Session is not active",
    };
    try state.writer.writeError(alloc, id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
    });
}

fn requireParsedActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    id: ?jsonrpc.RequestId,
    root: std.json.Value,
) !bool {
    const decision = parsedSessionTargetDecision(state, root);
    if (decision == .exact) return true;
    try writeSessionTargetError(state, alloc, id, decision);
    return false;
}

fn requireActiveSessionTarget(
    state: *ServerState,
    alloc: Allocator,
    msg: *const jsonrpc.Message,
) !bool {
    const params = msg.params_raw orelse {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing params",
        });
        return false;
    };
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
        return false;
    };
    defer parsed.deinit();
    return requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value);
}

fn notificationTargetsActiveSession(
    state: *const ServerState,
    alloc: Allocator,
    params: ?[]const u8,
) bool {
    const raw = params orelse return false;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch return false;
    defer parsed.deinit();
    const decision = parsedSessionTargetDecision(state, parsed.value);
    if (decision != .exact) {
        debug_trace.logf("acp", "ignored session notification target reason={s}", .{@tagName(decision)});
        return false;
    }
    return true;
}

fn promptWorkerMain(active: *ActivePrompt) void {
    if (active.state.active_session) |*session| awaitTokenPassForPrompt(active.state, &session.cancel_flag);
    const outcome: prompt_handler.TerminalOutcome = prompt_handler.handlePromptWithInputId(
        active.state,
        active.alloc,
        &active.msg,
        active.mode,
        active.permission_mode,
        &active.usage,
        if (comptime has_v2_session_store) active.v2_input_id else null,
        !active.accepts_steering,
    ) catch |err| .{
        .rpc_error = .{
            .code = ErrorCode.internal_error,
            // A storage fault is named (D29); the wasm host keeps the error name.
            .message = if (active.state.sessions_v2 != null)
                sessions.v2StorageFaultMessage("Session could not be saved", err) orelse @errorName(err)
            else
                @errorName(err),
        },
    };
    const finished_steering: ?libfx_steering.Finished = if (active.state.active_session) |*session| blk: {
        session.session_write_mutex.lockUncancelable(io_mod.getIo());
        defer session.session_write_mutex.unlock(io_mod.getIo());
        if (comptime has_v2_session_store) {
            if (session.sink.keeps(.inputs)) {
                var chunk_buf: [32]u64 = undefined;
                var cursor: usize = 0;
                while (true) {
                    const ids = session.steering.collectV2InputIdsChunk(&cursor, &chunk_buf);
                    if (ids.len == 0) break;
                    session.sink.inputsWithdrawn(ids) catch |err| {
                        debug_trace.logf("session", "event=input_withdrawn_batch_failed surface=acp count={d} err={s}", .{ ids.len, @errorName(err) });
                    };
                }
            }
        }
        break :blk session.steering.finishTurn(active.state.alloc, active.alloc, "turn_finished") catch |err| {
            debug_trace.logf("acp", "failed to collect steering prompts at turn end err={s}", .{@errorName(err)});
            break :blk null;
        };
    } else null;
    defer if (finished_steering) |finished| finished.deinit(active.alloc);
    active.reapable.store(true, .seq_cst);
    publishPromptOutcome(active, outcome) catch {};
    if (finished_steering) |finished| publishSteeringOutcomes(active, outcome, finished) catch {};
    catalog_update.wakeReader(active.state);
    prompt_test_controls.pauseAfterTerminalWrite();
}

/// At a cancel boundary of a libfx turn: whether steering, not the user,
/// cancelled it, and why. A steer's cancel is spent so the turn goes on.
pub fn takeSteeringInterrupt(state: *ServerState) ?libfx_steering.Runtime.Interrupt {
    const active = if (state.active_session) |*session| session else return null;
    return active.steering.takeInterrupt(&active.cancel_flag);
}

/// Spends a steer's interrupt the running libfx turn no longer needs, so its
/// cancel flag reports only a user cancel.
pub fn releaseSteeringInterrupt(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.releaseInterrupt(&active.cancel_flag);
}

/// Records that the running libfx turn's step works on an announced tool call.
pub fn noteSteeringToolsPhase(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.noteToolsPhase();
}

/// Whether the running libfx turn ends at this boundary for a handoff.
pub fn steeringHandoffPending(state: *ServerState) bool {
    const active = if (state.active_session) |*session| session else return false;
    return active.steering.handoffPending();
}

/// Records what the running libfx turn's current step does, which decides
/// whether a queued steer interrupts it.
pub fn noteSteeringPhase(state: *ServerState, step: u64, phase: libfx_steering.Phase) void {
    const active = if (state.active_session) |*session| session else return;
    if (active.steering.notePhase(step, phase, &active.cancel_flag)) {
        debug_trace.logf("acp", "queued libfx steer interrupts the streaming reply step={d}", .{step});
    }
}

/// Whether the `queued` steers a web host holds should interrupt the running
/// libfx turn's streaming reply now; if so the turn's cancel flag is set.
pub fn claimHostSteeringInterrupt(state: *ServerState, queued: usize) bool {
    const active = if (state.active_session) |*session| session else return false;
    return active.steering.claimHostInterrupt(queued, &active.cancel_flag);
}

/// A handoff a web host holds for the running libfx turn: the turn ends at its
/// next safe point, as with `libfx/handoff`.
pub fn noteHostSteeringHandoff(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    _ = active.steering.requestHandoff(&active.cancel_flag);
}

/// A boundary of a libfx turn whose web host keeps the steering queue.
pub fn noteSteeringBoundary(state: *ServerState) void {
    const active = if (state.active_session) |*session| session else return;
    active.steering.noteBoundary();
}

/// Records a libfx turn's tool call `call_id` starting or ending.
pub fn noteSteeringTool(state: *ServerState, call_id: []const u8, started: bool) void {
    const active = if (state.active_session) |*session| session else return;
    if (started) {
        active.steering.noteToolStarted(state.alloc, call_id);
    } else {
        active.steering.noteToolEnded(state.alloc, call_id);
    }
}

fn publishPromptOutcome(active: *ActivePrompt, outcome: prompt_handler.TerminalOutcome) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            var response: std.Io.Writer.Allocating = .init(active.alloc);
            defer response.deinit();
            try acp_types.writePromptResponseWithUsage(
                &response.writer,
                stop_reason,
                active.usage,
                .of(active.state.cfg.minimalKernel()),
            );
            try active.state.writer.writeResponse(active.alloc, active.msg.id, response.writer.buffered());
        },
        .rpc_error => |rpc_error| {
            try active.state.writer.writeError(active.alloc, active.msg.id, rpc_error);
        },
    }
}

/// Answers steering prompts once the turn that received them has answered.
/// Delivered steering shares the turn's outcome. Undelivered steering is
/// reported as cancelled when the turn was cancelled, otherwise as an error
/// so the client can send it again.
fn publishSteeringOutcomes(
    active: *ActivePrompt,
    outcome: prompt_handler.TerminalOutcome,
    finished: libfx_steering.Finished,
) !void {
    const cancelled = outcome == .stop_reason and outcome.stop_reason == .cancelled;
    for (finished.absorbed) |id| try writeSteeringOutcome(active, id, outcome, .absorbed);
    for (finished.dropped) |id| {
        if (cancelled) {
            try writeSteeringOutcome(active, id, outcome, .dropped);
        } else {
            try active.state.writer.writeError(active.alloc, id, .{
                .code = ErrorCode.invalid_request,
                .message = "Steering prompt was not delivered because the turn ended first; send it as a new prompt",
            });
        }
    }
}

fn writeSteeringOutcome(
    active: *ActivePrompt,
    id: jsonrpc.RequestId,
    outcome: prompt_handler.TerminalOutcome,
    delivery: acp_types.SteeringDelivery,
) !void {
    switch (outcome) {
        .stop_reason => |stop_reason| {
            var response: std.Io.Writer.Allocating = .init(active.alloc);
            defer response.deinit();
            try acp_types.writeSteeringPromptResponse(
                &response.writer,
                stop_reason,
                delivery,
                .of(active.state.cfg.minimalKernel()),
            );
            try active.state.writer.writeResponse(active.alloc, id, response.written());
        },
        .rpc_error => |rpc_error| try active.state.writer.writeError(active.alloc, id, rpc_error),
    }
}

fn reapActivePrompt(state: *ServerState, wait: bool) void {
    if (!host_target.is_wasm) {
        const active = state.active_prompt orelse return;
        if (!wait and !active.reapable.load(.seq_cst)) return;
        prompt_test_controls.noteReapBeforeJoin();
        active.thread.join();
        jsonrpc.freeMessage(active.alloc, &active.msg);
        active.alloc.destroy(active);
        state.active_prompt = null;
    }
}

fn cloneMessage(alloc: Allocator, msg: *const jsonrpc.Message) !jsonrpc.Message {
    var copy = jsonrpc.Message{
        .method = try alloc.dupe(u8, msg.method),
    };
    errdefer jsonrpc.freeMessage(alloc, &copy);
    if (msg.params_raw) |params| copy.params_raw = try alloc.dupe(u8, params);
    if (msg.id) |id| {
        copy.id = switch (id) {
            .integer => |value| .{ .integer = value },
            .string => |value| .{ .string = try alloc.dupe(u8, value) },
            .null => .null,
        };
    }
    return copy;
}

const InitializeRequest = struct {
    /// False when the client presents fx inside an application rather than a
    /// terminal, set through `_meta.fx.terminal`.
    terminal_ui: bool = true,
    client_fs_read: bool = false,
    client_fs_write: bool = false,
    client_terminal: bool = false,
    /// The client shows ACP v1 Session Notices (`session.notices`).
    client_notices: bool = false,
    client_config_option_updates: bool = false,
    client_elicitation: elicitation.Capabilities = .{},
    host_tools: host_tool_runtime.Runtime = .{},
    host_instructions: []u8 = &.{},

    fn deinit(self: *InitializeRequest, alloc: Allocator) void {
        self.host_tools.deinit();
        if (self.host_instructions.len > 0) alloc.free(self.host_instructions);
        self.* = .{};
    }
};

fn parseInitializeRequest(
    alloc: Allocator,
    params: ?[]const u8,
    allow_libfx: bool,
) !InitializeRequest {
    const raw = params orelse return error.InvalidInitializeParams;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidInitializeParams,
    };
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidInitializeParams;

    const version = parsed.value.object.get("protocolVersion") orelse
        return error.InvalidInitializeParams;
    if (version != .integer) return error.InvalidInitializeParams;
    if (version.integer < 0 or version.integer > std.math.maxInt(u16))
        return error.InvalidInitializeParams;

    var request = InitializeRequest{
        .terminal_ui = acp_types.fxMetaBool(parsed.value.object, "terminal") orelse true,
    };
    const capabilities = parsed.value.object.get("clientCapabilities") orelse
        return request;
    if (capabilities != .object) return request;
    if (capabilities.object.get("fs")) |fs| {
        if (fs == .object) {
            if (fs.object.get("readTextFile")) |value| {
                request.client_fs_read = value == .bool and value.bool;
            }
            if (fs.object.get("writeTextFile")) |value| {
                request.client_fs_write = value == .bool and value.bool;
            }
        }
    }
    if (capabilities.object.get("session")) |session| {
        // ACP v1 advertises notices with an object, `{}`. Omitted, null,
        // and any value v1 doesn't define, such as `false`, all mean no.
        if (session == .object) if (session.object.get("notices")) |notices| {
            request.client_notices = notices == .object;
        };
    }
    if (capabilities.object.get("terminal")) |value| {
        request.client_terminal = value == .bool and value.bool;
    }
    request.client_config_option_updates = acp_types.fxMetaBool(capabilities.object, "configOptionUpdates") orelse false;
    request.client_elicitation = elicitation.parseAcpCapabilities(capabilities);
    if (allow_libfx) {
        if (capabilities.object.get("libfx")) |libfx| {
            if (libfx != .object) return error.InvalidInitializeParams;
            request.host_tools = try host_tool_runtime.Runtime.initWithProviderRegistry(
                alloc,
                libfx.object.get("tools"),
                libfx_provider_tool_registry,
            );
            errdefer request.host_tools.deinit();
            if (libfx.object.get("instructions")) |instructions| {
                if (instructions != .string or instructions.string.len > 64 * 1024) {
                    return error.InvalidInitializeParams;
                }
                request.host_instructions = try alloc.dupe(u8, instructions.string);
            }
        }
    }
    return request;
}

/// Asks whether the credential's team has Token Pass. A team with Token Pass
/// starts new sessions on the Token Pass default when nothing chose the
/// model. `initialize` never waits for the check; a new session and a prompt
/// do (`awaitTokenPassForNewSession`, `awaitTokenPassForPrompt`).
fn startTokenPassCheck(state: *ServerState, alloc: Allocator, model_source: config_runtime.ModelSource) void {
    if (state.provider != .gateway) return;
    const source = state.credential_source orelse return;
    const api_key: ?[]const u8 = if (state.api_key.len > 0) state.api_key else null;
    // A client that sends `initialize` again replaces the earlier check. Only
    // an `initialize` that failed comes again, so no prompt waits on it.
    if (state.token_pass_run) |*earlier| earlier.finish(alloc, "initialize_retried");
    state.token_pass_run = null;
    state.token_pass_start = null;
    const named = token_pass_check.name(alloc, source, api_key, state.account_id, state.gateway_team) orelse return;
    state.token_pass_run = .{ .named = named, .home = state.cfg.home_override orelse io_mod.homeDir() };
    state.token_pass_run.?.begin(
        alloc,
        state.cfg.provider_set.select(.gateway).credits orelse gateway_provider.unavailable_credits_provider,
        .{ .credential = api_key, .credential_source = source, .tenant = state.gateway_team },
    );
    if (model_source != .compiled_default or state.process_model_override) return;
    state.token_pass_start = .{ .fast_mode = state.turn_settings.fast_mode, .ultrafast_mode = state.turn_settings.ultrafast_mode };
    applyTokenPassStartModel(state);
}

const TokenPassNeed = enum { take, wait };

/// For every request: takes the answer if it has arrived, and never waits.
fn takeTokenPassAnswer(state: *ServerState) void {
    settleTokenPassAnswer(state, .take);
}

/// Clients read a new session's model from the `session/new` reply, so it
/// waits for the answer when nothing chose the model. Called once the
/// request is checked, so a request that fails never waits, and once the
/// session it replaces has ended its prompt. A catalog with Token Pass marks
/// answers for the team, so the catalog comes first.
pub fn awaitTokenPassForNewSession(state: *ServerState) model_capabilities.ResolveError!void {
    if (comptime host_target.is_wasm) return;
    std.debug.assert(state.active_prompt == null);
    // For a client that applies `config_option_update`, only a start model
    // that nothing chose waits: the catalog's Token Pass marks can choose it.
    // A chosen model's session answers with what fx holds, and its options
    // follow the catalog (`catalog_update`).
    if (state.client_config_option_updates and state.token_pass_start == null) return settleTokenPassAnswer(state, .take);
    try awaitFirstCatalogLoad(state);
    settleTokenPassAnswer(state, if (state.token_pass_start != null) .wait else .take);
}

fn settleTokenPassAnswer(state: *ServerState, need: TokenPassNeed) void {
    const check = if (state.token_pass_run) |*value| value else return;
    switch (need) {
        .take => check.takeAnswer(state.alloc),
        .wait => check.awaitAnswer(state.alloc, null),
    }
    // A prompt's thread can take the answer too; new sessions follow it here.
    const profile = state.token_pass_start orelse return;
    if (check.hasPass() != profile.has_pass) applyTokenPassStartModel(state);
}

/// A prompt's side calls, such as its title, run on Token Pass models only
/// for a team with Token Pass (`token_pass_team.modelForSideCall`), so a
/// prompt waits for a check that has not answered. It waits on the prompt's
/// thread, so the reader still reads `session/cancel` and EOF, and a cancel
/// ends the wait.
fn awaitTokenPassForPrompt(state: *ServerState, cancel: *const std.atomic.Value(bool)) void {
    if (comptime host_target.is_wasm) return;
    const check = if (state.token_pass_run) |*value| value else return;
    check.awaitAnswer(state.alloc, cancel);
}

/// Puts new sessions on the team's start model, unless a client chose
/// another model since. Token Pass credit pays only for standard speed.
fn applyTokenPassStartModel(state: *ServerState) void {
    const profile = if (state.token_pass_start) |*value| value else return;
    const has_pass = if (state.token_pass_run) |*check| check.hasPass() else false;
    profile.has_pass = has_pass;
    const target = token_pass.startModelFor(state.selected_model, state.configured_model, has_pass) orelse return;
    if (!std.mem.eql(u8, state.selected_model, target)) {
        const owned = state.alloc.dupe(u8, target) catch |err| {
            debug_trace.logf("token_pass", "start model not applied err={s}", .{@errorName(err)});
            return;
        };
        if (state.selected_model.len > 0) state.alloc.free(state.selected_model);
        state.selected_model = owned;
        debug_trace.logf("token_pass", "start model={s}", .{target});
    }
    state.turn_settings.fast_mode = if (has_pass) false else profile.fast_mode;
    state.turn_settings.ultrafast_mode = if (has_pass) false else profile.ultrafast_mode;
}

const FakeAwakeClock = @import("../core/shared/awake_clock_testing.zig").FakeAwakeClock;
const HeldCredits = @import("../core/gateway/credits_lookup_testing.zig").HeldCredits;

/// A server signed in with an AI Gateway key whose team has no saved Token
/// Pass answer, on the built-in default model and, unless `clock` is
/// `.real`, the fake awake clock. Its credits endpoint says the team has
/// Token Pass once the test releases it. The state points into the fixture,
/// so it stays where `init` put it.
const TokenPassFixture = struct {
    home: std.testing.TmpDir,
    home_path: []u8,
    api_key: [11]u8,
    credits: HeldCredits,
    clock: ?FakeAwakeClock,
    state: ServerState,

    fn init(self: *TokenPassFixture, alloc: Allocator, clock: enum { fake, real }) !void {
        self.home = std.testing.tmpDir(.{});
        errdefer self.home.cleanup();
        self.home_path = try io_mod.dirRealpathAlloc(alloc, self.home.dir, ".");
        errdefer alloc.free(self.home_path);
        self.api_key = "vck_example".*;
        self.credits = .{ .has_pass = true };
        self.state = .{
            .alloc = alloc,
            .cfg = undefined,
            .writer = jsonrpc.Writer.init(),
            .api_key = &self.api_key,
            .credential_source = .ai_gateway_api_key,
        };
        self.state.cfg.home_override = self.home_path;
        self.state.cfg.provider_set = @import("../core/gateway/provider_set.zig").gateway_only(.{ .credits = self.credits.provider() });
        self.state.configured_model = try alloc.dupe(u8, "example/built-in-default");
        errdefer alloc.free(self.state.configured_model);
        self.state.selected_model = try alloc.dupe(u8, self.state.configured_model);
        self.clock = if (clock == .fake) FakeAwakeClock.install() else null;
    }

    fn deinit(self: *TokenPassFixture) void {
        const alloc = self.state.alloc;
        self.credits.release();
        if (self.state.token_pass_run) |*started| started.finish(alloc, "test_finished");
        if (self.clock) |*fake| fake.deinit();
        alloc.free(self.state.selected_model);
        alloc.free(self.state.configured_model);
        alloc.free(self.home_path);
        self.home.cleanup();
        @import("../core/gateway/token_pass_team.zig").clear();
    }

    fn check(self: *TokenPassFixture) *token_pass_check.Check {
        return &self.state.token_pass_run.?;
    }

    /// Lets the credits endpoint answer, and waits until its reply is in.
    fn answer(self: *TokenPassFixture) void {
        self.credits.release();
        const task = self.check().lookup.task.?;
        // A failed yield only spins once more.
        while (!task.done.isSet()) std.Thread.yield() catch {};
    }
};

fn loadConfiguredStartupState(state: *const ServerState, alloc: Allocator) !startup_state.StartupState {
    if (state.cfg.minimalKernel()) {
        var startup = try startup_state.loadLibfxStartupState(
            alloc,
            state.cfg.workspace_root_override orelse "/",
            state.cfg.model_override orelse state.cfg.default_model,
            state.cfg.default_agent_step_limit,
        );
        errdefer startup.deinit(alloc);
        if (state.cfg.configured_providers_json) |json| {
            startup.configured_providers = try @import("../core/config/configured_provider.zig").Registry.parse_json(alloc, json);
        }
        return startup;
    }
    if (state.cfg.home_override) |home_dir| {
        if (state.cfg.workspace_root_override) |workspace_root| {
            var startup = try startup_state.loadEmbeddedStartupState(
                alloc,
                home_dir,
                workspace_root,
                state.cfg.default_model,
                state.cfg.default_agent_step_limit,
                state.cfg.model_override,
            );
            startup.auth_mode = state.cfg.auth_mode;
            return startup;
        }
    }
    return startup_state.loadStartupStateForRun(
        alloc,
        state.cfg.gateway_provider.oauth_transport,
        state.cfg.secret_store,
        state.cfg.default_model,
        state.cfg.default_agent_step_limit,
        state.cfg.auth_mode,
        null,
        state.cfg.model_override,
    );
}

fn configureUltrafastStartup(state: *ServerState, startup: *const startup_state.StartupState) void {
    state.configured_ultrafast_mode = startup.configured_ultrafast_mode;
    state.process_ultrafast_override = state.cfg.ultrafast_override orelse startup.ultrafast_process_override;
    state.turn_settings.ultrafast_mode = state.process_ultrafast_override orelse state.configured_ultrafast_mode;
}

fn handleInitialize(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    if (state.initialized) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "Already initialized",
        });
    }

    var request = parseInitializeRequest(
        alloc,
        msg.params_raw,
        state.cfg.minimalKernel(),
    ) catch {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid initialize params",
        });
    };
    defer request.deinit(alloc);

    var startup = loadConfiguredStartupState(state, alloc) catch |err| {
        // The same words fx ask and the terminal say for an FX_* value startup refuses.
        const refusal_message = if (types.RefusedEnvOverride.fromErrorName(@errorName(err))) |override| override.rule() else null;
        const static_message = refusal_message orelse config_runtime.modelNotSelectedMessage(err);
        const settings_message = if (static_message == null) try config_runtime.configuredProviderMessage(alloc, err) else null;
        defer if (settings_message) |message| alloc.free(message);
        return state.writer.writeError(alloc, msg.id, .{
            .code = if (static_message != null or settings_message != null) ErrorCode.invalid_request else ErrorCode.internal_error,
            .message = static_message orelse settings_message orelse "Failed to load startup state",
        });
    };
    defer startup.deinit(alloc);
    if (state.cfg.auth_mode == .local and startup.credential == null and
        !(startup.provider == .gateway and state.cfg.credential_override != null))
    {
        if (startup.credential_load_failure) |failure| {
            if (auth_runtime.preparationError(auth_runtime.classifyCredentialFailure(failure.source, failure.err))) |err| return err;
        }
    }
    if (!state.cfg.minimalKernel()) {
        try startup_state.applyWorkspaceLaunch(
            &startup,
            alloc,
            state.cfg.additional_directories,
            state.cfg.saved_directories_suppressed,
        );
    }
    state.clearStartupNotes();
    for (startup.config_diagnostics) |diagnostic| {
        if (diagnostic.note()) |text| {
            const copy = try state.alloc.dupe(u8, text);
            errdefer state.alloc.free(copy);
            try state.startup_notes.append(state.alloc, .{ .text = copy, .warning = diagnostic.isWarning() });
        }
        if (diagnostic.recovery_path != null) {
            debug_trace.logf("config", "acp startup diagnostic layer={s} cause={s} recovery_available=true", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        } else {
            debug_trace.logf("config", "acp startup diagnostic layer={s} cause={s}", .{
                @tagName(diagnostic.layer),
                @tagName(diagnostic.cause),
            });
        }
    }

    // An `initialize` that a cancel or an error reply ended before
    // `state.initialized` left its values in the state, and the client can
    // send it again: each value below frees the one it replaces.
    if (state.workspace_root.len > 0) state.alloc.free(state.workspace_root);
    state.workspace_root = startup.takeWorkspaceRoot();
    state.workspace_access.deinit(state.alloc);
    state.workspace_access = startup.takeWorkspaceAccess();

    if (comptime !host_target.is_wasm) {
        if (state.user_hooks) |*old| old.deinit();
        state.user_hooks = hooks_host.Runtime.init(std.heap.c_allocator, .{
            .enabled = startup.experimental_hooks and !state.cfg.minimalKernel(),
            .home = state.cfg.home_override orelse io_mod.homeDir(),
            .workspace_root = state.workspace_root,
        }) catch |err| blk: {
            debug_trace.logf("hooks", "could not start hooks: {s}", .{@errorName(err)});
            break :blk null;
        };
    }

    if (state.selected_model.len > 0) state.alloc.free(state.selected_model);
    state.selected_model = &.{};
    if (state.cfg.model_override) |override| {
        state.selected_model = try alloc.dupe(u8, override);
        alloc.free(startup.takeSelectedModel());
        state.process_model_override = true;
    } else {
        state.selected_model = startup.takeSelectedModel();
        state.process_model_override = startup.model_source == .process_override;
    }
    if (state.cfg.provider_override) |override| {
        state.provider = override;
        state.process_provider_override = true;
    } else {
        state.provider = startup.provider;
        state.process_provider_override = config_runtime.providerEnvOverride() != null;
    }
    state.configured_providers.deinit(alloc);
    state.configured_providers = startup.configured_providers;
    startup.configured_providers = .{};
    state.cfg.provider_set.definitions = state.configured_providers.definitions;
    state.gateway_source_preference = startup.credential_source_preference;
    if (state.configured_model.len > 0) state.alloc.free(state.configured_model);
    state.configured_model = &.{};
    state.configured_model = try alloc.dupe(u8, startup.configured_model);

    if (state.cfg.auth_mode == .host_managed or hostManagesRoute(state.cfg, state.provider)) {
        // No session exists before `initialize` succeeds, so nothing borrows
        // a sign-in an earlier try adopted.
        if (state.api_key.len > 0) secret.zeroAndFree(state.alloc, state.api_key);
        if (state.account_id) |account_id| state.alloc.free(account_id);
        if (state.gateway_team) |team| state.alloc.free(team);
        state.api_key = &.{};
        state.credential_source = .host_managed;
        state.credential_refresh_after_ms = null;
        state.account_id = null;
        state.gateway_team = null;
    } else {
        const startup_credential_is_final = if (startup.credential) |credential|
            credentialMatchesProvider(credential.source, state.provider) and
                !credentials.sourceRefreshable(credential.source)
        else
            false;
        var startup_credential = if (startup_credential_is_final) startup.takeCredential() else null;
        defer if (startup_credential) |*credential| credential.deinit(alloc);
        var routed_credential: ?credentials.Credential = null;
        defer if (routed_credential) |*credential| credential.deinit(alloc);
        const credential: *credentials.Credential = if (state.provider == .gateway and state.cfg.credential_override != null) override: {
            routed_credential = .{
                .token = try alloc.dupe(u8, state.cfg.credential_override.?),
                .source = .ai_gateway_api_key,
            };
            break :override &routed_credential.?;
        } else if (startup_credential_is_final)
            &startup_credential.?
        else routed: {
            const preferred = if (model_provider.authorizesCredential(state.provider, startup.credential_source_preference))
                startup.credential_source_preference
            else
                null;
            // Startup has usually just read this credential; preparing that
            // read spares a second Keychain helper before the reply.
            var startup_read = startup.takeCredentialRead(state.provider, preferred, .refresh_if_needed);
            const prepared = if (startup_read) |*read|
                auth_runtime.prepareReadCredential(alloc, state.provider, read)
            else
                auth_runtime.prepareCredential(
                    alloc,
                    state.cfg.gateway_provider.oauth_transport,
                    state.cfg.secret_store,
                    state.provider,
                    preferred,
                );
            routed_credential = prepared catch |err| switch (err) {
                error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = credentials.google_sign_in_required_message,
                }),
                error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = credentials.google_session_damaged_message,
                }),
                else => return err,
            };
            if (routed_credential == null) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = missingCredentialMessage(state.provider),
                });
            }
            break :routed &routed_credential.?;
        };
        if (credential.token.len == 0 and credential.source != .configured) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = missingCredentialMessage(state.provider),
            });
        }
        adoptServerCredential(state, credential);
    }

    state.permission_mode = startup.permission_mode;
    state.permission_rules.deinit(state.alloc);
    state.permission_rules = startup.takePermissionRules();
    state.agent_step_limit = startup.agent_step_limit;
    state.context_limits = startup.context_limits;
    state.context_limits.applyCommandLine(state.cfg.context_limit_overrides);
    state.toolbox_behind = config_runtime.tool_placement.behindToolbox(startup.tool_placement, state.cfg.tool_placement_overrides);
    const turn_settings = try AgentTurnSettings.fromStartup(&startup).clone(state.alloc);
    state.turn_settings.deinit(state.alloc);
    state.turn_settings = turn_settings;
    state.turn_settings.fast_mode = startup.fast_mode and
        (state.cfg.model_override == null or startup.fast_mode_source != .compiled_default);
    configureUltrafastStartup(state, &startup);
    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimalKernel()) startTokenPassCheck(state, alloc, startup.model_source);
    }
    state.context_enabled = startup.context_enabled;
    state.session_titles = startup.session_title_generation;
    state.cache_warming = startup.cache_warming;
    state.workspace_capture = startup.workspace_capture;
    if (comptime !host_target.is_wasm) {
        if (startup.sandbox_execution) loadSandboxPolicyOnce(state);
    }

    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimalKernel()) try startSkillsLoad(state, state.workspace_root);
    }

    if (!state.cfg.minimalKernel()) {
        const startup_catalog = catalogProviderFor(state, state.provider) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_request,
                .message = "Selected provider is unavailable in this host",
            });
        // Nothing in the reply needs the catalog, so its first load runs
        // while the client goes on (`awaitFirstCatalogLoad`). Loads wake the
        // reader only for a client that applies `config_option_update`.
        state.capability_resolver.load_ended_fd = catalog_update.loadEndedFd(state, request.client_config_option_updates);
        state.capability_resolver.startLoad(state.alloc, startup_catalog, serverCatalogInput(state, null));
        // The checks below read the start model, which the catalog's Token
        // Pass marks can change, so a check that reads the catalog takes its
        // first load and the answer first.
        if (startupChecksReadCatalog(state)) {
            _ = try resolveSelectedModelCapabilities(state, startup_catalog);
            if (comptime !host_target.is_wasm) takeTokenPassAnswer(state);
        }
    }

    if (state.cfg.effort_override) |raw| {
        const effort = types.ReasoningEffort.parse(raw) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        if (!try applyEffortOverride(state, alloc, msg, effort)) return;
    }

    if (state.cfg.fast_override) |fast| {
        if (!try applyFastOverride(state, alloc, msg, fast)) return;
    }
    if (!try applyUltrafastOverride(state, alloc, msg, state.turn_settings.ultrafast_mode)) return;

    state.terminal_ui = request.terminal_ui;
    state.client_fs_read = request.client_fs_read;
    state.client_fs_write = request.client_fs_write;
    state.client_terminal = request.client_terminal;
    state.client_notices = request.client_notices;
    state.client_config_option_updates = request.client_config_option_updates;
    state.client_elicitation = request.client_elicitation;
    state.host_tools.deinit();
    state.host_tools = request.host_tools;
    request.host_tools = .{};
    if (state.host_instructions.len > 0) alloc.free(state.host_instructions);
    state.host_instructions = request.host_instructions;
    request.host_instructions = &.{};
    debug_trace.logf("acp", "libfx host capabilities tools={d} instructions_bytes={d}", .{
        state.host_tools.tools.len,
        state.host_instructions.len,
    });
    state.initialized = true;

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try acp_types.writeInitializeResponse(&out.writer, .{
        .image_prompts = !host_target.is_wasm,
        .mcp_servers = state.cfg.allowsAcpMcp(),
        .steering = !host_target.is_wasm and !state.cfg.minimalKernel(),
        .system_prompt = !host_target.is_wasm and !state.cfg.minimalKernel(),
        // fx takes only what ACP v1 defines and fx's MCP engine speaks: stdio and
        // HTTP.
        .mcp_over_acp = false,
        .mcp_sse = false,
    });
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
}

/// Starts loading the skills of `workspace_root` beside the request loop, so
/// no reply waits for them; a prompt waits for them first (`awaitSkills`). A
/// load already running finishes first, and this one runs for the server's
/// workspace root at that time.
pub fn startSkillsLoad(state: *ServerState, workspace_root: []const u8) !void {
    const alloc = state.alloc;
    if (state.skills.dir.len == 0) {
        // An empty catalog records the managed directory the load scans.
        if (try skill_loading.resolveManagedSkillsDir(alloc)) |dir| {
            state.skills.replaceLoaded(alloc, dir, &.{}, &.{}) catch |err| {
                alloc.free(dir);
                return err;
            };
        }
    }
    const home = try skill_loading.resolveSkillsHome(alloc);
    defer if (home) |value| alloc.free(value);
    _ = try state.skills.requestRefresh(alloc, workspace_root, home, builtin_skills.root_policy);
}

/// Waits for the skills load that `startSkillsLoad` started, and every load
/// queued behind it, so a prompt sees every skill of its workspace. A load
/// that failed is done again here, as `initialize` did before it loaded
/// skills beside the request loop.
fn awaitSkills(state: *ServerState) !void {
    if (comptime host_target.is_wasm) return;
    if (state.cfg.minimalKernel()) return;
    const alloc = state.alloc;
    while (state.skills.refreshActive()) {
        switch (try state.skills.awaitRefresh(alloc, state.workspace_root, builtin_skills.root_policy)) {
            .adopted => skill_runtime.traceDiagnostics("acp_skills", state.skills.diagnostics),
            .failed => {
                debug_trace.logf("skills", "acp skills load failed; loading them before the prompt", .{});
                var loaded = try skill_loading.loadSkills(alloc, state.workspace_root, builtin_skills.root_policy);
                errdefer loaded.deinit(alloc);
                skill_runtime.traceDiagnostics("acp_skills", loaded.diagnostics);
                try state.skills.replaceLoadedWithMods(alloc, loaded.dir, loaded.skills, loaded.diagnostics, loaded.mod_pins);
                loaded = .{};
            },
            .none, .unchanged => {},
        }
    }
}

/// The selected model's capabilities from `provider`'s catalog, loading it
/// first if needed. A first load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms`, as `fx ask`'s does, so a
/// dead network doesn't hold up the reply for the 20 to 30 seconds its DNS
/// lookup or connect takes to fail (`CapabilityResolver.resolveWithin`).
/// EOF or a cancel of the request ends the wait with `error.Cancelled`.
fn resolveSelectedModelCapabilities(
    state: *ServerState,
    provider: model_catalog.Provider,
) model_capabilities.ResolveError!model_capabilities.Capabilities {
    var watch = inputWatch(state);
    // Only a catalog the server does not hold yet waits (`resolveWithin`).
    if (!holdsServerCatalog(state, provider)) watch.start();
    defer watch.stop();
    return state.capability_resolver.resolveWithin(
        state.alloc,
        provider,
        serverCatalogInput(state, &watch.cancelled),
        state.selected_model,
        state.cfg.provider_set.select(state.provider).fallbackModelCapabilities(state.selected_model),
        gateway_provider.catalog_connect_wait_ms,
    );
}

/// Watches the client's input while the reader's thread waits for the
/// request it handles, so EOF or a cancel of that request ends the wait. A
/// wait outside the read loop gets a watch that starts nothing.
fn inputWatch(state: *const ServerState) input_watch.Watch {
    return .{ .alloc = state.alloc, .reader = state.input_reader, .request = state.handled_request };
}

/// Whether `initialize`'s `--effort`, `--fast` or `ultrafast_mode` check
/// reads the catalog: each does only for a value other than its default.
fn startupChecksReadCatalog(state: *const ServerState) bool {
    if (state.turn_settings.ultrafast_mode or (state.cfg.fast_override orelse false)) return true;
    const raw = state.cfg.effort_override orelse return false;
    const effort = types.ReasoningEffort.parse(raw) orelse return false;
    return model_capabilities.effortNeedsCatalog(effort);
}

/// The catalog request for the server's own credential.
fn serverCatalogInput(state: *const ServerState, cancel_flag: ?*std.atomic.Value(bool)) model_catalog.FetchInput {
    return .{
        .access = if (state.cfg.auth_mode == .host_managed)
            .host_managed
        else
            credentials.catalogAccessForCredentialAndAccount(
                state.credential_source,
                state.api_key,
                state.gateway_team,
                state.account_id,
            ),
        .endpoint = state.cfg.gateway_models_path,
        .cancel_flag = cancel_flag,
    };
}

/// Takes the catalog's first load once it ends, or loads the catalog when
/// none ran, for the server's own provider and credential, as `initialize`
/// did before it stopped waiting. Bounded, and ended by EOF or a cancel, as
/// `resolveSelectedModelCapabilities` says. Replies that list models wait on
/// the same load through `refreshModelCatalogForOptions`. A libfx core loads
/// no catalog at start.
fn awaitFirstCatalogLoad(state: *ServerState) model_capabilities.ResolveError!void {
    if (!state.initialized or state.cfg.minimalKernel()) return;
    const provider = catalogProviderFor(state, state.provider) orelse return;
    var watch = inputWatch(state);
    const input = serverCatalogInput(state, &watch.cancelled);
    // A catalog loaded for another provider or access, such as a saved
    // chat's, does not answer for the server's own.
    if (state.capability_resolver.holdsCatalogFor(provider, input.access)) return;
    watch.start();
    defer watch.stop();
    try state.capability_resolver.refreshWithin(state.alloc, provider, input, gateway_provider.catalog_connect_wait_ms);
}

/// Whether the resolver holds the server's own catalog for `provider`: one
/// loaded for another provider or access, such as a saved chat's, does not
/// answer for the server's model.
fn holdsServerCatalog(state: *const ServerState, provider: model_catalog.Provider) bool {
    return state.capability_resolver.holdsCatalogFor(provider, serverCatalogInput(state, null).access);
}

/// Applies a host-supplied reasoning effort override to sessions created after
/// initialize. A non-default effort must be one of the selected model's
/// advertised efforts whenever the catalog resolves; a catalog outage leaves
/// the override in place, matching turn-time capability fallback. Returns
/// false after writing the rejection response.
fn applyEffortOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, effort: types.ReasoningEffort) !bool {
    state.turn_settings.effort = effort;
    if (!model_capabilities.effortNeedsCatalog(effort)) return true;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    const catalog_provider = catalogProviderFor(state, state.provider) orelse return true;
    if (!holdsServerCatalog(state, catalog_provider)) {
        // `initialize` does not wait for the catalog's first load, and a
        // libfx core starts none; explicit effort and fast overrides are the
        // creation-time consumers that need it. A catalog loaded for another
        // provider or access does not answer for the server's model.
        capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A failed catalog lookup cannot name the supported set, so the effort
    // stands (`model_capabilities.effortVerdict`); the turn-time capability
    // check remains the backstop.
    const verdict = model_capabilities.effortVerdict(alloc, capabilities, state.capability_resolver.catalogEntries() != null, effort, state.selected_model) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate reasoning effort",
        });
        return false;
    };
    if (verdict == .unlisted) {
        const message = verdict.unlisted;
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_EFFORT",
                .model = state.selected_model,
                .capability = "effort",
            },
        });
        return false;
    }
    return true;
}

/// Applies a host-supplied fast-lane override to sessions created after
/// initialize. Enabling fast mode requires the selected model to offer a fast
/// path whenever the catalog resolves; a catalog outage leaves the override in
/// place, matching turn-time capability fallback. Disabling is always
/// accepted. Returns false after writing the rejection response.
fn applyFastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, fast: bool) !bool {
    state.turn_settings.fast_mode = fast;
    if (!fast) return true;

    const bundle = state.cfg.provider_set.select(state.provider);
    const fallback = bundle.fallbackModelCapabilities(state.selected_model);
    var capabilities: model_capabilities.Capabilities = undefined;
    const catalog_provider = catalogProviderFor(state, state.provider) orelse return true;
    if (!holdsServerCatalog(state, catalog_provider)) {
        // Shares the effort override's one-shot catalog resolve: creation is
        // the only point that can reject before any turn runs.
        capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    } else {
        capabilities = state.capability_resolver.available(state.selected_model, fallback);
    }
    // A failed catalog lookup cannot confirm a fast path; the turn-time
    // capability gate remains the backstop.
    if (state.capability_resolver.state == .failed) return true;

    const rejection = fastOverrideRejection(alloc, capabilities, state.selected_model) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to validate fast mode",
        });
        return false;
    };
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_FAST",
                .model = state.selected_model,
                .capability = "fast",
            },
        });
        return false;
    }
    return true;
}

/// Pure decision for a host-supplied fast override: returns an owned rejection
/// message naming the model, or null when the model offers a fast path. An
/// intrinsically fast model already satisfies the request. Caller frees the
/// returned slice.
fn fastOverrideRejection(
    alloc: Allocator,
    capabilities: model_capabilities.Capabilities,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (capabilities.supports_fast_mode or capabilities.intrinsic_fast) return null;
    return try alloc.print("Fast mode is not available for model \"{f}\"", .{text_utils.terminalSafe(model)});
}

/// Applies a host-supplied ultrafast override before session creation. Unlike
/// fast mode, enabling it requires a verified Gateway catalog capability; a
/// catalog failure cannot silently send an unverified ultrafast request.
fn applyUltrafastOverride(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, ultrafast: bool) !bool {
    if (!ultrafast) {
        state.turn_settings.ultrafast_mode = false;
        return true;
    }
    if (state.provider != .gateway) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    }
    const catalog_provider = catalogProviderFor(state, state.provider) orelse
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode is unavailable for the selected provider");
    const capabilities = try resolveSelectedModelCapabilities(state, catalog_provider);
    if (state.capability_resolver.state == .failed) {
        return writeUltrafastOverrideFailure(state, alloc, msg, "Ultrafast mode requires a verified Gateway model catalog");
    }
    const rejection = try ultrafastOverrideRejection(alloc, state.provider, capabilities, state.selected_model);
    if (rejection) |message| {
        defer alloc.free(message);
        return writeUltrafastOverrideFailure(state, alloc, msg, message);
    }
    state.turn_settings.ultrafast_mode = true;
    return true;
}

fn writeUltrafastOverrideFailure(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message, message: []const u8) !bool {
    try state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
        .data = .{
            .code = "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST",
            .model = state.selected_model,
            .capability = "ultrafast",
        },
    });
    return false;
}

/// Pure capability policy: ultrafast is an opt-in Gateway OpenAI catalog lane.
/// Caller frees a non-null rejection message.
fn ultrafastOverrideRejection(
    alloc: Allocator,
    provider: model_provider.ProviderId,
    capabilities: model_capabilities.Capabilities,
    model: []const u8,
) Allocator.Error!?[]u8 {
    if (model_capabilities.ultrafastSupported(capabilities, provider, model)) return null;
    return try alloc.print("Ultrafast mode is not available for model \"{f}\"", .{text_utils.terminalSafe(model)});
}

/// The answer to a `session/cancel` request that came after a close was
/// taken (`handleUserCancel`). ACP's code for a method aborted by shutdown.
const cancel_not_taken_closing: jsonrpc.RpcError = .{
    .code = ErrorCode.request_cancelled,
    .message = "fx is closing, so it did not cancel the turn; the turn stays open for the next launch",
};

/// The client cancelled the running turn: the session's cancel marker writes
/// the turn's durable cancel mark, off this reader thread, so the next
/// launch never continues it (D108, `RULES.md` R2.1), and the turn stops.
/// Returns whether fx took the cancel.
fn handleUserCancel(state: *ServerState) bool {
    // After a close signal or the end of input, the closer saves the turn
    // open and ends fx, as for `fx ask`'s Ctrl+C: a cancel now would mark or
    // end the turn the close leaves open for the next launch
    // (`tests/tla/recovery/HeadlessClose.tla` LateCancelLoses, CloseResumes).
    if (closer.closeTaken()) {
        debug_trace.logf("acp", "event=cancel_dropped reason=close_taken", .{});
        return false;
    }
    if (state.active_session) |*session| {
        if (state.active_prompt != null) {
            session.cancel_intent.store(true, .seq_cst);
            session.sink.turnCancelling();
            markJournalCancel(state, session);
        }
    }
    handleCancel(state, true);
    return true;
}

/// A libfx session with a host journal records the cancel there before the
/// turn stops, so a load that finds the turn still open ends it as cancelled
/// (D108, `tests/tla/sdk/CancelMark.tla` `CancelledTurnNeverSent`). It goes
/// before the cancel flag is set, so the turn's end comes after it. The
/// write is one notification on the host's pipe, never a disk write. The
/// web core reads no ACP message while a prompt runs, so there the turn
/// writes it as soon as it sees the cancel: its host closed steering
/// (`prompt.zig` `cancelOnHostSteeringClosed`, `takeSteeringBoundary`), or
/// a host tool call came back cancelled (`callHostToolWithSchemaTypes`).
pub fn markJournalCancel(state: *ServerState, session: *ActiveSessionState) void {
    if (session.journal == null) return;
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const journal = if (session.journal) |*value| value else return;
    journal.noteCancelling(state.alloc, session.session_id) catch |err| {
        // The turn still stops; its end, when it comes, is on record.
        debug_trace.logf("session", "event=libfx_journal_cancel_mark_dropped session={s} err={s}", .{ session.session_id, @errorName(err) });
    };
}

fn handleCancel(state: *ServerState, notify_client: bool) void {
    if (state.active_session) |*session| {
        debug_trace.eventf("interrupt", "cancel_requested", .{}, "source=acp active_tool_known=false", .{});
        session.turn_cancel.store(true, .seq_cst);
        session.cancel_flag.store(true, .seq_cst);
        // A prompt waiting for its subagents' reports stops waiting.
        state.worker.nudgeWaiter();
        // So does a prompt waiting for the Token Pass answer.
        if (state.token_pass_run) |*check| check.wakeWaiter();
        // A libfx turn keeps its queued steering until it ends, which hands
        // back what never reached the model.
        if (state.cfg.minimalKernel()) session.steering.cancelForUser(&session.cancel_flag);
    }
    cancelPendingOutbound(state, notify_client);
    clearPendingLegacyUrls(state);
}

pub fn cancelAndReapActivePrompt(state: *ServerState) void {
    handleCancel(state, true);
    reapActivePrompt(state, true);
}

fn handleCloseSession(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Invalid params",
        });
    defer parsed.deinit();
    const requested_id = if (parsed.value == .object)
        if (parsed.value.object.get("sessionId")) |value|
            if (value == .string and value.string.len > 0) value.string else null
        else
            null
    else
        null;
    const session_id = requested_id orelse
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Missing sessionId",
        });
    const active = if (state.active_session) |*session| session else return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Session is not active",
    });
    if (!std.mem.eql(u8, active.session_id, session_id)) {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Session is not active",
        });
    }

    cancelAndReapActivePrompt(state);
    stopSubagentsForSwitch(state);
    closeActiveSession(state) catch |err| {
        debug_trace.logf(
            "session",
            "failed to flush ACP session usage during close session_id={s} err={s}",
            .{ session_id, @errorName(err) },
        );
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to close session cleanly",
        });
    };
    try state.writer.writeResponse(alloc, msg.id, "{}");
}

/// Handles `session/set_config_option`. The `mode` option is modeled in
/// `tests/tla/acp/AcpPermissionModes.tla`, and `fast` and `ultrafast` in
/// `tests/tla/acp/AcpSpeed.tla`.
fn handleSetConfigOption(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Params must be object" });
    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, root)) return;

    const config_id = blk: {
        if (root.object.get("configId")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing configId" });
    };

    const value = blk: {
        if (root.object.get("value")) |v| {
            if (v == .string) break :blk v.string;
        }
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Missing value" });
    };
    // A change is checked against the model's capabilities, so it takes the
    // catalog a setup reply did not wait for first. A provider switch loads
    // the catalog it switches to. EOF or a cancel of the request during the
    // wait answers it as cancelled, and nothing changes. A client without
    // `config_option_update` got the catalog with its setup reply.
    if (state.client_config_option_updates and !std.mem.eql(u8, config_id, "provider")) try refreshModelCatalog(state);

    if (std.mem.eql(u8, config_id, "model")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        session_codec.validateModelPreference(value) catch
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid session model",
            });
        if (comptime !host_target.is_wasm) {
            if (session.provider != .gateway) {
                if (session.provider != .configured) {
                    try refreshModelCatalogForOptions(state);
                    var model_available = false;
                    if (state.capability_resolver.catalogEntries()) |entries| {
                        for (entries) |entry| {
                            if (std.mem.eql(u8, entry.id, value)) {
                                model_available = true;
                                break;
                            }
                        }
                    }
                    if (!model_available) {
                        return state.writer.writeError(alloc, msg.id, .{
                            .code = ErrorCode.invalid_params,
                            .message = "Model is not available for the active provider",
                        });
                    }
                }
                const selected = selectCredentialForProvider(state, session.provider) catch |err| switch (err) {
                    error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_sign_in_required_message,
                    }),
                    error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_session_damaged_message,
                    }),
                    else => return err,
                };
                if (!selected) {
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = missingCredentialMessage(session.provider),
                    });
                }
            }
        }
        // A model change that a PreModelSwitch hook refuses leaves the session on its current model.
        var model_arena = std.heap.ArenaAllocator.init(alloc);
        defer model_arena.deinit();
        const old_model = try model_arena.allocator().dupe(u8, session.model);
        if (!std.mem.eql(u8, old_model, value)) {
            const decision = modelSwitchDecision(state, model_arena.allocator(), alloc, session, old_model, value);
            prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
            if (decision.refusal) |notice| {
                return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            }
        }
        // A subagent's turn reads the session's model route under this lock, from its own copy.
        const speeds_kept: anyerror!bool = blk: {
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.subagent_authority_mutex.unlock(io_mod.getIo());
            if (host_target.is_wasm) {
                const next_model = alloc.dupe(u8, value) catch
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.internal_error,
                        .message = "Failed to update session model",
                    });
                const previous_model = session.model;
                session.model = next_model;
                sessions.commitWasmSession(alloc, session) catch {
                    session.model = previous_model;
                    alloc.free(next_model);
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.internal_error,
                        .message = "Failed to persist session model",
                    });
                };
                alloc.free(previous_model);
            } else commitActiveSessionModel(
                alloc,
                session,
                value,
            ) catch |err| {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = if (err == error.InvalidDurableField)
                        ErrorCode.invalid_params
                    else
                        ErrorCode.internal_error,
                    .message = if (err == error.InvalidDurableField)
                        "Invalid session model"
                    else
                        "Failed to persist session model",
                });
            };
            pointWebSearchAtSession(state);
            break :blk dropUnsupportedSpeeds(state, alloc, msg, session);
        };
        // The write succeeded: the model has changed, so the PostModelSwitch hooks hear of it.
        if (!std.mem.eql(u8, old_model, value)) announceModelSwitch(state, alloc, session, old_model, value);
        if (!try speeds_kept) return;
    } else if (std.mem.eql(u8, config_id, "provider")) {
        const parsed_provider = model_provider.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid provider",
            });
        const target = parsed_provider.bind(state.configured_providers) catch
            return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown or changed configured provider" });
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        if (!target.eql(session.provider)) {
            if (host_target.is_wasm and !hostManagesRoute(state.cfg, target)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Subscription provider switching is unavailable in this WASM runtime",
                });
            }
            var staged_credential: ?credentials.Credential = if (state.cfg.auth_mode == .host_managed)
                null
            else if (hostManagesRoute(state.cfg, target))
                hostManagedCredential()
            else if (target == .gateway and state.cfg.credential_override != null)
                credentials.Credential{
                    .token = try alloc.dupe(u8, state.cfg.credential_override.?),
                    .source = .ai_gateway_api_key,
                }
            else credential: {
                const prepared = auth_runtime.prepareCredential(
                    alloc,
                    state.cfg.gateway_provider.oauth_transport,
                    state.cfg.secret_store,
                    target,
                    if (target == .gateway) state.gateway_source_preference else null,
                ) catch |err| switch (err) {
                    error.GoogleSignInRequired => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_sign_in_required_message,
                    }),
                    error.GoogleSessionDamaged => return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = credentials.google_session_damaged_message,
                    }),
                    else => return err,
                };
                break :credential prepared orelse
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = missingCredentialMessage(target),
                    });
            };
            defer if (staged_credential) |*credential| credential.deinit(alloc);
            if (staged_credential) |credential| if (!model_provider.authorizesCredential(target, credential.source)) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Credential cannot authorize the selected provider",
                });
            };
            const catalog_provider = catalogProviderFor(state, target) orelse
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Selected provider is unavailable in this host",
                });
            const access: credentials.CatalogAccess = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredentialAndAccount(
                    staged_credential.?.source,
                    staged_credential.?.token,
                    staged_credential.?.gatewayTeam(),
                    staged_credential.?.accountId(),
                );
            // Provider selection is independent of earlier prompt cancellation.
            var catalog_cancel_flag = std.atomic.Value(bool).init(false);
            const fetched = try catalog_provider.fetch(alloc, .{
                .access = access,
                .endpoint = state.cfg.gateway_models_path,
                .cancel_flag = &catalog_cancel_flag,
                .view = .picker,
            });
            var catalog = switch (fetched) {
                .catalog => |catalog| catalog,
                .failure => |failure| {
                    debug_trace.logf("provider", "acp catalog rejected provider={t} category={t} http_status={d}", .{ target, failure.category, if (failure.http_status) |code| @backingInt(code) else 0 });
                    const message = try catalog_failure_text.reason(alloc, target, failure, .{
                        .surface = .acp,
                        .source = if (state.cfg.auth_mode == .host_managed) .host_managed else staged_credential.?.source,
                    });
                    defer alloc.free(message);
                    return state.writer.writeError(alloc, msg.id, .{
                        .code = ErrorCode.invalid_request,
                        .message = message,
                    });
                },
            };
            defer model_catalog.freeModelCatalog(alloc, &catalog);
            if (target != .configured and catalog.items.len == 0) {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.invalid_request,
                    .message = "Provider returned no supported models",
                });
            }
            var settings = if (state.cfg.home_override) |home|
                try config_runtime.loadMergedSettingsFromHome(alloc, home, state.workspace_root)
            else
                try config_runtime.loadMergedSettings(alloc, state.workspace_root);
            defer settings.deinit(alloc);
            const saved_model = settings.models.get(target);
            var selected_model = if (target == .configured)
                saved_model orelse return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_request, .message = "Configure a model for the selected provider" })
            else
                catalog.items[0].id;
            if (target != .configured) if (saved_model) |saved| {
                for (catalog.items) |entry| {
                    if (std.mem.eql(u8, entry.id, saved)) {
                        selected_model = entry.id;
                        break;
                    }
                }
            };
            // A subagent's turn copies the session's model route under this lock when it starts,
            // so what the switch frees here is nobody's but the server's.
            state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
            defer state.subagent_authority_mutex.unlock(io_mod.getIo());
            commitActiveSessionProvider(
                alloc,
                session,
                target,
                selected_model,
            ) catch {
                return state.writer.writeError(alloc, msg.id, .{
                    .code = ErrorCode.internal_error,
                    .message = "Failed to persist session provider",
                });
            };
            state.capability_resolver.adoptOwnedCatalog(alloc, catalog_provider, access, &catalog);
            if (staged_credential) |*credential| {
                adoptServerCredential(state, credential);
            } else {
                state.credential_source = .host_managed;
                session.credential_source = .host_managed;
                session.api_key = &.{};
                session.account_id = null;
            }
            pointWebSearchAtSession(state);
            if (!try dropUnsupportedSpeeds(state, alloc, msg, session)) return;
        }
    } else if (std.mem.eql(u8, config_id, "mode")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        if (!try selectSessionMode(state, alloc, msg, session, value)) return;
    } else if (std.mem.eql(u8, config_id, "ultrafast")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const ultrafast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Ultrafast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .ultrafast_mode, ultrafast)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionUltrafast(state, alloc, msg, session, ultrafast)) return;
    } else if (std.mem.eql(u8, config_id, "fast")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const fast = parseConfigBool(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Fast mode must be true or false",
            });
        if (!try speedChangeAllowed(state, alloc, msg, session, .fast_mode, fast)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        if (!try applyActiveSessionFast(state, alloc, msg, session, fast)) return;
    } else if (std.mem.eql(u8, config_id, "effort")) {
        const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_request,
            .message = "No active session",
        });
        const effort = types.ReasoningEffort.parse(value) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Invalid reasoning effort",
            });
        const config = sessions.effortConfigState(state) orelse
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is unavailable for the active model",
            });
        if (!sessions.effortSupportedBy(config.efforts, effort)) {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.invalid_params,
                .message = "Reasoning effort is not available for the active model",
            });
        }
        if (!try effortChangeAllowed(state, alloc, msg, session, effort)) return;
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        commitActiveSessionEffort(alloc, session, effort) catch {
            return state.writer.writeError(alloc, msg.id, .{
                .code = ErrorCode.internal_error,
                .message = "Failed to persist session effort",
            });
        };
    } else {
        return state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = "Unknown config option",
        });
    }

    try refreshModelCatalogForOptions(state);
    var options: std.Io.Writer.Allocating = .init(alloc);
    defer options.deinit();
    try sessions.writeConfigOptions(&options.writer, state, sessions.activeConfigChoice(state));

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.writeAll("{\"configOptions\":");
    try out.writer.writeAll(options.writer.buffered());
    try out.writer.writeAll("}");
    try state.writer.writeResponse(alloc, msg.id, out.writer.buffered());
    catalog_update.noteSent(state, options.writer.buffered());
}

/// Loads the catalog when it is due, before a reply that lists its models. A
/// due load whose request cannot connect gives up after
/// `gateway_provider.catalog_connect_wait_ms` and keeps the catalog fx
/// already has (`CapabilityResolver.refreshWithin`), so a dead network does
/// not hold up the reply, or the prompt sent after it, for the 20 to 30
/// seconds its DNS lookup or connect takes to fail. EOF or a cancel of the
/// request gives up the wait the same way: the request has done its work,
/// such as opening a chat, so its reply goes out with the catalog fx has.
pub fn refreshModelCatalogForOptions(state: *ServerState) !void {
    refreshModelCatalog(state) catch |err| switch (err) {
        error.Cancelled => {},
    };
}

/// `refreshModelCatalogForOptions` for a request that has not done its work
/// yet, such as a `session/set_config_option` that checks its change against
/// the catalog: EOF or a cancel of the request returns `error.Cancelled`, and
/// the request is answered as cancelled.
fn refreshModelCatalog(state: *ServerState) model_capabilities.ResolveError!void {
    if (comptime host_target.is_wasm) return;
    if (state.cfg.minimalKernel()) return;
    // Not the session's own cancel flag: restoring the same session can leave
    // it set.
    var watch = inputWatch(state);
    const request = sessionCatalogRequest(state, &watch.cancelled) orelse return;
    std.debug.assert(state.active_prompt == null);
    // A refresh replaces the catalog's entries. A working subagent reads its
    // own copy of the catalog (`ModelRoute` in prompt.zig), so a refresh frees
    // nothing it reads. The refresh is skipped while a subagent works, so that
    // a reload and a model option leave the catalog as it is for the run. It
    // is not run again when the subagent ends: a refresh that was due stays
    // due, and the next call that finds no subagent working makes it. A
    // switch of the provider, which must replace the catalog, does it under
    // `subagent_authority_mutex` in `handleSetConfigOption`.
    if (!mayRefreshCatalog(state)) {
        debug_trace.logf("acp", "event=model_catalog_refresh_skipped session={s} reason=subagents_working", .{request.session_id});
        return;
    }
    if (state.capability_resolver.refreshDue(request.provider, request.input.access)) watch.start();
    defer watch.stop();
    state.capability_resolver.refreshWithin(state.alloc, request.provider, request.input, gateway_provider.catalog_connect_wait_ms) catch |err| switch (err) {
        error.Cancelled => {
            debug_trace.logf("acp", "event=model_catalog_refresh_cancelled session={s}", .{request.session_id});
            return error.Cancelled;
        },
    };
}

/// The active session's catalog request: its provider's catalog and its
/// credential. Null where no catalog lists models: the web core, the minimal
/// kernel, no active session, or a provider without a catalog.
pub const CatalogRequest = struct {
    session_id: []const u8,
    provider: model_catalog.Provider,
    input: model_catalog.FetchInput,
};

pub fn sessionCatalogRequest(state: *const ServerState, cancel_flag: ?*std.atomic.Value(bool)) ?CatalogRequest {
    if (comptime host_target.is_wasm) return null;
    if (state.cfg.minimalKernel()) return null;
    const active = if (state.active_session) |*session| session else return null;
    const provider = catalogProviderFor(state, active.provider) orelse return null;
    return .{
        .session_id = active.session_id,
        .provider = provider,
        .input = .{
            .access = if (state.cfg.auth_mode == .host_managed)
                .host_managed
            else
                credentials.catalogAccessForCredentialAndAccount(
                    active.credential_source,
                    active.api_key,
                    state.gateway_team,
                    active.account_id,
                ),
            .endpoint = state.cfg.gateway_models_path,
            .cancel_flag = cancel_flag,
        },
    };
}

/// Whether the server's catalog may change now: not while a subagent works,
/// as `refreshModelCatalogForOptions` says.
pub fn mayRefreshCatalog(state: *const ServerState) bool {
    // libfx starts no subagent host, and its build leaves the check out.
    if (!state.cfg.allowsNativeTools()) return true;
    const subagents = state.subagent_host orelse return true;
    return subagents.quiet();
}

fn commitActiveSessionProvider(
    alloc: Allocator,
    session: *ActiveSessionState,
    provider: model_provider.ProviderId,
    model: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    const staged_model = try alloc.dupe(u8, model);
    errdefer alloc.free(staged_model);
    if (!session.sink.keeps(.preferences)) return error.SessionPersistenceUnavailable;
    try setStoredPreferences(alloc, session, provider, model, session.turn_settings.effort);
    alloc.free(session.model);
    session.model = staged_model;
    session.provider = provider;
}

/// The store keeps a session's preferences as one value, so every change
/// writes the whole set.
fn setStoredPreferences(
    alloc: Allocator,
    session: *const ActiveSessionState,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: types.ReasoningEffort,
) !void {
    var durable = try session.sink.currentPreferences(alloc);
    defer durable.deinit(alloc);
    try session.sink.preferencesChanged(.{
        .provider = provider,
        .model = @constCast(model),
        .effort = effort,
        .fast_mode = session.turn_settings.fast_mode,
        .ultrafast_mode = durable.ultrafast_mode,
    });
}

fn commitActiveSessionModel(
    alloc: Allocator,
    session: *ActiveSessionState,
    value: []const u8,
) !void {
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (session.sink.keeps(.preferences)) {
        const staged_model = try alloc.dupe(u8, value);
        errdefer alloc.free(staged_model);
        try setStoredPreferences(alloc, session, session.provider, value, session.turn_settings.effort);
        alloc.free(session.model);
        session.model = staged_model;
        return;
    }
    return error.SessionPersistenceUnavailable;
}

fn commitActiveSessionEffort(
    alloc: Allocator,
    session: *ActiveSessionState,
    effort: types.ReasoningEffort,
) !void {
    if (host_target.is_wasm) {
        const previous = session.turn_settings.effort;
        session.turn_settings.effort = effort;
        sessions.commitWasmSession(alloc, session) catch |err| {
            session.turn_settings.effort = previous;
            return err;
        };
        return;
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.preferences)) return error.SessionPersistenceUnavailable;
    try setStoredPreferences(alloc, session, session.provider, session.model, effort);
    session.turn_settings.effort = effort;
}

fn parseConfigBool(value: []const u8) ?bool {
    if (std.mem.eql(u8, value, "true")) return true;
    if (std.mem.eql(u8, value, "false")) return false;
    return null;
}

/// Applies a strict ultrafast-mode transition to the active session. Every
/// enabled request is admitted against its current provider/model capability.
fn applyActiveSessionUltrafast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    ultrafast: bool,
) !bool {
    if (ultrafast) {
        if (!try requireUltrafastSupport(state, alloc, msg, session)) return false;
        // Fast and Ultrafast are exclusive, as in the CLI.
        if (session.turn_settings.fast_mode and !try storeSessionFast(state, alloc, msg, session, false)) return false;
    }
    return storeSessionUltrafast(state, alloc, msg, session, ultrafast);
}

/// Writes the model's error and returns false when the active model has no Ultrafast lane; true otherwise.
fn requireUltrafastSupport(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    const bundle = state.cfg.provider_set.select(session.provider);
    const capabilities = state.capability_resolver.available(
        session.model,
        bundle.fallbackModelCapabilities(session.model),
    );
    const rejection = try ultrafastOverrideRejection(alloc, session.provider, capabilities, session.model);
    if (rejection) |message| {
        defer alloc.free(message);
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.invalid_params,
            .message = message,
            .data = .{
                .code = "LIBFX_MODEL_UNSUPPORTED_ULTRAFAST",
                .model = session.model,
                .capability = "ultrafast",
            },
        });
        return false;
    }
    return true;
}

/// Saves the session's ultrafast preference without admission checks.
/// Returns false after writing the error response.
fn storeSessionUltrafast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    ultrafast: bool,
) !bool {
    if (state.cfg.minimalKernel() and !session.sink.keeps(.preferences) and session.wasm_state == null) {
        session.turn_settings.ultrafast_mode = ultrafast;
        return true;
    }
    commitActiveSessionUltrafast(alloc, session, ultrafast) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session ultrafast preference",
        });
        return false;
    };
    return true;
}

/// Applies a Fast-mode transition to the active session, mirroring the CLI's
/// `/fast`: enabling requires the model's Fast lane and turns Ultrafast off;
/// disabling always succeeds. Returns false after writing the error response.
fn applyActiveSessionFast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    fast: bool,
) !bool {
    if (fast) {
        if (!try requireFastSupport(state, alloc, msg, session)) return false;
        if (session.turn_settings.ultrafast_mode and !try storeSessionUltrafast(state, alloc, msg, session, false)) return false;
    }
    return storeSessionFast(state, alloc, msg, session, fast);
}

/// Writes the model's error and returns false when the active model has no Fast lane; true otherwise.
fn requireFastSupport(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    if (activeSessionCapabilities(state, session).supports_fast_mode) return true;
    const message = try alloc.print("Fast mode is not available for model \"{s}\"", .{session.model});
    defer alloc.free(message);
    try state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = message,
        .data = .{
            .code = "LIBFX_MODEL_UNSUPPORTED_FAST",
            .model = session.model,
            .capability = "fast",
        },
    });
    return false;
}

/// Saves the session's fast preference without admission checks.
/// Returns false after writing the error response.
fn storeSessionFast(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    fast: bool,
) !bool {
    if (state.cfg.minimalKernel() and !session.sink.keeps(.preferences) and session.wasm_state == null) {
        session.turn_settings.fast_mode = fast;
        return true;
    }
    commitActiveSessionFast(alloc, session, fast) catch {
        try state.writer.writeError(alloc, msg.id, .{
            .code = ErrorCode.internal_error,
            .message = "Failed to persist session fast preference",
        });
        return false;
    };
    return true;
}

fn commitActiveSessionFast(alloc: Allocator, session: *ActiveSessionState, fast: bool) !void {
    if (host_target.is_wasm) {
        const previous = session.turn_settings.fast_mode;
        session.turn_settings.fast_mode = fast;
        sessions.commitWasmSession(alloc, session) catch |err| {
            session.turn_settings.fast_mode = previous;
            return err;
        };
        return;
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.preferences)) return error.SessionPersistenceUnavailable;
    var preferences = try session.sink.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    preferences.fast_mode = fast;
    try session.sink.preferencesChanged(preferences);
    session.turn_settings.fast_mode = fast;
}

fn activeSessionCapabilities(state: *ServerState, session: *const ActiveSessionState) model_capabilities.Capabilities {
    const bundle = state.cfg.provider_set.select(session.provider);
    return state.capability_resolver.available(session.model, bundle.fallbackModelCapabilities(session.model));
}

const SessionSpeed = struct {
    fast: bool,
    ultrafast: bool,
};

/// Pure policy: the lanes a session keeps after switching to `model` with
/// `capabilities` under `provider`. Ultrafast follows `model_capabilities.ultrafastSupported`.
fn speedSupportedBy(
    speed: SessionSpeed,
    provider: model_provider.ProviderId,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) SessionSpeed {
    return .{
        .fast = speed.fast and capabilities.supports_fast_mode,
        .ultrafast = speed.ultrafast and model_capabilities.ultrafastSupported(capabilities, provider, model),
    };
}

/// After a model or provider switch, turns off any lane the new model lacks,
/// like the CLI model picker. A hidden lane would otherwise stay on: Ultrafast
/// would fail the next prompt and Fast would return on a later switch back.
/// Returns false after writing the error response.
fn dropUnsupportedSpeeds(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
) !bool {
    // The model switch's PreModelSwitch check already decided this change, so it asks no ConfigChange of its own.
    const kept = speedSupportedBy(
        .{ .fast = session.turn_settings.fast_mode, .ultrafast = session.turn_settings.ultrafast_mode },
        session.provider,
        session.model,
        activeSessionCapabilities(state, session),
    );
    if (session.turn_settings.ultrafast_mode and !kept.ultrafast) {
        debug_trace.logf("acp", "ultrafast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionUltrafast(state, alloc, msg, session, false)) return false;
    }
    if (session.turn_settings.fast_mode and !kept.fast) {
        debug_trace.logf("acp", "fast mode turned off: model={s} does not offer it", .{session.model});
        if (!try storeSessionFast(state, alloc, msg, session, false)) return false;
    }
    return true;
}

fn commitActiveSessionUltrafast(
    alloc: Allocator,
    session: *ActiveSessionState,
    ultrafast: bool,
) !void {
    if (comptime host_target.is_wasm) {
        return sessions.commitWasmUltrafastPreference(alloc, session, ultrafast);
    }
    session.session_write_mutex.lockUncancelable(io_mod.getIo());
    defer session.session_write_mutex.unlock(io_mod.getIo());
    if (!session.sink.keeps(.preferences)) return error.SessionPersistenceUnavailable;
    var preferences = try session.sink.currentPreferences(alloc);
    defer preferences.deinit(alloc);
    preferences.ultrafast_mode = ultrafast;
    try session.sink.preferencesChanged(preferences);
    session.turn_settings.ultrafast_mode = ultrafast;
}

/// Handles the older `session/set_mode`, modeled with the `mode` option in
/// `tests/tla/acp/AcpPermissionModes.tla`.
fn handleSetMode(state: *ServerState, alloc: Allocator, msg: *jsonrpc.Message) !void {
    const params = msg.params_raw orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing params",
    });

    const parsed = std.json.parseFromSlice(std.json.Value, alloc, params, .{}) catch
        return state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Invalid params" });
    defer parsed.deinit();

    if (!try requireParsedActiveSessionTarget(state, alloc, msg.id, parsed.value)) return;

    const mode_id = modeId: {
        if (parsed.value != .object) break :modeId null;
        const value = parsed.value.object.get("modeId") orelse break :modeId null;
        break :modeId if (value == .string) value.string else null;
    } orelse return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_params,
        .message = "Missing modeId",
    });
    const session = if (state.active_session) |*active| active else return state.writer.writeError(alloc, msg.id, .{
        .code = ErrorCode.invalid_request,
        .message = "No active session",
    });
    if (!try selectSessionMode(state, alloc, msg, session, mode_id)) return;

    try state.writer.writeResponse(alloc, msg.id, "null");
}

/// Switches the session to a registered mode. Returns null and leaves the
/// session unchanged when `id` is not registered.
pub fn applySessionMode(registry: mode_registry.Registry, session: *ActiveSessionState, id: []const u8) ?*const mode_registry.ModeSpec {
    const mode = registry.lookup(id) orelse return null;
    session.mode = mode.id;
    session.permission_mode = mode.permission_mode;
    return mode;
}

/// The lifecycle for a setting or model change on `session`, built the way a turn builds its own.
pub fn connectionLifecycle(state: *ServerState, session: *ActiveSessionState, alloc: Allocator) runtime_lifecycle.LifecycleContext {
    return .{
        .view = state.lifecycle_view,
        .scope = .{
            .kind = .acp,
            .workspace_root = session.workspace_root,
            .session_id = session.session_id,
        },
        .outcome_allocator = alloc,
        .user_hooks = state.hooksRuntime(),
        .trust_required = true,
        .libfx = state.cfg.minimalKernel(),
    };
}

/// What the PreModelSwitch hooks decided for a model change on this connection, with their notices.
/// Both live in `arena`. Wasm runs no hooks.
fn modelSwitchDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    old_model: []const u8,
    new_model: []const u8,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.preModelSwitch(connectionLifecycle(state, session, alloc), arena, old_model, new_model);
}

/// Tells the PostModelSwitch hooks that a model change on this connection was made.
fn announceModelSwitch(state: *ServerState, alloc: Allocator, session: *ActiveSessionState, old_model: []const u8, new_model: []const u8) void {
    if (comptime host_target.is_wasm) return;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const notices = runtime_user_hooks.postModelSwitch(connectionLifecycle(state, session, alloc), arena_state.allocator(), old_model, new_model);
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, notices);
}

/// What the ConfigChange hooks decided for a permission-mode change on this connection, with their
/// notices. Both live in `arena`. Wasm runs no hooks.
fn permissionModeDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    old: types.PermissionMode,
    new: types.PermissionMode,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.configChange(
        connectionLifecycle(state, session, alloc),
        arena,
        "permissions",
        "permission_mode",
        permissions.permissionModeLabel(old),
        permissions.permissionModeLabel(new),
    );
}

/// The ConfigChange fields of one setting change, as the hook receives them.
const SettingHookFields = struct {
    source: []const u8,
    key: []const u8,
    old_value: []const u8,
    new_value: []const u8,
};

/// The ConfigChange fields of a Fast or Ultrafast change, the same ones the TUI sends: the
/// `setting_change.onOffSettingChange`, with the setting's enum name as the key.
fn speedHookFields(setting: settings_catalog.SettingId, enabled: bool) SettingHookFields {
    const change = setting_change.onOffSettingChange(setting, enabled);
    return .{
        .source = change.source,
        .key = @tagName(change.setting),
        .old_value = change.old_value,
        .new_value = change.new_value,
    };
}

/// What the ConfigChange hooks decided for a setting change on this connection, with their notices.
/// Both live in `arena`. Wasm runs no hooks.
fn settingChangeDecision(
    state: *ServerState,
    arena: Allocator,
    alloc: Allocator,
    session: *ActiveSessionState,
    fields: SettingHookFields,
) runtime_user_hooks.ChangeDecision {
    if (comptime host_target.is_wasm) return .{};
    return runtime_user_hooks.configChange(
        connectionLifecycle(state, session, alloc),
        arena,
        fields.source,
        fields.key,
        fields.old_value,
        fields.new_value,
    );
}

fn speedValue(session: *const ActiveSessionState, setting: settings_catalog.SettingId) bool {
    return switch (setting) {
        .fast_mode => session.turn_settings.fast_mode,
        .ultrafast_mode => session.turn_settings.ultrafast_mode,
        else => unreachable,
    };
}

/// Asks the ConfigChange hooks before a Fast or Ultrafast change, as the TUI does. A value the
/// session already has asks nothing. Turning a lane on first needs the model's support, as in the
/// TUI. Writes the refusal and returns false when a hook refused the change, which then stays as it
/// was. The hook runs outside the authority mutex, so a slow hook never holds it.
fn speedChangeAllowed(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    setting: settings_catalog.SettingId,
    enabled: bool,
) !bool {
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk speedValue(session, setting);
    };
    if (enabled == current) return true;
    if (enabled and !try speedSupported(state, alloc, msg, session, setting)) return false;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const decision = settingChangeDecision(state, arena_state.allocator(), alloc, session, speedHookFields(setting, enabled));
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
    if (decision.refusal) |notice| {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
        return false;
    }
    return true;
}

/// Whether the active model can turn the lane on. Writes the model's error and returns false when not.
fn speedSupported(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    setting: settings_catalog.SettingId,
) !bool {
    return switch (setting) {
        .fast_mode => requireFastSupport(state, alloc, msg, session),
        .ultrafast_mode => requireUltrafastSupport(state, alloc, msg, session),
        else => unreachable,
    };
}

/// The ConfigChange fields of an effort change, the same ones the TUI sends: source "effort", the
/// setting's enum name as the key, and the labels of the old and new effort.
fn effortHookFields(old_label: []const u8, new_label: []const u8) SettingHookFields {
    return .{
        .source = settings_catalog.effort_change_source,
        .key = @tagName(settings_catalog.SettingId.effort),
        .old_value = old_label,
        .new_value = new_label,
    };
}

/// Asks the ConfigChange hooks before an effort change, as the TUI does. An effort with the same label
/// as the session's asks nothing. The model's support check runs first, as in the TUI. Writes the
/// refusal and returns false when a hook refused the change, which then stays as it was. Like
/// speedChangeAllowed, the value is read under the authority mutex, and the hook runs outside it.
fn effortChangeAllowed(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    effort: types.ReasoningEffort,
) !bool {
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.turn_settings.effort;
    };
    if (std.mem.eql(u8, effort.label(), current.label())) return true;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const decision = settingChangeDecision(
        state,
        arena_state.allocator(),
        alloc,
        session,
        effortHookFields(current.label(), effort.label()),
    );
    prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
    if (decision.refusal) |notice| {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
        return false;
    }
    return true;
}

/// Applies a client's mode choice to the active session and saves it as the
/// profile's permission mode, like the CLI's /permissions. Writes an error
/// and returns false for a mode the registry does not list.
fn selectSessionMode(
    state: *ServerState,
    alloc: Allocator,
    msg: *jsonrpc.Message,
    session: *ActiveSessionState,
    id: []const u8,
) !bool {
    // Naming the mode changes nothing, so an unknown or refused mode leaves the session as it was.
    const spec = state.cfg.mode_registry.lookup(id) orelse {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown mode" });
        return false;
    };
    // The hook runs outside the authority mutex, so a slow hook never holds it.
    const current = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk session.permission_mode;
    };
    if (spec.permission_mode != current) {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const decision = permissionModeDecision(state, arena_state.allocator(), alloc, session, current, spec.permission_mode);
        prompt_handler.sendSettingsHookNotices(state, alloc, session.session_id, decision.notices);
        if (decision.refusal) |notice| {
            try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = notice });
            return false;
        }
    }
    const applied = blk: {
        state.subagent_authority_mutex.lockUncancelable(io_mod.getIo());
        defer state.subagent_authority_mutex.unlock(io_mod.getIo());
        break :blk applySessionMode(state.cfg.mode_registry, session, id);
    };
    const mode = applied orelse {
        try state.writer.writeError(alloc, msg.id, .{ .code = ErrorCode.invalid_params, .message = "Unknown mode" });
        return false;
    };
    saveSessionPermissionMode(state, alloc, mode.permission_mode);
    return true;
}

/// Saves a chosen permission mode to the profile so new sessions, here and
/// in other fx processes, start in it. Hosts without a profile keep it for
/// this process only.
fn saveSessionPermissionMode(state: *ServerState, alloc: Allocator, mode: types.PermissionMode) void {
    state.permission_mode = mode;
    if (comptime !host_target.is_wasm) {
        if (state.cfg.minimalKernel()) return;
        const label = permissions.permissionModeLabel(mode);
        const home = state.cfg.home_override orelse io_mod.homeDir() orelse {
            debug_trace.logf("acp", "permission_mode_save_failed mode={s} err=HomeNotSet", .{label});
            return;
        };
        var attempt = config_runtime.attemptUserPreferencesInHome(alloc, home, .{ .permission_mode = mode });
        defer attempt.deinit(alloc);
        switch (attempt) {
            .outcome => |outcome| debug_trace.logf("acp", "permission_mode_saved mode={s} outcome={s}", .{ label, @tagName(outcome) }),
            .failure => |failure| debug_trace.logf("acp", "permission_mode_save_failed mode={s} err={s}", .{ label, @errorName(failure.err) }),
        }
    }
}

/// The mode a session starts in and the permission mode it enforces.
pub const StartingMode = struct {
    id: []const u8,
    permission_mode: types.PermissionMode,
};

/// Reads the saved permission mode as it is now, so a running process
/// follows a mode another fx process saved, and returns the registered mode
/// that applies it, or the default mode when none does.
pub fn loadStartingMode(state: *ServerState, alloc: Allocator) StartingMode {
    if (comptime !host_target.is_wasm) {
        if (!state.cfg.minimalKernel() and state.workspace_root.len > 0) {
            if (startup_state.loadSavedPermissionMode(alloc, state.cfg.home_override, state.workspace_root)) |saved| {
                state.permission_mode = saved;
            } else |err| {
                debug_trace.logf("acp", "permission_mode_reload_failed kept={s} err={s}", .{
                    permissions.permissionModeLabel(state.permission_mode),
                    @errorName(err),
                });
            }
        }
    }
    // `fx acp --permission-mode` beats the saved mode, as FX_PERMISSION_MODE does.
    if (state.cfg.permission_override) |mode| state.permission_mode = mode;
    return .{
        .id = state.cfg.mode_registry.startingModeId(state.permission_mode),
        .permission_mode = state.permission_mode,
    };
}
