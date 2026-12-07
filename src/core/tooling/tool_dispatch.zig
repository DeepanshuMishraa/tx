const std = @import("std");
const lexical_relevance = @import("../shared/lexical_relevance.zig");
const observation = @import("../agent/runtime/observation.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const command_admission = @import("../permissions/command_admission.zig");
const sandbox_policy = @import("../runner/runner.zig");
const core_permissions = @import("../permissions/permissions.zig");
const core_types = @import("../shared/types.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const command_environment = @import("../execution/command_environment.zig");
const child_env = @import("../child_env/child_env.zig");
const file_mutation_contract = @import("file_mutation_contract.zig");
const message = @import("../shared/message.zig");
const model_context_encoding = @import("../shared/model_context_encoding.zig");
const mod_registry = @import("../mods/registry.zig");
const permission_gate = @import("../permissions/permission_gate.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const read_tracker_mod = @import("../workspace/read_tracker.zig");
const session_child_store = @import("../session/session_child_store.zig");
const command_replay_store = @import("../session/command_replay_store.zig");
const command_runner = @import("../execution/command_runner.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const monitor = @import("../monitor/monitor.zig");
const subagent_tool_provider = @import("../subagent/tool_provider.zig");
const text_utils = @import("../shared/text_utils.zig");
const web_fetch_runtime = @import("web_fetch_runtime.zig");
const web_fetch_artifacts = @import("../session/web_fetch_artifacts.zig");
const model_tool_schema = @import("model_tool_schema.zig");
const host = @import("../hosts/host.zig");
const tool_result_errors = @import("tool_result_errors.zig");
const tool_result_limits = @import("tool_result_limits.zig");
const tool_mcp_runtime = @import("tool_mcp_runtime.zig");
const mcp_call_capability = @import("mcp_call_capability.zig");
const web_search_contract = @import("web_search_contract.zig");
const context_limits = @import("../config/context_limits.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const terminal_client_runtime = @import("../terminal/client.zig");
const terminal_contracts = @import("../terminal/contracts.zig");
const tool_args = @import("tool_args.zig");
const tool_presentation = @import("tool_presentation.zig");
const result_commit = @import("result_commit.zig");

const Allocator = std.mem.Allocator;

/// Backs the scratch of a helper that has no `DispatchContext.scratch_allocator`,
/// such as a presentation helper's argument parse or the startup-file check
/// of a finished call. Its callers often hold only the turn's arena, which
/// frees nothing until the turn ends; this one frees when the helper returns,
/// and is thread-safe. Tests use the leak-checking allocator.
pub const presentation_scratch_allocator: Allocator = if (@import("builtin").is_test)
    std.testing.allocator
else
    std.heap.c_allocator;

pub const default_ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};
pub const default_max_list_entries: usize = 100;
pub const default_max_read_file_bytes: usize = 50 * 1024;
pub const default_max_read_file_lines: usize = 400;
pub const default_max_read_file_line_len: usize = 2000;

pub const web_search_unavailable_message = "web_search is unavailable: no local runtime with a configured Gateway transport policy is installed";
pub const terminal_unavailable_message =
    "{\"error\":{\"tool\":\"shell\",\"code\":\"unsupported_host\",\"retryable\":false}}";
const terminal_saved_session_required_message =
    "TTY shell actions require a saved fx session.";
const terminal_saved_session_required_suggestion =
    "Use shell.run with tty=false, or rerun without --no-save.";

pub const ToolCapabilities = struct {
    web_search_runtime_ready: bool = false,
    terminal: host.TerminalSupport = .unsupported,

    pub fn for_host(host_capabilities: host.Capabilities) ToolCapabilities {
        return .{ .terminal = host_capabilities.terminal };
    }

    pub fn terminalAvailable(self: ToolCapabilities) bool {
        return self.terminal.isSupported();
    }
};

pub const WebSearchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebSearchProgress) void;
pub const WebFetchProgressFn = *const fn (*anyopaque, []const u8, core_types.WebFetchProgress) void;

pub const WebSearchBackendFn = *const fn (
    *anyopaque,
    DispatchContext,
    web_search_contract.Request,
) anyerror!web_search_contract.ExecutionOutput;

pub const WebSearchBackend = struct {
    ctx: *anyopaque,
    execute_fn: WebSearchBackendFn,

    pub fn execute(
        self: WebSearchBackend,
        ctx: DispatchContext,
        request: web_search_contract.Request,
    ) !web_search_contract.ExecutionOutput {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

pub const VisionProviderFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    ToolInput,
) DispatchError!ToolResult;

pub const VisionProvider = struct {
    ctx: ?*anyopaque = null,
    execute_fn: VisionProviderFn,

    pub fn execute(
        self: VisionProvider,
        ctx: DispatchContext,
        input: ToolInput,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, input);
    }
};

pub const ContextNoticeSinkFn = *const fn (?*anyopaque, []const u8) error{OutOfMemory}!void;

/// Erased, owned typed input decoded by a concrete tool.
pub const ToolInput = struct {
    ptr: *anyopaque,
    deinit_fn: *const fn (ptr: *anyopaque, alloc: Allocator) void,

    /// Casts the erased input back to the tool's concrete input type.
    pub fn as(self: ToolInput, comptime T: type) *T {
        return @ptrCast(@alignCast(self.ptr));
    }

    /// Frees the concrete input through the tool-provided destructor.
    pub fn deinit(self: ToolInput, alloc: Allocator) void {
        self.deinit_fn(self.ptr, alloc);
    }
};

/// Owned success or failure text returned by a tool call.
pub const ToolResult = union(enum) {
    success: []u8,
    failure: []u8,
    rich: struct { text: []u8, images: []core_types.ToolImage, is_error: bool = false },

    /// Frees the owned result text and media.
    pub fn deinit(self: ToolResult, alloc: Allocator) void {
        switch (self) {
            .success => |body| alloc.free(body),
            .failure => |body| alloc.free(body),
            .rich => |content| {
                alloc.free(content.text);
                core_types.freeToolImages(alloc, content.images);
            },
        }
    }

    pub fn intoAuthorized(self: ToolResult) AuthorizedDispatchResult {
        return switch (self) {
            .success => |body| .{ .status = .success, .body = body },
            .failure => |body| .{ .status = .failure, .body = body },
            .rich => |content| .{ .status = if (content.is_error) .failure else .success, .body = content.text, .images = content.images },
        };
    }
};

pub const ModelContentKind = enum { ordinary, complete_skill };

/// Arguments: context, allocator, tool name, the model's call id, arguments
/// JSON, result limit, and cancel flag.
pub const HostToolProviderFn = *const fn (
    *anyopaque,
    Allocator,
    []const u8,
    []const u8,
    []const u8,
    usize,
    ?*std.atomic.Value(bool),
) DispatchError!ToolResult;

pub const HostToolProvider = struct {
    context: *anyopaque,
    call_fn: HostToolProviderFn,

    pub fn call(
        self: HostToolProvider,
        alloc: Allocator,
        name: []const u8,
        call_id: []const u8,
        arguments_json: []const u8,
        max_result_bytes: usize,
        cancel_flag: ?*std.atomic.Value(bool),
    ) DispatchError!ToolResult {
        return self.call_fn(
            self.context,
            alloc,
            name,
            call_id,
            arguments_json,
            max_result_bytes,
            cancel_flag,
        );
    }
};

/// Result of decoding a raw JSON argument buffer into a typed input.
pub const DecodeResult = union(enum) {
    input: ToolInput,
    failure: []u8,
};

/// Errors that stop local dispatch before a model-recoverable result is built.
pub const DispatchError = std.json.ParseError(std.json.Scanner) || error{
    OutOfMemory,
    InvalidToolArguments,
    InvalidPath,
    FileNotFound,
    HomeNotSet,
    PathOutsideWorkspace,
    WorkspaceUnavailable,
    Cancelled,
    /// The terminal hung up at an MCP question the call asked (R2.5). The turn ends.
    TerminalHungUp,
};

/// Core-owned execution backend used by the registered run_command callback.
pub const RunCommandRequest = struct {
    command: []const u8,
    resolved_cwd: []const u8,
    environment: command_environment.Environment,
    timeout_ms: u64,
};

pub const RunCommandBackendFn = *const fn (
    ?*anyopaque,
    DispatchContext,
    RunCommandRequest,
) DispatchError!ToolResult;

pub const RunCommandBackend = struct {
    ctx: ?*anyopaque = null,
    execute_fn: RunCommandBackendFn,

    pub fn execute(
        self: RunCommandBackend,
        ctx: DispatchContext,
        request: RunCommandRequest,
    ) DispatchError!ToolResult {
        return self.execute_fn(self.ctx, ctx, request);
    }
};

/// The tool context's values that remote setup reads for a shell run. The
/// session key is null unless setup is allowed, and the turn id scopes a decline mark.
pub const RemoteSetupContext = struct {
    allowed: bool = false,
    session_key: ?[]const u8 = null,
    turn_id: u64 = 0,
};

/// Context shared by core tool dispatch, validation, and execution.
pub const DispatchContext = struct {
    allocator: Allocator,
    permission_mode: permission_gate.PermissionMode = .ask,
    permission_decider: ?PermissionDecider = null,
    execution_authority: ?command_admission.ToolExecutionAuthority = null,
    /// The sandbox policy a shell run is placed with. Null runs every command here.
    sandbox_policy: ?*const sandbox_policy.Policy = null,
    /// What a remote run needs to set up remote. The default fails closed: no setup, so a run that needs it is refused (E10).
    remote_setup: RemoteSetupContext = .{},
    workspace_root: []const u8 = "",
    access_scope: ?workspace_access.AccessScope = null,
    ignored_list_entries: []const []const u8 = &default_ignored_list_entries,
    max_list_entries: usize = default_max_list_entries,
    max_read_file_bytes: usize = default_max_read_file_bytes,
    max_read_file_lines: usize = default_max_read_file_lines,
    max_read_file_line_len: usize = default_max_read_file_line_len,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    max_command_output_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    skills_dir: []const u8 = "",
    skill_locations: ?*const skill_contract.Locations = null,
    context_limits: context_limits.Values = .{},
    read_tracker: ?*read_tracker_mod.ReadTracker = null,
    change_tracker: ?*change_tracker.ChangeTracker = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,
    /// Set when steering waits for this turn behind a running tool
    /// (`WorkerRuntime.tool_yield_requested`). The shell tool then stops
    /// waiting and returns its command running; it never stops the command.
    tool_yield_flag: ?*const std.atomic.Value(bool) = null,
    output_chunk_lifecycle_id: ?core_types.ToolLifecycleId = null,
    output_chunk_ctx: ?*anyopaque = null,
    on_output_chunk: ?command_runner.CommandOutputCallback = null,
    command_artifact_dir: ?[]const u8 = null,
    managed_executions: ?*managed_execution.Runtime = null,
    /// The agent's monitors. Set only where monitors run, the terminal UI's
    /// main agent; a `monitor` call without it says so.
    monitors: ?*monitor.Registry = null,
    tool_result_dir: ?[]const u8 = null,
    session_child_capability: ?*session_child_store.SessionChildCapability = null,
    ephemeral_command_replay: ?*command_replay_store.EphemeralStore = null,
    terminal_client: ?*terminal_client_runtime.Runtime = null,
    terminal_owner_session_id: ?[]const u8 = null,
    /// What the programs that a call starts get (`child_env`). Borrowed
    /// for the call.
    program_identity: child_env.Identity = .{},
    terminal_transport_role: terminal_contracts.TransportRole = .interactive,
    lifecycle_allocator: Allocator = std.heap.c_allocator,
    /// Thread-safe allocator whose frees return memory, for work that must not
    /// outlive one call, such as a workspace scan. `allocator` is often the
    /// turn's arena, which keeps everything until the turn ends.
    scratch_allocator: Allocator = std.heap.c_allocator,
    command_timeout_ms: ?usize = null,
    captured_command_host: command_environment.Host = .native,
    run_command_backend: ?RunCommandBackend = null,
    subagent_provider: ?subagent_tool_provider.Provider = null,
    vision_provider: ?VisionProvider = null,
    host_tool_provider: ?HostToolProvider = null,
    ask_question_ctx: ?*anyopaque = null,
    /// A subagent's context: `ask_user_question` sends its questions to its
    /// parent through `subagent_provider`, never to the user.
    questions_go_to_parent: bool = false,
    observer: ?*observation.Observer = null,
    ask_question_batch: ?AskQuestionBatchFn = null,
    tool_capabilities: ToolCapabilities = .{},
    web_fetch_runtime: ?*web_fetch_runtime.Runtime = null,
    web_fetch_artifact_store: ?*web_fetch_artifacts.Store = null,
    web_fetch_artifact_error: ?anyerror = null,
    web_search_backend: ?WebSearchBackend = null,
    /// The AI Gateway routing for this call's own model requests, such as
    /// fx's web search worker (`tool_runtime.Context.gatewayRouting`).
    gateway_routing: model_capabilities.GatewayRouting = .{},
    tool_call_id: []const u8 = "",
    tool_call_name: []const u8 = "",
    /// `ToolCall.carried_by`: the tool the model called when this is the call
    /// a `toolbox {run}` carries. Null for a direct call.
    tool_call_carried_by: ?[]const u8 = null,
    web_search_progress_ctx: ?*anyopaque = null,
    on_web_search_progress: ?WebSearchProgressFn = null,
    web_fetch_progress_ctx: ?*anyopaque = null,
    on_web_fetch_progress: ?WebFetchProgressFn = null,
    mcp_ctx: ?*anyopaque = null,
    mcp_call_tool: ?tool_mcp_runtime.CallToolFn = null,
    mcp_search_tools: ?tool_mcp_runtime.SearchToolsFn = null,
    mcp_tool_schema: ?tool_mcp_runtime.ToolSchemaFn = null,
    mcp_access: tool_mcp_runtime.Access = .unrestricted,
    /// Set for a subagent's work: whether `mcp_access` is a view from before the servers changed.
    mcp_access_changed: ?tool_mcp_runtime.AccessChangedFn = null,
    mcp_input_responder: ?tool_mcp_runtime.InputResponder = null,
    mcp_call_options: tool_mcp_runtime.CallOptions = .{},
    mcp_execution_error_sink: ?*?anyerror = null,
    /// This tool call's own permission check and MCP call, valid while it
    /// runs; `toolbox {run}` uses it (`mcp_call_capability.zig`).
    mcp_call_capability: ?mcp_call_capability.Capability = null,
    /// What the agent lends a command's `fx mcp call` for the command's life,
    /// and where this tool call shows the rows of those calls while it follows
    /// the command. Only the shell tool uses them.
    mcp_call_agent: ?mcp_call_capability.AgentCapability = null,
    mcp_call_row: ?mcp_call_capability.RowTarget = null,
    /// The user's requests as this tool call's turn saw them, which the
    /// command's calls' automatic review trusts. Valid while this call runs.
    mcp_call_root_user_intent_context: []const u8 = "",
    /// What `toolbox {run}` runs through: the permission check and execution
    /// a direct call of the named tool gets. Valid while this call runs.
    toolbox_run: ?ToolboxRun = null,
    /// The MCP servers the toolbox menu lists, by name.
    toolbox_mcp_servers: []const []const u8 = &.{},
    /// The built-in tools the toolbox menu lists, by name.
    toolbox_behind: []const []const u8 = &.{},
    mcp_permission_rules: core_types.PermissionRuleSet = .{},
    context_notice_ctx: ?*anyopaque = null,
    on_context_notice: ?ContextNoticeSinkFn = null,
    inner_usage_sink: ?*?core_types.ToolUsage = null,
    web_search_completion_sink: ?*?core_types.WebSearchCompletion = null,
    web_fetch_completion_sink: ?*?core_types.WebFetchCompletion = null,
    tool_result_memory_sink: ?*?core_types.ToolResultMemory = null,
    model_content_kind_sink: ?*ModelContentKind = null,
    command_result_json_sink: ?*?[]const u8 = null,
    result_commit_sink: ?*?result_commit.Token = null,
    display_output_sink: ?*?[]u8 = null,
};

/// Function pointer used by ask_user_question to request live user answers.
pub const AskQuestionBatchFn = *const fn (
    ?*anyopaque,
    Allocator,
    []const core_types.QuestionBatchEntry,
) anyerror!?[][]u8;

/// Function pointer used to override permission decisions in tests and callers.
pub const PermissionDecider = *const fn (*const Tool, ToolInput, DispatchContext) permission_gate.Decision;

/// Function pointer that decodes JSON arguments into a concrete input.
pub const DecodeFn = *const fn (DispatchContext, []const u8) DispatchError!DecodeResult;

/// Optional pure validation step run before the permission gate.
pub const ValidateFn = *const fn (DispatchContext, ToolInput) DispatchError!?[]u8;

/// Function pointer that executes a validated and allowed tool input.
pub const CallFn = *const fn (DispatchContext, ToolInput) DispatchError!ToolResult;

pub const RunCommandCompatibility = struct {
    matches: *const fn ([]const u8) bool,
    /// Returns success or failure text owned by `ctx.allocator`.
    execute: *const fn (DispatchContext, []const u8) DispatchError!ToolResult,
};

/// Consumes a decoded tool input and transfers its owned fields into Core's
/// canonical file-mutation contract. The caller owns the returned input and
/// must not deinitialize the consumed ToolInput.
pub const TakeFileMutationInputFn = *const fn (
    ToolInput,
    Allocator,
) file_mutation_contract.FileMutationInput;

/// Function pointer classifying whether an input is read-only.
pub const ReadsOnlyFn = *const fn (ToolInput) bool;

/// Function pointer classifying whether an input is irreversible.
pub const IrreversibleFn = *const fn (ToolInput) bool;

pub const ProviderAdvertisementError = std.mem.Allocator.Error || std.Io.Writer.Error || error{
    InvalidWebSearchBackend,
    ConflictingDomainFilters,
    InvalidGatewayAdvertisement,
};

pub const WriteProviderAdvertisementFn = *const fn (
    std.mem.Allocator,
    *std.Io.Writer,
) ProviderAdvertisementError!void;

pub const LabelArgKind = enum {
    none,
    name,
    path,
    pattern,
    url,
    command,
    description,
    source,
    resource,
    action,
    query,
    server,
    selector,
    session_id,
    open,
    run,
    search,
};

pub const PermissionTargetKind = core_permissions.PermissionTargetKind;

pub const ExecutorKind = enum {
    glob_files,
    grep_files,
    read_file,
    read_tool_result,
    write_file,
    edit_file,
    web_fetch,
    web_search,
    run_command,
    terminal,
    install_skill,
    subagent,
    ask_user_question,
    vision,
    host,
    toolbox,
    /// An MCP tool from a server, registered while it is sent or run.
    mcp_tool,
};

pub const ApprovalPolicy = enum {
    standard,
    ask_only,
    auto_deny_on_ask,
};

pub const RuntimeProviderKind = enum {
    none,
    run_command,
    subagent,
    vision,
};

pub const CapturedCommandFn = *const fn (ToolInput) bool;
/// Names the action a model call without one means, or null when it is not
/// exactly one. See `Tool.infer_action_fn`.
pub const InferActionFn = *const fn (std.json.ObjectMap) ?[]const u8;
pub const ProcessLocalFn = *const fn (ToolInput) bool;

pub const ToolboxDescription = union(enum) {
    definition: Definition,
    /// Why the tool can't be used now, such as its server being unavailable.
    unavailable: Unavailable,

    pub const Unavailable = struct {
        /// The model's text, with names scalar-encoded.
        model: []const u8,
        /// The plain text people see, when it differs from `model`.
        display: ?[]const u8 = null,
    };

    pub const Definition = struct {
        /// The tool's name, description, and arguments as JSON.
        json: []const u8,
        /// What a context limit cut from it, for the user, as selecting the
        /// tool reported.
        notice: ?[]const u8 = null,
    };
};

/// Whether this call's MCP view is a subagent's from before the session's
/// servers changed, so it finds none of them.
pub fn mcpViewChanged(ctx: DispatchContext) bool {
    const changed = ctx.mcp_access_changed orelse return false;
    const runtime_context = ctx.mcp_ctx orelse return false;
    return changed(runtime_context, ctx.mcp_access);
}

/// Lent by the tool runtime to each call it dispatches, for `toolbox`. The
/// agent loop runs what a `toolbox {run}` carries as its own direct call of
/// it, so a run that reaches the toolbox tool is one that can't run.
pub const ToolboxRun = struct {
    context: *anyopaque,
    /// Why `tool` can't run through toolbox: toolbox itself, a host's own
    /// tool, or nothing toolbox can find, and for an MCP tool its server's
    /// state. The model text and display text are allocated in `arena`.
    explain_texts_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay,
    /// What `toolbox {open}` gives a tool `run` can run. Null when there is
    /// no such built-in or MCP tool.
    describe_fn: *const fn (context: *anyopaque, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription,
    /// The built-in tools behind toolbox that match `query`, best first, for
    /// `toolbox {search}`. Allocated in `arena`.
    search_fn: *const fn (context: *anyopaque, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch,

    pub fn describe(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!?ToolboxDescription {
        return self.describe_fn(self.context, arena, tool);
    }

    pub fn explainTexts(self: ToolboxRun, arena: Allocator, tool: []const u8) anyerror!model_context_encoding.ModelAndDisplay {
        return self.explain_texts_fn(self.context, arena, tool);
    }

    pub fn searchBuiltins(self: ToolboxRun, arena: Allocator, query: *const lexical_relevance.PreparedQuery) anyerror![]const ToolboxMatch {
        return self.search_fn(self.context, arena, query);
    }
};

/// A built-in tool behind toolbox that a search found.
pub const ToolboxMatch = struct {
    name: []const u8,
    /// Its short line, as the menu lists it.
    description: []const u8,
};

pub const CallPresentation = struct {
    activity_kind: core_types.ToolActivityKind,
    action_label: []const u8,
    completed_action_label: []const u8,
    label_arg_kind: LabelArgKind,
    label_arg_default: []const u8,
};

/// Optional call-aware presentation override. Returned strings must outlive the
/// parsed arguments supplied to the callback.
pub const PresentationFn = *const fn (std.json.ObjectMap) ?CallPresentation;

/// Descriptor for a core tool's model-facing metadata and runtime callbacks.
pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    model_schema: model_tool_schema.FunctionSchema,
    model_visible: bool = true,
    /// fx's own discovery or bookkeeping step rather than work the user asked
    /// for. Hosts may hide these calls.
    internal: bool = false,
    write_provider_advertisement_fn: ?WriteProviderAdvertisementFn = null,
    /// Set when the provider runs the tool instead of fx dispatch. Such a tool
    /// never reaches a call-time permission check, so advertisement is its only
    /// enforcement point and requires an already-settled allow.
    provider_executed: bool = false,
    /// A host tool whose calls may run beside neighboring calls of other such
    /// tools. A host tool that declares `writes`, or that is not idempotent
    /// and does not declare `writes: false`, leaves it unset and runs alone.
    /// Concurrency never changes a call's permission review.
    host_concurrent: bool = false,
    /// A host tool the host declares idempotent: running a call again has
    /// the effect of running it once. A journaled session starts a call of
    /// such a tool that is also concurrent without waiting for its intent to
    /// be stored.
    host_idempotent: bool = false,
    executor_kind: ExecutorKind = .read_file,
    activity_kind: core_types.ToolActivityKind = .read,
    requires_approval: bool = false,
    approval_policy: ApprovalPolicy = .standard,
    action_label: []const u8 = "Working",
    completed_action_label: []const u8 = "Completed",
    label_arg_kind: LabelArgKind = .none,
    label_arg_default: []const u8 = "",
    presentation_fn: ?PresentationFn = null,
    permission_target_kind: PermissionTargetKind = .none,
    decode: DecodeFn,
    validate: ?ValidateFn = null,
    call: CallFn,
    runtime_provider: RuntimeProviderKind = .none,
    captured_command_host: command_environment.Host = .native,
    captured_command_action: ?[]const u8 = null,
    captured_command_fn: ?CapturedCommandFn = null,
    /// The orchestrator adds the inferred action to a model call that leaves
    /// it out before the call is stored or admitted, so admission and decode
    /// read the same arguments.
    infer_action_fn: ?InferActionFn = null,
    process_local_fn: ?ProcessLocalFn = null,
    cancel_if_requested_after_call: bool = false,
    run_command_compatibility: ?RunCommandCompatibility = null,
    take_file_mutation_input_fn: ?TakeFileMutationInputFn = null,
    reads_only_fn: ReadsOnlyFn,
    irreversible_fn: IrreversibleFn,
};

pub const Registry = mod_registry.ToolRegistry(Tool);

/// Returns the registered name of the visible shell tool, if one is present.
fn registeredShellToolName(registry: Registry) ?[]const u8 {
    for (registry.tools) |tool| {
        if (!tool.model_visible) continue;
        if (tool.executor_kind == .terminal or tool.executor_kind == .run_command) {
            return tool.name;
        }
    }
    return null;
}

pub fn recordFailureDisplayOutput(ctx: DispatchContext, text: ?[]u8) void {
    const plain = text orelse return;
    if (ctx.display_output_sink) |sink| {
        if (sink.*) |old| ctx.allocator.free(old);
        sink.* = plain;
    } else {
        ctx.allocator.free(plain);
    }
}

pub fn failureWithScalar(
    ctx: DispatchContext,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!ToolResult {
    const pair = try model_context_encoding.formatModelAndDisplay(ctx.allocator, fmt, args);
    recordFailureDisplayOutput(ctx, pair.display);
    return .{ .failure = pair.model };
}

/// Formats the model-facing and plain display text for an unsupported tool
/// call. Only a call to `bash` when no `bash` tool is registered and a visible
/// shell tool exists adds a hint naming that shell tool.
pub fn unsupportedToolOutputTexts(
    alloc: Allocator,
    registry: Registry,
    name: []const u8,
) Allocator.Error!model_context_encoding.ModelAndDisplay {
    const shell_name = if (std.mem.eql(u8, name, "bash") and registry.lookup("bash") == null)
        registeredShellToolName(registry)
    else
        null;
    if (shell_name) |hint| {
        return model_context_encoding.formatModelAndDisplay(
            alloc,
            "Unsupported tool: bash. Use {f} instead.",
            .{model_context_encoding.scalar(hint)},
        );
    }
    return model_context_encoding.formatModelAndDisplay(
        alloc,
        "Unsupported tool: {f}",
        .{model_context_encoding.scalar(name)},
    );
}

pub const RunCommandCompatibilityMatch = struct {
    tool: *const Tool,
    compatibility: RunCommandCompatibility,
};

pub const RunCommandCompatibilityMatchError = error{AmbiguousRunCommandCompatibility};

pub fn matchRunCommandCompatibility(
    registry: Registry,
    command: []const u8,
) RunCommandCompatibilityMatchError!?RunCommandCompatibilityMatch {
    var matched: ?RunCommandCompatibilityMatch = null;
    for (registry.tools) |*tool| {
        const compatibility = tool.run_command_compatibility orelse continue;
        if (!compatibility.matches(command)) continue;
        if (matched != null) return error.AmbiguousRunCommandCompatibility;
        matched = .{
            .tool = tool,
            .compatibility = compatibility,
        };
    }
    return matched;
}

pub fn dispatchRunCommandCompatibility(
    ctx: DispatchContext,
    registry: Registry,
    request: RunCommandRequest,
) (DispatchError || RunCommandCompatibilityMatchError)!?ToolResult {
    if (std.meta.activeTag(request.environment) != .legacy) return null;
    const matched = (try matchRunCommandCompatibility(
        registry,
        request.command,
    )) orelse return null;
    if (std.mem.findAny(u8, request.command, "|;&\n") != null) return null;
    return try matched.compatibility.execute(ctx, request.command);
}

pub fn toolActivityKind(registry: Registry, tool_name: []const u8) core_types.ToolActivityKind {
    return if (registry.lookup(tool_name)) |tool| tool.activity_kind else unregisteredActivityKind(tool_name);
}

/// Whether a cancel that lands while the call runs makes it a cancelled
/// command, which drops its result. A command fx runs itself is one. A host
/// tool reads as a command but runs in the client, which can answer as the user
/// cancels, and that finished answer is kept like an MCP call's.
pub fn cancelMakesCommandCancelled(registry: Registry, tool_name: []const u8) bool {
    const tool = registry.lookup(tool_name) orelse return unregisteredActivityKind(tool_name) == .command;
    return tool.activity_kind == .command and tool.executor_kind != .host;
}

/// A name the registry does not hold is an MCP server's tool when it has the
/// `mcp_` prefix every MCP tool name gets, and is otherwise treated as a command.
fn unregisteredActivityKind(tool_name: []const u8) core_types.ToolActivityKind {
    return if (core_types.isMcpToolName(tool_name)) .mcp else .command;
}

pub fn staticPresentation(tool: Tool) CallPresentation {
    return .{
        .activity_kind = tool.activity_kind,
        .action_label = tool.action_label,
        .completed_action_label = tool.completed_action_label,
        .label_arg_kind = tool.label_arg_kind,
        .label_arg_default = tool.label_arg_default,
    };
}

pub fn presentationForArgs(tool: Tool, args: std.json.ObjectMap) CallPresentation {
    if (tool.presentation_fn) |resolve| {
        if (resolve(args)) |presentation| return presentation;
    }
    return staticPresentation(tool);
}

pub fn toolCallPresentation(
    registry: Registry,
    call: core_types.ToolCall,
) ?CallPresentation {
    const tool = registry.lookup(call.name) orelse return null;
    var scratch_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer scratch_state.deinit();
    const args = tool_args.parseToolArgsObject(
        scratch_state.allocator(),
        call.arguments_json,
    ) catch return staticPresentation(tool.*);
    return presentationForArgs(tool.*, args);
}

/// What a call does, live and when a saved session replays it. A provider
/// runs its own web search, such as `exa_search`, which fx does not hold,
/// and the search only reads.
pub fn toolActivityKindForCall(
    registry: Registry,
    call: core_types.ToolCall,
) core_types.ToolActivityKind {
    const presentation = toolCallPresentation(registry, call) orelse
        return if (tool_presentation.isProviderSearchAlias(call.name)) .read else unregisteredActivityKind(call.name);
    return presentation.activity_kind;
}

pub fn toolLabelValue(tool: Tool, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(tool.label_arg_kind, args);
}

pub fn presentationLabelValue(presentation: CallPresentation, args: std.json.ObjectMap) ?[]const u8 {
    return labelValueForKind(presentation.label_arg_kind, args);
}

fn labelValueForKind(kind: LabelArgKind, args: std.json.ObjectMap) ?[]const u8 {
    return switch (kind) {
        .none => null,
        .name => tool_args.optionalStringArg(args, "name"),
        .path => tool_args.optionalStringArg(args, "path"),
        .pattern => tool_args.optionalStringArg(args, "pattern"),
        .url => tool_args.optionalStringArg(args, "url"),
        .command => tool_args.optionalStringArg(args, "command"),
        .description => tool_args.optionalStringArg(args, "description"),
        .source => tool_args.optionalStringArg(args, "source"),
        .resource => tool_args.optionalStringArg(args, "resource"),
        .action => tool_args.optionalStringArg(args, "action"),
        .query => tool_args.optionalStringArg(args, "query"),
        .server => tool_args.optionalStringArg(args, "server"),
        .selector => tool_args.optionalStringArg(args, "selector"),
        .session_id => tool_args.optionalStringArg(args, "session_id"),
        .open => if (tool_args.optionalStringArg(args, "open")) |value| openLabel(value) else null,
        .run => tool_args.optionalStringArg(args, "run"),
        .search => tool_args.optionalStringArg(args, "search"),
    };
}

/// What a `toolbox {open}` row names: the skill's name when the model opened
/// a skill by its folder, its SKILL.md, or a `skill:` location, as the skill
/// tool's rows did, and the value itself otherwise.
fn openLabel(value: []const u8) []const u8 {
    const is_location = std.mem.startsWith(u8, value, "skill:");
    if (!is_location and !std.Io.Dir.path.isAbsolute(value)) return value;
    var trimmed = std.mem.trimEnd(u8, value, "/");
    if (std.mem.endsWith(u8, trimmed, "/SKILL.md")) trimmed = trimmed[0 .. trimmed.len - "/SKILL.md".len];
    const slash = std.mem.findScalarLast(u8, trimmed, '/') orelse return value;
    const name = trimmed[slash + 1 ..];
    return if (name.len == 0) value else name;
}

/// Side-effect-free admission result for a registered tool call.
pub const ValidationResult = union(enum) {
    not_registered,
    valid,
    failure: []u8,
};

const ValidatedToolCall = union(enum) {
    not_registered,
    failure: []u8,
    input: struct {
        tool: *const Tool,
        value: ToolInput,
    },
};

/// Decodes and validates registered input without resolving permission or executing the tool.
pub fn validateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidationResult {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered => .not_registered,
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            input.value.deinit(ctx.allocator);
            break :blk .valid;
        },
    };
}

fn decodeAndValidateRegisteredToolCall(ctx: DispatchContext, registry: Registry, call: message.ToolCall) DispatchError!ValidatedToolCall {
    const tool = registry.lookup(call.name) orelse return .not_registered;
    return decodeAndValidateToolCall(ctx, tool, call.arguments_json);
}

fn decodeAndValidateToolCall(
    ctx: DispatchContext,
    tool: *const Tool,
    arguments_json: []const u8,
) DispatchError!ValidatedToolCall {
    const decoded = try tool.decode(ctx, arguments_json);
    return switch (decoded) {
        .failure => |reason| .{ .failure = reason },
        .input => |input| blk: {
            errdefer input.deinit(ctx.allocator);
            if (tool.validate) |validate| {
                if (try validate(ctx, input)) |reason| {
                    input.deinit(ctx.allocator);
                    break :blk .{ .failure = reason };
                }
            }
            break :blk .{ .input = .{ .tool = tool, .value = input } };
        },
    };
}

/// A registered call that passed local availability and permission admission.
pub const AdmittedToolCall = struct {
    tool: *const Tool,
    input: ToolInput,
    context: DispatchContext,
    permission_decision: permission_gate.Decision,

    pub fn deinit(self: AdmittedToolCall) void {
        var permission_decision = self.permission_decision;
        permission_decision.deinit(self.context.allocator);
        self.input.deinit(self.context.allocator);
    }
};

/// Result of generic tool lookup, validation, availability, and permission admission.
pub const AdmissionResult = union(enum) {
    not_registered,
    failure: []u8,
    admitted: AdmittedToolCall,
};

/// Owned tool-result message body produced by dispatch.
pub const DispatchResult = struct {
    model_content_kind: ModelContentKind = .ordinary,
    status: Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    status_detail: ?[]u8 = null,
    inner_usage: ?core_types.ToolUsage = null,
    web_search_completion: ?core_types.WebSearchCompletion = null,
    web_fetch_completion: ?core_types.WebFetchCompletion = null,
    tool_result_memory: ?core_types.ToolResultMemory = null,
    command_result_json: ?[]const u8 = null,
    display_output: ?[]u8 = null,

    /// Tool-result status used only by tests and diagnostics.
    pub const Status = enum {
        success,
        failure,
    };

    /// Frees the owned tool-result body and optional diagnostic detail.
    pub fn deinit(self: DispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.status_detail) |detail| alloc.free(detail);
        if (self.command_result_json) |json| alloc.free(@constCast(json));
        if (self.display_output) |plain| alloc.free(plain);
        if (self.tool_result_memory) |memory| {
            if (memory.command_output_replay) |replay| switch (replay) {
                .available => |descriptor| alloc.free(@constCast(descriptor.handle)),
                .unavailable => {},
            };
        }
    }
};

/// Owned authorized-dispatch result. Runtime metadata is published through
/// the caller-provided sinks in `DispatchContext` instead of being copied into
/// this transport result.
pub const AuthorizedDispatchResult = struct {
    status: DispatchResult.Status,
    body: []u8,
    images: []core_types.ToolImage = &.{},
    display_output: ?[]u8 = null,

    pub fn deinit(self: AuthorizedDispatchResult, alloc: Allocator) void {
        alloc.free(self.body);
        core_types.freeToolImages(alloc, self.images);
        if (self.display_output) |plain| alloc.free(plain);
    }
};

/// Runs one already-authorized registered tool call through lookup, validation, and call.
pub fn dispatchAuthorizedToolCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!AuthorizedDispatchResult {
    var captured_display_output: ?[]u8 = null;
    var call_ctx = ctx;
    const own_display_sink = call_ctx.display_output_sink == null;
    if (own_display_sink) call_ctx.display_output_sink = &captured_display_output;
    errdefer if (own_display_sink) if (captured_display_output) |plain| ctx.allocator.free(plain);

    const validated = try decodeAndValidateRegisteredToolCall(call_ctx, registry, call);
    switch (validated) {
        .not_registered => {
            const texts = try model_context_encoding.formatModelAndDisplay(call_ctx.allocator, "unknown tool: {f}", .{model_context_encoding.scalar(call.name)});
            if (!own_display_sink) recordFailureDisplayOutput(call_ctx, texts.display);
            return .{
                .status = .failure,
                .body = texts.model,
                .display_output = if (own_display_sink) texts.display else null,
            };
        },
        .failure => |reason| return .{
            .status = .failure,
            .body = reason,
            .display_output = if (own_display_sink) captured_display_output else null,
        },
        .input => |input| {
            defer input.value.deinit(call_ctx.allocator);

            const result = try input.tool.call(call_ctx, input.value);
            if (input.tool.cancel_if_requested_after_call and
                call_ctx.cancel_flag != null and
                call_ctx.cancel_flag.?.load(.seq_cst))
            {
                result.deinit(call_ctx.allocator);
                return error.Cancelled;
            }
            var authorized = result.intoAuthorized();
            authorized.display_output = if (own_display_sink) captured_display_output else null;
            return authorized;
        },
    }
}

pub fn reportInnerUsage(ctx: DispatchContext, usage: core_types.ToolUsage) void {
    const sink = ctx.inner_usage_sink orelse return;
    sink.* = usage;
}

pub fn reportWebSearchCompletion(ctx: DispatchContext, completion: core_types.WebSearchCompletion) void {
    const sink = ctx.web_search_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportWebFetchCompletion(ctx: DispatchContext, completion: core_types.WebFetchCompletion) void {
    const sink = ctx.web_fetch_completion_sink orelse return;
    sink.* = completion;
}

pub fn reportToolResultMemory(ctx: DispatchContext, memory: core_types.ToolResultMemory) void {
    const sink = ctx.tool_result_memory_sink orelse return;
    sink.* = memory;
}

pub fn reportCommandResultJson(ctx: DispatchContext, json: []const u8) void {
    const sink = ctx.command_result_json_sink orelse return;
    sink.* = json;
}

pub fn reportResultCommit(ctx: DispatchContext, token: result_commit.Token) void {
    const sink = ctx.result_commit_sink orelse return;
    sink.* = token;
}

pub fn reportContextNotice(ctx: DispatchContext, notice: []const u8) error{OutOfMemory}!void {
    const sink = ctx.on_context_notice orelse return;
    try sink(ctx.context_notice_ctx, notice);
}

pub fn localToolAvailabilityFailure(
    ctx: DispatchContext,
    tool: *const Tool,
    input: ToolInput,
) DispatchError!?[]u8 {
    return switch (tool.executor_kind) {
        .web_search => if (ctx.tool_capabilities.web_search_runtime_ready)
            null
        else
            try ctx.allocator.dupe(u8, web_search_unavailable_message),
        .terminal => if (tool.captured_command_fn != null and tool.captured_command_fn.?(input))
            null
        else if (tool.process_local_fn != null and
            tool.process_local_fn.?(input) and
            ctx.managed_executions != null)
            null
        else if (!ctx.tool_capabilities.terminalAvailable())
            try ctx.allocator.dupe(u8, terminal_unavailable_message)
        else if (ctx.session_child_capability != null)
            null
        else
            try tool_result_errors.toolExecutionFailureJson(ctx.allocator, .{
                .tool_name = tool.name,
                .message = terminal_saved_session_required_message,
                .suggestion = terminal_saved_session_required_suggestion,
            }),
        else => null,
    };
}

pub fn localToolAvailabilityFailureForCall(
    ctx: DispatchContext,
    registry: Registry,
    call: message.ToolCall,
) DispatchError!?[]u8 {
    const validated = try decodeAndValidateRegisteredToolCall(ctx, registry, call);
    return switch (validated) {
        .not_registered, .failure => null,
        .input => |input| blk: {
            defer input.value.deinit(ctx.allocator);
            break :blk try localToolAvailabilityFailure(ctx, input.tool, input.value);
        },
    };
}

fn failure(body: []u8) DispatchResult {
    return .{ .status = .failure, .body = body };
}

pub fn traceDeniedWebSearch(ctx: debug_trace.TraceContext, call: message.ToolCall, reason: core_types.ToolPermissionDenialReason) void {
    if (!debug_trace.isScopeEnabled("permission")) return;
    if (!core_permissions.isWebSearchToolName(call.name)) return;

    var arena_state = std.heap.ArenaAllocator.init(presentation_scratch_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var parsed = std.json.parseFromSlice(std.json.Value, arena, call.arguments_json, .{}) catch {
        debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query=<invalid-json> reason={s}", .{ call.id, call.name, @tagName(reason) });
        return;
    };
    defer parsed.deinit();
    if (parsed.value != .object) return;
    const query_value = parsed.value.object.get("query") orelse return;
    if (query_value != .string) return;

    const masked = text_utils.maskSecrets(arena, query_value.string) catch "<redaction-error>";
    var preview_buf: [160]u8 = undefined;
    const query_preview = debug_trace.terminalPreview(&preview_buf, masked);
    debug_trace.eventf("permission", "web_search_denied", ctx, "call_id={s} tool_name={s} query={s} query_bytes={d} reason={s}", .{ call.id, call.name, query_preview, query_value.string.len, @tagName(reason) });
}
