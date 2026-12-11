const std = @import("std");
const agents = @import("core/agents/agents.zig");
const builtin = @import("builtin");
const build_options = @import("build_options");
const io_mod = @import("core/shared/io.zig");
const hooks_host = @import("core/hooks_host/hooks_host.zig");
const self_exe = @import("core/shared/self_exe.zig");
const profile_paths = @import("core/shared/profile_paths.zig");
const terminal_env = @import("core/shared/terminal_env.zig");
const env_settings = @import("core/config/env_settings.zig");
const pgso_inflate = @import("core/shared/pgso_inflate.zig");

comptime {
    if (!build_options.libtx) {
        _ = &pgso_inflate.__pgso_inflate_once;
    }
}

pub const version = "0.0.1";

/// Panics save a crash record for `/trace`, except in tests, which keep the
/// default handler. Debug and test builds keep formatted safety-panic messages;
/// release builds use static messages with `pc_offset` in the crash record.
pub const panic = if (builtin.is_test)
    std.debug.FullPanic(std.debug.defaultPanic)
else if (builtin.optimize == .debug)
    std.debug.FullPanic(crash_panic.handle)
else
    crash_panic.SimplePanic(crash_panic.handle);
/// Zig's segfault handler calls this override. It saves the crash record and then
/// calls Zig's default handler, which prints the signal and its address, adds a
/// stack trace only in builds with debug info, and aborts. Test builds keep that
/// default handler.
pub const debug = struct {
    pub const handleSegfault = if (builtin.is_test) std.debug.defaultHandleSegfault else crash_panic.handleSegfault;
};

const app_lifecycle = @import("core/app/app_lifecycle.zig");
const closer = @import("core/agent/runtime/closer.zig");
const provider_runtime = @import("core/app/provider_runtime.zig");
const auth_runtime = @import("core/auth/auth_runtime.zig");
const command_auth = if (build_options.libtx) struct {} else @import("core/auth/command_auth.zig");
const api_key_validator = @import("core/auth/api_key_validator.zig");
const oauth_transport = @import("core/auth/oauth_transport.zig");
const js_host_auth = @import("core/auth/js_host_auth.zig");
const js_host_clipboard = @import("core/hosts/js_host_clipboard.zig");
const credentials = @import("core/auth/credentials.zig");
const secret = @import("core/auth/secret.zig");
const model_cache_runtime = @import("core/app/model_cache_runtime.zig");
const personal_shortcut_runtime = @import("core/app/personal_shortcut_runtime.zig");
const usage = @import("usage/usage.zig");
const usage_host = @import("core/app/usage_host.zig");
const credits_lookup = @import("core/gateway/credits_lookup.zig");
const token_pass_check = @import("core/gateway/token_pass_check.zig");
const token_pass_runtime = @import("core/app/token_pass_runtime.zig");
const app_auth_runtime = @import("core/app/app_auth_runtime.zig");
const app_host_config_runtime = @import("core/app/app_host_config_runtime.zig");
const app_entry_runtime = @import("core/app/app_entry_runtime.zig");
const crash_panic = @import("core/app/crash_panic.zig");
const app_input_runtime = @import("core/app/app_input_runtime.zig");
const input_submit_runtime = @import("core/app/input_submit_runtime.zig");
const core_input_runtime = @import("core/input/runtime.zig");
const app_bootstrap_runtime = @import("core/app/app_bootstrap_runtime.zig");
const sandbox_policy = @import("core/runner/runner.zig");
const rex_rename = @import("core/rex_rename/rex_rename.zig");
const app_notification_runtime = @import("core/app/app_notification_runtime.zig");
const app_permission_runtime = @import("core/app/app_permission_runtime.zig");
const app_process_runtime = @import("core/app/app_process_runtime.zig");
const prompt_history_runtime = @import("core/app/prompt_history_runtime.zig");
const app_agent_runtime = @import("core/app/app_agent_runtime.zig");
const skill_loading = @import("core/skills/skill_loading.zig");
const app_render_runtime = @import("core/app/app_render_runtime.zig");
const app_session_runtime = @import("core/app/app_session_runtime.zig");
const app_upgrade_runtime = @import("core/app/app_upgrade_runtime.zig");
const app_worker_runtime = @import("core/app/app_worker_runtime.zig");
const app_agents_runtime = @import("core/app/app_agents_runtime.zig");
const app_monitor_runtime = @import("core/app/app_monitor_runtime.zig");
const render_input = @import("ui/footer/render_input.zig");
const app_profile_runtime = @import("core/app/app_profile_runtime.zig");
const app_theme_runtime = @import("core/app/app_theme_runtime.zig");
const app_instances_runtime = @import("core/app/app_instances_runtime.zig");
const profiles = @import("core/profiles/profiles.zig");
const app_workspace_runtime = @import("core/app/app_workspace_runtime.zig");
const terminal_clipboard_runtime = @import("core/app/terminal_clipboard_runtime.zig");
const app_callbacks = @import("core/app/app_callbacks.zig");
const app_commands = @import("core/app/app_commands.zig");
const trace_report = @import("core/app/trace_report.zig");
const context_contract = @import("core/workspace/context_contract.zig");
const statusline_identity = @import("core/workspace/statusline_identity.zig");
const agent_steps = @import("core/config/agent_steps.zig");
const config_runtime = @import("core/config/config_runtime.zig");
const model_provider = @import("core/config/model_provider.zig");
const js_host_prompt_history = @import("core/session/js_host_prompt_history.zig");
const model_capabilities = @import("core/config/model_capabilities.zig");
const prompt_policy = @import("core/config/prompt_policy.zig");
const builtin_commands = @import("builtins/commands.zig");
const command_specs = @import("core/slash_commands/command_specs.zig");
const builtin_context = @import("builtins/context.zig");
const builtin_gateway = @import("builtins/gateway.zig");
const builtin_providers = @import("builtins/providers.zig");
const gateway_provider = @import("core/gateway/gateway_provider.zig");
const provider_set = @import("core/gateway/provider_set.zig");
const provider_catalog = @import("core/auth/provider_catalog.zig");
const vercel_model_policy = @import("gateway/vercel_model_policy.zig");
const model_catalog = @import("core/gateway/model_catalog.zig");
const agent_stream_provider = @import("core/agent/stream_provider.zig");
const builtin_hooks = @import("builtins/hooks.zig");
const builtin_mcp = @import("builtins/mcp.zig");
const builtin_modes = @import("builtins/modes.zig");
const builtin_skills = @import("builtins/skills.zig");
const host = @import("core/hosts/host.zig");
const host_runtime_profile = @import("core/hosts/runtime_profile.zig");
const js_host_url_opener = @import("core/hosts/js_host_url_opener.zig");
const js_host_workspace = @import("core/hosts/js_host_workspace.zig");
const host_target = @import("core/hosts/target.zig");
const native_host = @import("core/hosts/native.zig");
const debug_trace = @import("core/shared/debug_trace.zig");
const file_index_mod = @import("core/workspace/file_index.zig");
const mcp_host = @import("core/mcp_host/host.zig");
const mcp_access_policy = @import("core/mcp/access_policy.zig");
const app_mcp_runtime = @import("core/app/app_mcp_runtime.zig");
const app_hook_job_runtime = @import("core/app/app_hook_job_runtime.zig");
const app_folder_trust_runtime = @import("core/app/app_folder_trust_runtime.zig");
const app_hook_gate_runtime = @import("core/app/app_hook_gate_runtime.zig");
const app_mods_runtime = if (build_options.libtx) struct {} else @import("core/app/app_mods_runtime.zig");
const skill_commands = @import("core/skills/skill_commands.zig");
const skill_runtime = @import("core/skills/skill_runtime.zig");
const cli_surface = @import("core/cli/cli_surface.zig");
const t3_app_runtime = @import("core/app/t3_app_runtime.zig");
const t3_exit_settle = @import("core/t3/exit_settle.zig");
const github_completion = @import("core/app/github_completion/github_completion.zig");
const hooks = @import("core/hooks/hooks.zig");
const subagent_domain = @import("core/subagent/domain.zig");
const subagent_execution = @import("core/subagent/execution.zig");
const subagent_reports = @import("core/subagent/reports.zig");
const agent_frame = @import("core/shared/agent_frame.zig");
const subagent_tool_host = @import("core/subagent/tool_host.zig");
const types = @import("core/shared/types.zig");
const text_utils = @import("core/shared/text_utils.zig");
const image_attachments = @import("core/images/image_attachments.zig");
const clipboard_read_mod = @import("core/images/clipboard_read.zig");
const permissions = @import("core/permissions/permissions.zig");
const command_runner = @import("core/execution/command_runner.zig");
const command_admission = @import("core/permissions/command_admission.zig");
const permission_auto_classifier = @import("core/permissions/auto_classifier.zig");
const agent_runtime = @import("core/agent/agent_runtime.zig");
const assistant_presentation = @import("core/agent/assistant_presentation.zig");
const auto_upgrade = @import("core/upgrade/auto_upgrade.zig");
const update_target = @import("core/upgrade/update_target.zig");

const compiled_update_channel = update_target.Channel.parse(build_options.update_channel) orelse
    @compileError("invalid compiled update channel");
const shell_process_provider = @import("tools/shell/process_provider.zig");
const process_provider = @import("core/execution/process_provider.zig");
const terminal_client_runtime = @import("core/terminal/client.zig");
const terminal_native_session = @import("core/terminal/native_session.zig");
const mcp_owner = mcp_host.owner;
const rex_plugin = @import("core/rex_workspace/rex_plugin.zig");
const threads_command = @import("core/t3/threads_command.zig");
const session_runtime = @import("core/session/session.zig");
const session_codec = @import("core/session/session_codec.zig");
const session_child_store = @import("core/session/session_child_store.zig");
const builtin_tools = @import("builtins/tools.zig");
const shell_projection = @import("builtins/shell_projection.zig");
const browser_workspace_tools = @import("builtins/browser_workspace_tools.zig");
const browser_capabilities = @import("core/hosts/browser_capabilities.zig");
const tool_admission = @import("core/tooling/tool_admission.zig");
const tool_projection = @import("core/tooling/tool_projection.zig");
const command_output_content = @import("core/tooling/command_output_content.zig");
const tool_dispatch = @import("core/tooling/tool_dispatch.zig");
const tool_set_contract = @import("core/tooling/tool_set.zig");
const tool_mcp_runtime = @import("core/tooling/tool_mcp_runtime.zig");
const tool_runtime = @import("core/tooling/tool_runtime.zig");
const web_fetch_runtime = @import("core/tooling/web_fetch_runtime.zig");
const web_search_runtime = @import("core/tooling/web_search_runtime.zig");
const worker_runtime = @import("core/agent/worker_runtime.zig");
const continuation = @import("core/continuation/continuation.zig");
const question_prompt = @import("core/agent/question_prompt.zig");
const wait_card = @import("core/agent/wait_card.zig");
const input_completion_runtime = @import("core/app/input_completion_runtime.zig");
const gateway_client = @import("gateway/client.zig");
const js_host_stream_provider = @import("gateway/js_host_stream_provider.zig");
const js_host_model_catalog = @import("gateway/js_host_model_catalog.zig");
const url_opener = @import("core/hosts/url_opener.zig");
const event_loop = @import("ui/event_loop.zig");
const loop_timeout = @import("ui/loop_timeout.zig");
const footer_runtime = @import("ui/footer/runtime.zig");
const ui_input = @import("ui/input/runtime.zig");
const input_action = @import("core/input/input_action.zig");
const paste_framing = @import("core/input/paste_framing.zig");
const registered_entities = @import("core/input/registered_entities.zig");
const ui_render = @import("ui/render.zig");
const shell_runtime = @import("ui/shell_runtime.zig");
const paste_blocks_mod = @import("core/input/pasted_blocks.zig");
const cursor_probe = @import("ui/terminal/cursor_probe.zig");
const ui_program_status = @import("ui/terminal/program_status.zig");
const ui_program_resume = @import("ui/terminal/program_resume.zig");
const ui_terminal_progress = @import("ui/terminal/terminal_progress.zig");
const rex_rule = @import("core/rex_rule/rex_rule.zig");
const transcript_runtime = @import("ui/transcript/runtime.zig");
const resume_projection = @import("ui/transcript/resume_projection.zig");
const assistant_pacer = @import("ui/assistant/pacer.zig");
const approval_prompt = @import("core/permissions/approval_prompt.zig");
const permission_request = @import("core/permissions/permission_request.zig");

const Allocator = std.mem.Allocator;
const Metrics = types.Metrics;
const StreamState = types.StreamState;
const ToolCall = types.ToolCall;
const ChatMessage = types.ChatMessage;
const PermissionMode = types.PermissionMode;
const ReasoningEffort = types.ReasoningEffort;
const PermissionGrant = types.PermissionGrant;
const PermissionEngine = permissions.PermissionEngine;
const QueuedPrompt = worker_runtime.QueuedPrompt;
const WorkItem = worker_runtime.WorkItem;
const WorkerRuntime = worker_runtime.WorkerRuntime;
const SessionRuntime = session_runtime.SessionRuntime;
const PromptHistoryRuntime = prompt_history_runtime.PromptHistoryRuntime;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const ApprovalScreenState = footer_runtime.ApprovalScreenState;
const InputRuntime = core_input_runtime.Runtime;
const TerminalInputRuntime = ui_input.Runtime;
const TerminalState = shell_runtime.TerminalState;
const TranscriptRuntime = transcript_runtime.TranscriptRuntime;
const ResumeProjection = resume_projection.ResumeProjection;
const RawEnviron = io_mod.RawEnviron;

const footer_rows: u16 = 4;
const resize_debounce_ms: i64 = 100;
const max_transcript_bytes: usize = 256 * 1024;
const default_max_agent_steps: usize = agent_steps.default_max_agent_steps;
const native_gateway_provider = builtin_gateway.provider;
const max_history_turns = agents.max_history_turns;
const max_list_entries: usize = 100;
const max_read_file_bytes: usize = 50 * 1024;
const max_read_file_lines: usize = 400;
const max_read_file_line_len: usize = 2000;
const max_command_output_bytes: usize = 64 * 1024;
const input_escape_timeout_ms: i64 = 30;

const max_prompt_history: usize = 100;

const ignored_list_entries = [_][]const u8{
    ".git",
    ".zig-cache",
    "zig-out",
    "node_modules",
    ".next",
    "dist",
    "build",
    "coverage",
};

fn dupeUniqueSkillBindingsFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillBinding {
    if (skill_tokens.len == 0) return &.{};

    var bindings: std.ArrayList(worker_runtime.SkillBinding) = .empty;
    errdefer {
        for (bindings.items) |binding| {
            alloc.free(binding.name);
            alloc.free(binding.path);
        }
        bindings.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;
        if (skillBindingPathSeen(bindings.items, token.path)) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try bindings.append(alloc, .{
            .name = name_copy,
            .path = path_copy,
        });
        appended = true;
    }

    if (bindings.items.len == 0) {
        bindings.deinit(alloc);
        return &.{};
    }
    return try bindings.toOwnedSlice(alloc);
}

fn skillBindingPathSeen(bindings: []const worker_runtime.SkillBinding, path: []const u8) bool {
    for (bindings) |binding| {
        if (std.mem.eql(u8, binding.path, path)) return true;
    }
    return false;
}

fn dupeSkillDisplaySpansFromTokens(
    alloc: Allocator,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) ![]worker_runtime.SkillDisplaySpan {
    if (skill_tokens.len == 0) return &.{};

    var spans: std.ArrayList(worker_runtime.SkillDisplaySpan) = .empty;
    errdefer {
        for (spans.items) |span| {
            alloc.free(span.name);
            alloc.free(span.path);
        }
        spans.deinit(alloc);
    }

    for (skill_tokens) |token| {
        if (token.name.len == 0 or token.path.len == 0) continue;

        const name_copy = try alloc.dupe(u8, token.name);
        var path_copy: []u8 = &.{};
        var appended = false;
        errdefer if (!appended) {
            alloc.free(name_copy);
            if (path_copy.len > 0) alloc.free(path_copy);
        };

        path_copy = try alloc.dupe(u8, token.path);
        try spans.append(alloc, .{
            .raw_start = token.raw_start,
            .raw_end = token.raw_end,
            .name = name_copy,
            .path = path_copy,
            .display_source = token.display_source,
            .owns_trailing_separator = token.owns_trailing_separator,
        });
        appended = true;
    }

    if (spans.items.len == 0) {
        spans.deinit(alloc);
        return &.{};
    }
    return try spans.toOwnedSlice(alloc);
}

fn promptCardSkillTokensFromDisplaySpans(
    alloc: Allocator,
    skill_display_spans: []const worker_runtime.SkillDisplaySpan,
) ![]registered_entities.SkillTokenSpan {
    if (skill_display_spans.len == 0) return &.{};
    const tokens = try alloc.alloc(registered_entities.SkillTokenSpan, skill_display_spans.len);
    errdefer alloc.free(tokens);
    for (skill_display_spans, 0..) |span, i| {
        tokens[i] = .{
            .raw_start = span.raw_start,
            .raw_end = span.raw_end,
            .name = span.name,
            .path = span.path,
            .display_source = span.display_source,
            .owns_trailing_separator = span.owns_trailing_separator,
        };
    }
    return tokens;
}

var resize_interlock = shell_runtime.ResizeApprovalInterlock{};
const default_context_registry = context_contract.Registry{ .default_provider = builtin_context.provider };
const WorkspaceHostRuntime = if (host_target.is_wasm) js_host_workspace.Runtime else struct {};
const UserHooksSlot = if (host_target.is_wasm) void else ?hooks_host.Runtime;
const selected_host_profile = host_runtime_profile.host;
const app_api_key_validator = if (host_target.is_wasm)
    api_key_validator.unavailable_provider
else
    builtin_gateway.api_key_validator;
const app_oauth_transport = if (selected_host_profile.js_host_auth)
    js_host_auth.oauth_provider
else if (selected_host_profile.native_auth)
    builtin_gateway.oauth_transport_provider
else
    oauth_transport.unavailable_provider;
const app_secret_store = if (host_target.is_wasm)
    host.unavailable_secret_store
else
    native_host.secret_store;
const wasm_skill_root_policy: @import("core/skills/skill_contract.zig").RootPolicy = .{
    .managed_root_source = null,
};
fn currentBuild() update_target.CurrentBuild {
    return .{
        .channel = compiled_update_channel,
        .version = version,
        .revision = build_options.git_commit,
        .build = build_options.build_number,
    };
}

const App = struct {
    pub const app_version = version;
    pub const host_profile = selected_host_profile;
    pub const input_limits = paste_framing.default_input_limits;
    pub const build_update_channel = compiled_update_channel;
    pub const build_revision = build_options.git_commit;
    const Self = @This();
    const AgentAppRuntime = app_agent_runtime.Runtime(Self);
    const AuthAppRuntime = app_auth_runtime.Runtime(Self);
    const TokenPassCheckRuntime = token_pass_runtime.Runtime(Self);
    const HostConfigAppRuntime = app_host_config_runtime.Runtime(Self);
    const BootstrapAppRuntime = app_bootstrap_runtime.Runtime(Self);
    const ProfileAppRuntime = app_profile_runtime.Runtime(Self);
    const InputAppRuntime = app_input_runtime.Runtime(Self);
    const InputSubmitRuntime = input_submit_runtime.SubmitRuntime(Self);
    const NotificationAppRuntime = app_notification_runtime.Runtime(
        Self,
        builtin_hooks.notifications.provider(Self),
    );
    const HerdrAppRuntime = builtin_hooks.Runtime(Self);
    const RenderAppRuntime = app_render_runtime.Runtime(Self);
    const SessionAppRuntime = app_session_runtime.Runtime(Self);
    const UpgradeAppRuntime = app_upgrade_runtime.Runtime(Self);
    const WorkerAppRuntime = app_worker_runtime.Runtime(Self);
    const AgentsAppRuntime = app_agents_runtime.Runtime(Self);
    const MonitorAppRuntime = app_monitor_runtime.Runtime(Self);
    const InstancesAppRuntime = app_instances_runtime.Runtime(Self);
    const WorkspaceAppRuntime = app_workspace_runtime.Runtime(Self);
    const TerminalClipboardAppRuntime = terminal_clipboard_runtime.Runtime(Self);

    /// Ctrl+V and `/paste` call this where tx cannot read the clipboard itself.
    pub fn requestTerminalClipboardImage(self: *Self) !void {
        if (comptime host_target.is_wasm) {
            return;
        } else {
            try TerminalClipboardAppRuntime.request(self);
        }
    }

    /// Whether the terminal has shown paste-event support, which Ctrl+V needs
    /// before it asks the terminal for an image on local Linux.
    pub fn terminalPasteEventsProven(self: *const Self) bool {
        return self.terminal_input_runtime.pasteEventsProven();
    }

    pub fn contextRegistry(self: *const Self) context_contract.Registry {
        var registry = default_context_registry;
        if (comptime host_profile.js_host_workspace) {
            registry.instruction_files = self.workspace_host.instructionFiles();
        }
        return registry;
    }

    pub fn workspaceHostInfo(self: *const Self) ?*const js_host_workspace.Info {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.info();
        return null;
    }

    pub fn workspaceExecutor(self: *const Self) ?js_host_workspace.Executor {
        if (comptime host_profile.js_host_workspace) return self.workspace_host.executor();
        return null;
    }

    pub fn promptPolicy(_: *const Self, agent: *const agents.Agent) prompt_policy.Policy {
        var policy = builtin_context.prompt_policy;
        if (agent.profile.system_prompt) |system_prompt| policy.system_prompt = system_prompt;
        return policy;
    }

    pub fn slashRegistry(self: *const Self) command_specs.SlashRegistry {
        var registry = builtin_commands.slashRegistry();
        registry.argument_groups = .{ self.mcp.host_completion, self.launch_completion.entries, self.theme_catalog.completions() };
        return registry;
    }

    pub fn skillsCommandProvider(_: *const Self) skill_commands.Provider {
        return builtin_skills.command_provider;
    }

    pub fn urlOpener(_: *const Self) host.UrlOpener {
        return if (comptime host_profile.url_opening)
            url_opener.native_opener
        else if (comptime host_profile.js_host_url_open)
            js_host_url_opener.opener
        else
            host.unavailable_url_opener;
    }

    /// Saves the crash report for `err`. The caller owns the path and frees it
    /// with `app.alloc`; an error means the report was not saved.
    pub fn writeCrashReport(self: *Self, err: anyerror) anyerror!trace_report.SavedCrashReport {
        return trace_report.writeCrashReport(self, err);
    }

    /// The credits lookup of the instance on show, for `/credits`. The Token
    /// Pass check asks AI Gateway's own (`providerCredits(.gateway)`).
    pub fn creditsProvider(self: *const Self) gateway_provider.CreditsProvider {
        return self.providerSet()
            .select(provider_runtime.provider(self))
            .credits orelse gateway_provider.unavailable_credits_provider;
    }

    /// The stream provider of `agent`'s provider. Each instance runs on its
    /// own provider, so this never reads the first instance's.
    pub fn agentStreamProvider(self: *const Self, agent: *const agents.Agent) agent_stream_provider.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .agent_stream_or_unavailable();
    }

    /// Fixed low-cost model `agent`'s provider uses for session title
    /// generation; null when the provider does not support generated titles.
    pub fn sessionTitleModel(self: *const Self, agent: *const agents.Agent) ?[]const u8 {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .title_model;
    }

    pub fn providerCatalog(self: *Self, provider: model_provider.ProviderId) ?model_catalog.Provider {
        return self.providerSet().select(provider).model_catalog;
    }

    pub fn providerCredits(self: *const Self, provider: model_provider.ProviderId) ?gateway_provider.CreditsProvider {
        return self.providerSet().select(provider).credits;
    }

    pub fn cooperativeTransportPulse(self: *Self, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        if (try event_loop.pump_ready_input(
            self.terminal,
            &self.should_exit,
            RenderAppRuntime.eventLoopCallbacks(self),
        )) |exit_cause| {
            if (exit_cause == .input_closed) self.should_exit = true;
            return;
        }
        try WorkerAppRuntime.tick(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
        );
        try self.flushRequestedFrame();
    }

    pub fn secretStore(self: *const Self) host.SecretStore {
        return self.auth.secret_store;
    }

    pub fn clipboard(_: *const Self) host.Clipboard {
        return if (comptime host_profile.clipboard)
            native_host.clipboard
        else if (comptime host_profile.js_host_clipboard)
            js_host_clipboard.clipboard
        else
            host.unavailable_clipboard;
    }

    /// The title goes through the shell's one tty writer, after any bytes a
    /// busy terminal is still owed (`TranscriptRuntime.writeTerminalTitle`).
    pub fn terminalTitle(self: *const Self) host.TerminalTitle {
        return .{ .context = @constCast(self), .set_fn = setTerminalTitle, .clear_fn = clearTerminalTitle };
    }

    fn setTerminalTitle(context: ?*anyopaque, label: []const u8) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        var buffer: ui_render.TerminalTitleBuffer = undefined;
        self.shell.writeTerminalTitle(&self.metrics, ui_render.terminalTitleSequence(&buffer, label));
    }

    fn clearTerminalTitle(context: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(context.?));
        self.shell.writeTerminalTitle(&self.metrics, ui_render.terminal_title_clear_sequence);
    }

    pub fn hasProgramResumeToken() bool {
        return ui_program_resume.keptToken() != null;
    }

    pub fn putProgramResumeToken(environ: *std.process.Environ.Map) !bool {
        return ui_program_resume.putToken(environ);
    }

    pub fn programResumeToken() ?[]const u8 {
        return ui_program_resume.keptToken();
    }

    /// The name the terminal runs to resume: the bare name tx was started with,
    /// else the path of this binary written into `buffer`.
    pub fn programResumeExecutable(buffer: []u8) ?[]const u8 {
        if (ui_program_resume.programName()) |name| return name;
        var fixed = std.heap.FixedBufferAllocator.init(buffer);
        return self_exe.pathForPeerReexec(fixed.allocator()) catch null;
    }

    pub fn writeProgramStatus(self: *Self, report: []const u8) void {
        self.shell.writeProgramStatus(&self.metrics, report);
    }

    pub fn writeTerminalProgress(self: *Self, report: []const u8) void {
        self.shell.writeTerminalProgress(&self.metrics, report);
    }

    pub fn writeProgramResume(self: *Self, report: []const u8) void {
        self.shell.writeProgramResume(&self.metrics, report);
    }

    /// A quit the user chose: the next resume has no monitors to restart.
    pub fn clearMonitorRecord(self: *Self) void {
        if (comptime !host_target.is_wasm) {
            if (self.monitor_enabled) MonitorAppRuntime.clearRecord(self);
        }
    }

    pub fn clearProgramResume(self: *Self) void {
        SessionAppRuntime.clearProgramResume(self);
    }

    alloc: Allocator,
    /// Where `init` built the app before it returned a copy; zero for an app
    /// built any other way. `rebindAfterInit` checks that no field still
    /// points into that dead local (`checkNoPointerIntoInitLocal`).
    init_address: usize = 0,
    terminal: TerminalState = .{},

    auth: auth_runtime.Runtime = auth_runtime.Runtime.init(
        app_api_key_validator,
        app_oauth_transport,
        app_secret_store,
    ),
    /// Names the Rex session after the main chat's title, in a Rex tab.
    rex_rename: rex_rename.Renamer = .{},
    provider_selection: provider_runtime.Runtime = provider_runtime.Runtime.init(std.heap.c_allocator),
    model_cache: model_cache_runtime.Runtime = model_cache_runtime.Runtime.init(std.heap.c_allocator, builtin_gateway.models_path),
    /// Personal keyboard shortcuts from the profile, reloaded at turn ends.
    personal_shortcuts: personal_shortcut_runtime.State = .{},
    /// Replaced in `init` with the real home directory.
    usage_dashboard: usage.Dashboard = usage.Dashboard.init(std.heap.c_allocator, usage_host.unset),
    /// The `/credits` lookup in flight, if any.
    credits_lookup: credits_lookup.Lookup = .{},
    /// Whether the credential's team has Token Pass: the check that asks.
    token_pass_check: token_pass_check.State = .{},
    workspace_root: []u8 = &.{},
    workspace_identity: statusline_identity.Runtime = .{},
    workspace_host: WorkspaceHostRuntime = .{},
    workspace: app_workspace_runtime.State = .{},
    permission_engine: PermissionEngine = .{},
    permission_state: app_permission_runtime.State = .{},
    agent_step_limit: usize = default_max_agent_steps,
    web_fetch_runtime: web_fetch_runtime.Runtime = web_fetch_runtime.Runtime.init(.{}),
    web_search_runtime: web_search_runtime.Runtime = web_search_runtime.Runtime.init(.{
        .provider = if (host_profile.web_search) builtin_providers.native.gateway.tx_search else null,
    }),
    web_search_models_path: []const u8 = builtin_gateway.models_path,
    lifecycle_runtime: hooks.Runtime = hooks.Runtime.init(std.heap.c_allocator),
    lifecycle_view: hooks.RuntimeView = hooks.RuntimeView.empty(),
    /// The user's hooks runtime for this process, or null when hooks are off or on Wasm.
    user_hooks: UserHooksSlot = if (host_target.is_wasm) {} else null,
    notifications: builtin_hooks.notifications.State = .{},
    herdr: builtin_hooks.Client = .{},
    program_status: ui_program_status.Reporter = .{},
    terminal_progress: ui_terminal_progress.Reporter = .{},
    program_resume: ui_program_resume.Reporter = .{},
    rex_rule: rex_rule.Installer = .{},

    prompt_history: PromptHistoryRuntime = .{},
    requested_resume: ?cli_surface.ResumeTarget = null,
    t3_session: t3_app_runtime.State = .{},
    github_completion: if (host_target.is_wasm) void else github_completion.State = if (host_target.is_wasm) {} else .{},
    approval_screen: ApprovalScreenState = .{},

    should_exit: bool = false,
    input_runtime: InputRuntime = .{},
    terminal_input_runtime: TerminalInputRuntime = .{},
    /// The clipboard image read for /paste and Ctrl+V, off the input loop.
    clipboard_read: clipboard_read_mod.Runtime = .{},
    /// The main conversation's own state.
    main_agent: agents.Agent = .{},
    /// The agent the main loop is working for. Null means main, so `App` can
    /// move by value before the loop starts; a visit to main while a
    /// subagent is on screen points it at `main_agent`. Read only through
    /// `screenAgent`.
    screen_owner: ?*agents.Agent = null,
    /// Every agent the app runs besides the first instance: the other
    /// instances, in launch order, and the subagents, in the order they
    /// started, each marked by its role. Owned by
    /// `app_agents_runtime`.
    child_agents: std.ArrayList(*app_agents_runtime.ChildAgent) = .empty,
    /// The `screen_id` the next agent in `child_agents` gets; 0 is the
    /// first instance's. Owned by `app_agents_runtime`; main loop only, like
    /// the writes to `child_agents`.
    next_screen_id: u64 = 1,
    /// Whether an upgrade's restart waits for the turns to stop (Ctrl+G):
    /// the one fact every agent's worker reads, from when the agent comes to
    /// exist (`AgentsAppRuntime.shareRestartPhase`). Asked and taken back
    /// on the main loop by `app_agents_runtime` (`requestYields`,
    /// `cancelYields`).
    restart_phase: worker_runtime.RestartPhase = .{},
    /// What every instance starts from, and how many startup opens. Owned
    /// by `app_instances_runtime`.
    instances: app_instances_runtime.State = .{},
    /// The subagent on screen, or null while main is. Owned by
    /// `app_agents_runtime.zig`, which moves screens between agents.
    agent_on_screen: ?*app_agents_runtime.ChildAgent = null,
    /// Main's transcript, paced text, and draft while a subagent is on screen.
    main_screen: app_agents_runtime.ScreenSlot = .{},
    /// The subagent whose question main's prompt holds, while main is on
    /// screen. Owned by `app_agents_runtime.zig`.
    question_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The subagent whose approval main's prompt holds, while main is on
    /// screen. Owned by `app_agents_runtime.zig`.
    approval_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The subagent whose wait only the person can continue, while a view
    /// shows it as a card. Owned by `app_agents_runtime.zig`.
    wait_card_lender: ?*app_agents_runtime.ChildAgent = null,
    /// The Enter that answers a card is followed by one more, which must not
    /// submit the draft the card hid. Owned by `app_input_runtime.zig`.
    wait_card_enter_guard: wait_card.EnterGuard = .{},
    /// The agent the open model picker changes, while a view opened it for a
    /// subagent's wait. Owned by `app_agents_runtime.zig`.
    model_choice_target: ?*agents.Agent = null,
    /// How many subagent prompts have been asked, which orders them for the
    /// instance's screen. Owned by `app_agents_runtime.zig`.
    prompt_order: u64 = 0,
    /// Runs the subagent host hands to child agents. Owned by
    /// `app_agents_runtime`.
    child_handoffs: app_agents_runtime.Handoffs = .{},
    shell: TranscriptRuntime = .{},
    /// The sandbox policy for shell commands, loaded at startup when
    /// `experimental.sandbox_execution` is on. Null when it is off, or when the
    /// load ran out of memory. Destroyed at teardown, after the agents.
    sandbox_policy: ?*sandbox_policy.Policy = null,
    /// `experimental.monitor`, read once at startup. While it is off the
    /// monitor tool is not offered, the loop looks at no monitor, and no
    /// record or file of one is kept.
    monitor_enabled: bool = false,
    pacer: assistant_pacer.AssistantPacer = .{},

    terminal_client: terminal_client_runtime.Runtime = .{},

    upgrader: auto_upgrade.AutoUpgrade = .{},
    mcp: app_mcp_runtime.State = .{},
    /// What the last `/trust` listed, for `/trust yes` (app_folder_trust_runtime.zig).
    folder_trust: app_folder_trust_runtime.State = .{},
    /// The `/hook` verbs, run off the UI thread (app_hook_job_runtime.zig).
    hook_job: app_hook_job_runtime.State = .{},
    /// A setting change waiting for its ConfigChange hooks (app_hook_gate_runtime.zig).
    hook_gate: app_hook_gate_runtime.State = .{},
    mods: if (build_options.libtx) struct {} else app_mods_runtime.State = .{},
    theme_source: @import("core/themes/themes.zig").Source = .{},
    /// Every theme `/theme` and live mode flips applied, kept until exit
    /// (app_render_runtime.zig `redrawInTheme`).
    applied_themes: @import("core/shared/theme.zig").AppliedThemes = .{},
    /// The profiles `/launch` completes.
    launch_completion: app_profile_runtime.LaunchCompletion = .{},
    /// The themes `/theme` lists and completes.
    theme_catalog: @import("core/themes/themes.zig").Live = .{},
    /// What the live check last saw of the profile's theme.
    theme_sync: app_theme_runtime.State = .{},
    skills: skill_runtime.Runtime = .{},
    file_index: file_index_mod.FileIndex = .{},
    context_enabled: bool = true,
    context_limits: config_runtime.context_limits.Values = .{},
    /// Where built-in tools are offered, from the settings files.
    tool_placement: config_runtime.tool_placement.Overrides = .{},
    /// The built-in tools offered through toolbox, fixed for the process, so
    /// a conversation's tools never change while it runs.
    toolbox_behind: config_runtime.tool_placement.Behind = config_runtime.tool_placement.behindToolbox(.{}, &.{}),
    fast_mode: bool = false,
    auto_upgrade_enabled: bool = true,
    rex_resume_rule_enabled: bool = true,

    statusline_context: bool = false,
    statusline_session: bool = false,
    /// Resolved `session_titles` preference: generate a model-written session
    /// title from the first prompt of a fresh session.
    session_title_generation: bool = true,
    /// Resolved `rex_session_rename` preference: name the Rex session after
    /// the project folder once, at launch (T3 mode), or after the chat title.
    rex_session_rename_enabled: bool = true,
    /// Resolved `cache_warming` preference: ping a waiting Claude
    /// conversation's prompt cache so it stays alive.
    cache_warming: bool = true,

    metrics: Metrics = .{},
    pub fn screenAgent(self: anytype) @TypeOf(&self.main_agent) {
        agents.assertLoopThread(@returnAddress());
        return self.screen_owner orelse &self.main_agent;
    }

    pub fn anyMenuOrPickerActive(self: *const Self, agent: *const agents.Agent) bool {
        return RenderAppRuntime.anyMenuOrPickerActive(self, agent);
    }

    pub fn init(
        alloc: Allocator,
        launch: *cli_surface.InteractiveLaunch,
        auth_mode: credentials.AuthMode,
    ) !Self {
        var app = Self{
            .alloc = alloc,
            .auth = undefined,
            .usage_dashboard = undefined,
            .input_runtime = undefined,
            .shell = TranscriptRuntime.init(),
            .lifecycle_runtime = hooks.Runtime.init(alloc),
            .terminal_client = terminal_client_runtime.Runtime.init(if (comptime host_target.is_wasm)
                process_provider.unavailable_provider
            else
                shell_process_provider.provider),

            .main_agent = .{ .session_persistence = undefined, .session = undefined },
        };
        auth_runtime.Runtime.initIntoWithMode(
            &app.auth,
            app_api_key_validator,
            app_oauth_transport,
            app_secret_store,
            auth_mode,
        );
        app.usage_dashboard = usage.Dashboard.init(
            std.heap.c_allocator,
            usage_host.host(io_mod.homeDir() orelse ""),
        );
        app_session_runtime.Persistence.initInto(&app.main_agent.session_persistence);
        InputRuntime.initInto(&app.input_runtime);
        SessionRuntime.initInto(&app.main_agent.session, max_history_turns);
        app.main_agent.worker.trace_agent = "main";
        if (comptime host_profile.js_host_workspace) {
            app.workspace_host = js_host_workspace.Runtime.init(alloc) catch |err| blk: {
                if (err != error.WorkspaceUnavailable) {
                    debug_trace.logf("workspace", "js host workspace unavailable err={s}", .{@errorName(err)});
                }
                break :blk .{};
            };
        }
        if (comptime host_profile.js_host_prompt_history) {
            if (js_host_prompt_history.available()) {
                _ = app.prompt_history.initializeWithProvider(
                    app.prompt_history.enabled,
                    js_host_prompt_history.provider,
                );
            }
        }
        app.shell.notebook.max_transcript_bytes = max_transcript_bytes;
        if (launch.requested_resume) |target| {
            app.requested_resume = target;
            launch.requested_resume = null;
        }
        errdefer if (app.requested_resume) |*target| target.deinit(alloc);
        // The `tx "<prompt>"` prompt is the first instance's.
        app.main_agent.submission.launch_prompt = launch.initial_prompt;
        launch.initial_prompt = null;
        errdefer if (app.main_agent.submission.launch_prompt) |prompt| alloc.free(prompt);

        if (launch.modifiers.profile_name) |name| {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.applyLaunchProfile(&app, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            }
        }
        const launch_profile = &app.main_agent.profile.profile;
        const launch_model = app_profile_runtime.launchModel(
            launch.modifiers.model_override,
            launch.modifiers.provider_override != null,
            config_runtime.modelEnvOverride(),
            launch_profile.model,
        );
        app.init_address = @intFromPtr(&app);
        app.terminal_progress.enabled = ui_terminal_progress.supported();
        try BootstrapAppRuntime.bootstrap(
            &app,
            &app.main_agent,
            footer_rows,
            builtin_gateway.default_model,
            default_max_agent_steps,
            handle_sigwinch,
            .{
                .load_mcp_host = if (comptime host_target.is_wasm) null else builtin_mcp.loadHost,
                .skill_root_policy = if (comptime host_target.is_wasm) wasm_skill_root_policy else builtin_skills.root_policy,
                .terminal_title = app.terminalTitle(),
            },
            .{
                .provider = launch.modifiers.provider_override,
                .model = launch_model,
                .effort = launch.modifiers.effort_override orelse launch_profile.effort,
                .model_from_profile = launch.modifiers.model_override == null and launch_model != null,
                .effort_from_profile = launch.modifiers.effort_override == null and launch_profile.effort != null,
                .fast = launch.modifiers.fast_override,
                .ultrafast = launch.modifiers.ultrafast_override,
                .provider_order = launch.modifiers.provider_order_override,
                .provider_strict = launch.modifiers.provider_strict_override,
                .permission_mode = launch.modifiers.permission_override,
                .upgrade_relaunch = launch.upgrade_relaunch != null,
            },
        );
        errdefer app.deinit();
        if (launch.modifiers.profile_name != null) try ProfileAppRuntime.applyLaunchMode(&app);
        // The first instance is launched; startup opens the rest once the
        // app has its final address.
        try app.instances.seed.captureProfile(alloc, launch.modifiers.profile_name);
        app.instances.launched = 1;
        app.instances.startup_count = launch.modifiers.instances orelse app_instances_runtime.testHookCount();
        try WorkspaceAppRuntime.applyLaunch(
            &app,
            launch.modifiers.additional_directories,
            launch.modifiers.saved_directories_suppressed,
        );
        if (comptime !host_target.is_wasm) {
            app.provider_selection.ensureGatewayHttpPool();
            if (app.provider_selection.selection().provider == .gateway) {
                if (app.provider_selection.gateway_http_pool) |pool| {
                    pool.warmAsync(gateway_client.resolveChatUrlForWarmup(builtin_gateway.agentChatUrl()));
                }
            }
        }
        app.context_limits.applyCommandLine(launch.modifiers.context_limit_overrides);
        app.toolbox_behind = config_runtime.tool_placement.behindToolbox(app.tool_placement, launch.modifiers.tool_placement_overrides);
        // The launch profile narrowed main's tools before the tools behind
        // toolbox were placed; a tool it lists that now sits there needs
        // toolbox.
        if (launch.modifiers.profile_name != null) {
            if (comptime host_profile.tools) {
                try ProfileAppRuntime.narrowProfileTools(&app, &app.main_agent, builtin_tools.advertisement_set);
            }
        }
        if (comptime host_profile.durable_sessions or host_profile.js_host_sessions) {
            if (app.requested_resume != null) {
                const picks = app.requested_resume.? == .pick;
                const resumed = if (launch.upgrade_relaunch != null)
                    SessionAppRuntime.resumeRequestedSessionAfterUpgrade(
                        &app,
                        &app.main_agent,
                        app_version,
                        build_update_channel,
                        launch.upgrade_relaunch.?.previous_revision orelse "",
                        build_revision,
                    )
                else
                    SessionAppRuntime.resumeRequestedSession(&app, &app.main_agent);
                resumed catch |err| {
                    // Why a v1 session could not be converted, for the exit message (D61).
                    launch.resume_refusal = SessionAppRuntime.conversionRefusal(&app.main_agent, alloc, err);
                    return err;
                };
                // Resuming brings the session's whole host back:
                // with the startup instances, or once the picker has chosen.
                if (picks) app.instances.restore_on_pick = true else app.instances.restore_pending = true;
                SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
            } else if (launch.upgrade_relaunch) |relaunch| {
                SessionAppRuntime.writeUpgradeNotice(&app, app_version, build_update_channel, relaunch.previous_revision orelse "", build_revision) catch |err|
                    debug_trace.logf("session", "event=upgrade_notice_unavailable err={s}", .{@errorName(err)});
            } else {
                SessionAppRuntime.queueInterruptedTurnHint(&app);
            }
        }
        // tx has no release service for automatic updates.
        app.auto_upgrade_enabled = false;
        try HostConfigAppRuntime.restore(&app, &app.main_agent, builtin_modes.registry);
        SessionAppRuntime.syncTerminalTitle(&app, &app.main_agent);
        return app;
    }

    pub fn persistAcceptedModel(self: *App, model: []const u8) !void {
        HostConfigAppRuntime.persistModel(self, model);
    }

    pub fn persistAcceptedPermissionMode(self: *App, mode: PermissionMode) !void {
        HostConfigAppRuntime.persistPermissionMode(self, mode);
    }

    pub fn configureNotifications(self: *App, agent: *agents.Agent) !void {
        // Register herdr hooks before NotificationAppRuntime.configure freezes
        // the lifecycle runtime (its call to freeze() is the sole freeze site).
        try HerdrAppRuntime.configure(self, SessionAppRuntime.activeSessionId(agent));
        try NotificationAppRuntime.configure(self);
    }

    pub fn rebindAfterInit(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.rebindAfterMove(self, agent);
        // The phase lives in the app, so main's worker can point at it only
        // at the app's final address.
        AgentsAppRuntime.shareRestartPhase(self, agent);
        self.auth.picker_opening = .{ .context = self, .run = closeQueryMenusForAuthPicker };
        // The bootstrap set the one tty writer on `init`'s local app. Left
        // there, every terminal query, mode, and title would change the
        // queue of a stack frame that is gone.
        if (self.terminal.tty_writer != null) {
            self.terminal.tty_writer = .{ .shell = &self.shell, .metrics = &self.metrics };
        }
        // The WebAssembly terminal runs `/usage` fetches in its event loop,
        // which they pulse through the app while they wait.
        if (comptime host_target.is_wasm) {
            self.usage_dashboard.host = usage_host.cooperativeHost(App, self, self.usage_dashboard.host.home);
        }
        self.checkNoPointerIntoInitLocal();
    }

    /// Debug builds: panics when a word of the app still points into the
    /// local `init` built it in, which is gone once `init` returns. Each such
    /// pointer must be set again in `rebindAfterInit`. The check reads only
    /// the app's own bytes, not memory the app points to.
    fn checkNoPointerIntoInitLocal(self: *const App) void {
        if (comptime builtin.optimize != .debug) return;
        var first: InitLocalPointer = undefined;
        if (self.pointersIntoInitLocal(&first) == 0) return;
        std.debug.panic("app field {s} (+{d}) still points into the app init built, at its {s}; rebind it in rebindAfterInit", .{ appFieldAt(first.offset), first.offset, appFieldAt(first.target) });
    }

    /// A word of the app at `offset` that holds the address of `target`
    /// bytes into the local `init` built the app in.
    const InitLocalPointer = struct { offset: usize, target: usize };

    /// How many words of the app hold an address inside the local `init`
    /// built it in; `first`, when given, gets the first of them.
    fn pointersIntoInitLocal(self: *const App, first: ?*InitLocalPointer) usize {
        const old = self.init_address;
        if (old == 0 or old == @intFromPtr(self)) return 0;
        const words: []const usize = @as([*]const usize, @ptrCast(self))[0 .. @sizeOf(App) / @sizeOf(usize)];
        var found: usize = 0;
        for (words, 0..) |word, index| {
            const offset = index * @sizeOf(usize);
            if (offset == @offsetOf(App, "init_address")) continue;
            if (word < old or word >= old + @sizeOf(App)) continue;
            if (found == 0) if (first) |out| {
                out.* = .{ .offset = offset, .target = word - old };
            };
            found += 1;
        }
        return found;
    }

    fn appFieldAt(offset: usize) []const u8 {
        const info = @typeInfo(App).@"struct";
        inline for (info.field_names, info.field_types) |name, Field| {
            const start = @offsetOf(App, name);
            if (offset >= start and offset < start + @sizeOf(Field)) return name;
        }
        return "(padding)";
    }

    pub fn setNotificationPreferences(self: *App, next: app_notification_runtime.Preferences) void {
        NotificationAppRuntime.setPreferences(self, next);
    }

    /// Applies a `theme` setting value now; see `applyThemeSetting` in
    /// app_render_runtime.zig.
    pub fn applyThemeSetting(self: *App, value: ?[]const u8) !bool {
        return RenderAppRuntime.applyThemeSetting(self, value);
    }

    pub fn notificationPreferences(self: *const App) app_notification_runtime.Preferences {
        return NotificationAppRuntime.preferences(self);
    }

    pub fn soundMaxEnabled(self: *const App) bool {
        return NotificationAppRuntime.maxEnabled(self);
    }

    pub fn queueNotification(
        self: *App,
        notification: app_notification_runtime.Notification,
    ) void {
        NotificationAppRuntime.queue(self, notification);
    }

    /// Plays turn-end cues once the reply is shown and the work on screen is done.
    fn releaseHeldNotifications(self: *App) void {
        NotificationAppRuntime.presentationFinished(self);
    }

    pub fn flushNotifications(self: *App) void {
        NotificationAppRuntime.flush(self);
    }

    pub fn playStartupSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .bloom);
    }

    pub fn playCancelSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .press);
    }

    pub fn playInteractionSound(self: *App) void {
        NotificationAppRuntime.playCue(self, .click);
    }

    pub fn playInputClearedSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .release);
    }

    pub fn playSlashMenuSound(self: *App) void {
        NotificationAppRuntime.playMaxCue(self, .toggle);
    }

    /// A soft tick as a tool call starts, and a tone for how it ended.
    pub fn playToolLifecycleSound(self: *App, event: types.ToolLifecycleEvent) void {
        const cue: app_notification_runtime.Cue = switch (event) {
            .authoritative_started => .tool_start,
            .terminal => |terminal| switch (terminal.outcome.kind) {
                .completed => .tool_done,
                .failed, .denied => .tool_error,
                .cancelled, .deferred => return,
            },
            .provisional, .progress, .turn_finished => return,
        };
        NotificationAppRuntime.playToolCue(self, cue);
    }

    /// What the busiest open agent is doing, for herdr's pane state.
    pub fn agentsBusiest(self: *App) app_agents_runtime.Busiest {
        return AgentsAppRuntime.busiest(self);
    }

    /// Whether any agent's turn began or went on since the last call.
    pub fn agentsBeganWork(self: *App) bool {
        return AgentsAppRuntime.takeBeganWork(self);
    }

    /// An agent other than the one on screen that waits for the user, which
    /// an upgrade's restart must not stop. Its name may use `buf`.
    pub fn needsUserElsewhere(self: *App, buf: []u8) ?app_agents_runtime.BusyAgent {
        return AgentsAppRuntime.needsUserElsewhere(self, buf);
    }

    pub fn queuedWorkElsewhere(self: *App, buf: []u8) ?[]const u8 {
        return AgentsAppRuntime.queuedWorkElsewhere(self, buf);
    }

    /// Asks the running turns of every agent to stop at their next step
    /// boundary, for an upgrade's restart, an agent that comes to exist
    /// while the restart waits too (`AgentsAppRuntime.requestYields`).
    pub fn requestTurnYields(self: *App) void {
        AgentsAppRuntime.requestYields(self);
    }

    /// Lets the turns held for an upgrade's restart return.
    pub fn releaseTurnYields(self: *App) void {
        AgentsAppRuntime.releaseYields(self);
    }

    /// Takes back `requestTurnYields` when the upgrade's restart is cancelled.
    pub fn cancelTurnYields(self: *App) void {
        AgentsAppRuntime.cancelYields(self);
    }

    /// Whether a turn runs that the restart has not already held at its step boundary.
    pub fn anyTurnUnheld(self: *App) bool {
        return AgentsAppRuntime.anyTurnUnheld(self);
    }

    /// Whether any agent's turn still runs, which an upgrade's restart waits for.
    pub fn anyTurnRunning(self: *App) bool {
        return AgentsAppRuntime.anyTurnRunning(self);
    }

    pub fn screenSubagentsWorking(self: *App) bool {
        return AgentsAppRuntime.screenSubagentsWorking(self);
    }

    pub fn screenWorkGoing(self: *App) bool {
        return self.t3Stream().active or AgentsAppRuntime.screenWorkGoing(self);
    }

    /// Logs the queued work tx drops as it exits for an upgrade's restart.
    pub fn logHeldWorkForRestart(self: *App) void {
        AgentsAppRuntime.logHeldWork(self);
    }

    /// `agent`'s turn needs the user: an approval or a question.
    pub fn dispatchAttentionRequired(
        self: *App,
        agent: *agents.Agent,
        turn_id: u64,
        kind: hooks.AttentionKind,
    ) void {
        NotificationAppRuntime.dispatchAttentionRequired(self, SessionAppRuntime.activeSessionId(agent), turn_id, kind);
    }

    /// Must be called after init() returns so the AutoUpgrade thread
    /// captures a pointer to the final App location (not a temporary).
    pub fn startAutoUpgrade(self: *App) void {
        if (self.auto_upgrade_enabled) {
            self.upgrader.start(self.alloc, currentBuild());
        }
    }

    pub fn applyReadyUpgradeShortcut(self: *App, agent: *agents.Agent) !void {
        try UpgradeAppRuntime.applyReadyUpgrade(self, agent);
    }

    pub fn prepareResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareResumeHandoff(agent);
    }

    pub fn requestUpgradeRelaunch(
        self: *App,
        executable_path: []const u8,
    ) !void {
        try self.upgrader.requestRelaunch(executable_path);
    }

    pub fn requestResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.requestUpgradeResumeHandoff(agent);
    }

    pub fn cancelResumeHandoffForUpgrade(_: *App, agent: *agents.Agent) void {
        SessionAppRuntime.cancelUpgradeResumeHandoff(agent);
    }

    pub fn takeUpgradeRelaunchRequest(
        self: *App,
    ) ?auto_upgrade.RelaunchRequest {
        const request = UpgradeAppRuntime.takeRelaunchForExit(self);
        if (comptime !host_target.is_wasm) {
            if (request != null) closer.clearBeforeSave(&self.t3_session);
        }
        return request;
    }

    /// Native interactive exit. Runs only the work whose effects outlive the
    /// process: restoring the terminal, persisting the session, finishing
    /// durable credential saves, and terminating child processes. Memory and
    /// threads that hold no durable state are left for process exit, so a
    /// thread blocked on the network or a disk scan cannot hold the prompt.
    /// The caller must end the process without further teardown; the returned
    /// handoff is owned by the caller.
    pub fn shutdownForProcessExit(self: *App) app_session_runtime.ShutdownOutcome {
        // The process ends here, so every session closed below reports exit, whatever brought it here. A hangup
        // closes without setting should_exit, and its SessionEnd hooks would otherwise run as a switch.
        self.should_exit = true;
        // Shutdown is main's own; its subagents stop in stopChildren and
        // shutdownChildren. Main is named here, not found as the agent on
        // screen, so quitting from a subagent's screen stops main.
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        // Failed startups (no TTY, too small) never earn a shutdown report.
        const was_interactive = self.terminal.raw_enabled or self.terminal.signal_handler_installed;
        // Hand the terminal back first; nothing below renders. Keep close
        // handlers installed until persistence finishes (`TuiClose.tla` CloseSavesRequest).
        self.releaseTerminalForProcessExit();
        defer app_lifecycle.uninstallAbnormalExitHandlers();
        shutdown_trace.mark("terminal_released");
        if (comptime !host_target.is_wasm) {
            closer.runBeforeSave();
            self.github_completion.deinit(self.alloc);
        }

        // Exit never waits, not even for a sign-in refresh, which is never cut
        // off: a preparation or prompt refresh still running ends with the
        // process.
        self.auth.leaveProviderPreparationForExit();
        self.auth.leavePromptRefreshesForExit();
        // Client.deinit releases the herdr pane (clear agent + label) when enabled.
        self.herdr.deinit();
        self.stopStream(main_agent);
        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        self.upgrader.stopForProcessExit();
        self.rex_rule.stopForProcessExit();
        self.rex_rename.stopForProcessExit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);
        // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
        main_agent.mcp_call.end();
        main_agent.managed_executions.terminateForProcessExit();
        // Kills an osascript still exporting the clipboard and joins its worker.
        self.clipboard_read.deinit(self.alloc);
        shutdown_trace.mark("background_stops_requested");
        // Terminals belong to this process and end with it, with no prompt.
        // Subagents share this client, so theirs end here too. Ending them
        // also releases a worker waiting on one.
        self.terminal_client.closeOwnedTerminals();
        shutdown_trace.mark("terminals_ended");
        // Main's worker can be waiting on a subagent call.
        AgentsAppRuntime.stopChildren(self, .force);

        // The worker mutates session state, so it stops before persistence.
        if (main_agent.worker_thread) |thread| thread.join();
        shutdown_trace.mark("worker_thread_joined");
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        // Cancel a /usage or /credits fetch in flight before shutdown continues.
        self.usage_dashboard.deinit();
        self.credits_lookup.leaveForExit();
        // The Token Pass check never renews a sign-in, so stopping it
        // returns at once.
        self.token_pass_check.deinit();
        InputSubmitRuntime.clearPendingSubmission(self, main_agent, "shutdown");
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        // Process exit skips the model cache's deinit, so a waiting
        // `/model <name>` is dropped and traced here.
        self.model_cache.dropHeldModelQuery("shutdown");
        // Quitting from a subagent's screen resumes its instance.
        AgentsAppRuntime.liftResumeIntent(self);
        // Children close first: they borrow main's session store.
        AgentsAppRuntime.shutdownChildren(self);
        // The resume command is the first instance's, or the launched
        // instance's the user quit from, which its teardown kept.
        const resume_handoff = SessionAppRuntime.finalizePersistenceWithResumeHandoff(self, main_agent) orelse
            self.instances.takeExitHandoff();
        const shutdown_failure = main_agent.session_persistence.shutdown_failure;
        // These delete image snapshots and log discarded drafts.
        main_agent.worker.deinit(std.heap.c_allocator);
        self.clearPendingImages(main_agent);
        // Full-detail loads read saved results through the session store,
        // so their threads end before it closes.
        self.shell.stopBackgroundLoads();
        shutdown_trace.mark("transcript_loads_stopped");
        SessionAppRuntime.deinitPersistenceForProcessExit(self, main_agent);
        main_agent.question_prompt.deinit(self.alloc);
        shutdown_trace.mark("persistence_finalized");

        // Waits for an in-flight API key or credential save to land.
        self.auth.deinit(self.alloc);
        shutdown_trace.mark("credentials_saved");
        self.mcp.deinitForProcessExit();
        if (comptime !build_options.libtx) {
            self.mods.deinit();
            self.theme_source.deinit(self.alloc);
        }
        RenderAppRuntime.releaseAppliedThemes(self);
        shutdown_trace.mark("mcp_children_terminated");
        self.hook_gate.deinit();
        if (comptime !host_target.is_wasm) {
            // The check above holds the hook runtime, so the runtime ends after it. Its deinit stops the
            // hook processes still running, such as a SessionEnd hook from /new (R3.9).
            if (self.user_hooks) |*rt| rt.deinit();
            self.user_hooks = null;
        }
        self.hook_job.deinit();
        shutdown_trace.mark("hook_job_joined");
        self.folder_trust.deinit();
        if (comptime !build_options.libtx) command_auth.shutdown();
        shutdown_trace.mark("complete");
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
        return .{ .handoff = resume_handoff, .failure = shutdown_failure };
    }

    pub fn formatResumeHandoff(buffer: []u8, session_id: []const u8) ![]const u8 {
        return ui_render.formatResumeHandoff(buffer, session_id);
    }

    /// Full teardown for hosts that keep running after the shell ends, such as
    /// the cooperative host. Native interactive exit uses
    /// `shutdownForProcessExit`.
    pub fn deinit(self: *App) void {
        if (comptime !host_target.is_wasm) {
            closer.clearBeforeSave(&self.t3_session);
            self.t3_session.deinit(self.alloc);
            self.github_completion.deinit(self.alloc);
        }
        // Shutdown is main's own; its subagents stop in stopChildren and
        // shutdownChildren. Main is named here, not found as the agent on
        // screen, so quitting from a subagent's screen stops main.
        const main_agent = &self.main_agent;
        var shutdown_trace = app_lifecycle.ShutdownStageTrace.init();
        // Only real interactive sessions earn a shutdown report; failed
        // startups (no TTY, too small) reach deinit through errdefer and must
        // not write to the profile directory.
        const was_interactive = self.terminal.raw_enabled or self.terminal.signal_handler_installed;
        self.auth.stopProviderPreparation();
        // Client.deinit releases the herdr pane (clear agent + label) when enabled.
        self.herdr.deinit();
        self.stopStream(main_agent);
        shutdown_trace.mark("stop_stream");

        main_agent.worker.requestShutdown();
        SessionAppRuntime.requestPersistenceShutdown(main_agent);
        // Its commands' requests stop waiting for this thread first, so the stop below never waits on them.
        main_agent.mcp_call.end();
        main_agent.managed_executions.shutdown();
        self.terminal_client.closeOwnedTerminals();
        self.upgrader.stop();
        self.rex_rule.deinit();
        self.rex_rename.deinit();
        self.file_index.requestStop();
        WorkspaceAppRuntime.requestStop(self);
        shutdown_trace.mark("background_stops_requested");

        self.releaseTerminal();
        // Main's worker can be waiting on a subagent call.
        AgentsAppRuntime.stopChildren(self, .cooperative);
        if (main_agent.worker_thread) |thread| thread.join();
        shutdown_trace.mark("worker_thread_joined");
        // No agent turn can arm the warmer now, and its pings must stop
        // before the providers they use are released below. Each other
        // agent's session closed its own warmer with it.
        main_agent.session.closeCacheWarmer();
        WorkerAppRuntime.settleFinishedPromptsForShutdown(self, main_agent) catch |err| {
            SessionAppRuntime.recordShutdownFailure(main_agent, err);
        };
        self.terminal_client.deinit();
        main_agent.managed_executions.deinit();
        main_agent.monitors.deinit();
        self.clipboard_read.deinit(self.alloc);
        self.model_cache.deinit();
        self.usage_dashboard.deinit();
        self.credits_lookup.deinit();
        self.token_pass_check.deinit();
        InputSubmitRuntime.clearPendingSubmission(self, main_agent, "shutdown");
        InputSubmitRuntime.discardLaunchPrompt(self, "shutdown");
        // Children close first: they borrow main's session store.
        AgentsAppRuntime.shutdownChildren(self);
        SessionAppRuntime.finalizePersistence(self, main_agent);
        shutdown_trace.mark("persistence_finalized");
        main_agent.worker.deinit(std.heap.c_allocator);
        self.web_fetch_runtime.deinit(self.alloc);
        self.web_search_runtime.deinit();
        self.prompt_history.deinit(self.alloc);
        self.clearPendingImages(main_agent);
        main_agent.pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.terminal_input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        AgentsAppRuntime.deinitChildren(self);
        // Every agent and worker that could place a command has ended, so the policy can go.
        if (self.sandbox_policy) |loaded| loaded.destroy();
        self.sandbox_policy = null;
        self.instances.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        main_agent.session_title.deinit(self.alloc);
        SessionAppRuntime.deinitPersistence(self, main_agent);
        self.provider_selection.deinit();
        if (self.requested_resume) |*target| {
            target.deinit(self.alloc);
            self.requested_resume = null;
        }
        main_agent.session.deinit(self.alloc);
        self.permission_engine.deinit(self.alloc);
        app_permission_runtime.Runtime(App).deinitSessionGrants(self, main_agent);
        main_agent.approval_prompt.deinit(self.alloc);
        main_agent.question_prompt.deinit(self.alloc);

        main_agent.change_tracker.deinit(std.heap.c_allocator);
        for (main_agent.diff_entries.items) |*entry| entry.deinit(std.heap.c_allocator);
        main_agent.diff_entries.deinit(std.heap.c_allocator);
        self.hook_job.deinit();
        shutdown_trace.mark("hook_job_joined");
        self.folder_trust.deinit();
        self.mcp.deinit();
        if (comptime !build_options.libtx) {
            self.mods.deinit();
            self.theme_source.deinit(self.alloc);
        }
        RenderAppRuntime.releaseAppliedThemes(self);
        shutdown_trace.mark("mcp_deinit");
        self.launch_completion.deinit();
        self.theme_catalog.deinit(self.alloc);
        self.skills.deinit(std.heap.c_allocator);
        main_agent.context_snapshot.deinit(self.alloc);
        self.main_agent.profile.deinit();
        self.file_index.deinit(std.heap.c_allocator);
        self.lifecycle_runtime.deinit();
        if (comptime !host_target.is_wasm) {
            // The check holds the hook runtime, so it ends first (cancel, then join).
            self.hook_gate.deinit();
            if (self.user_hooks) |*rt| rt.deinit();
        }

        self.auth.deinit(self.alloc);
        WorkspaceAppRuntime.deinit(self);
        self.workspace_identity.deinit(self.alloc);
        if (self.workspace_root.len > 0) self.alloc.free(self.workspace_root);
        shutdown_trace.mark("complete");
        if (was_interactive) app_lifecycle.writeLastShutdownReport(self.alloc, &shutdown_trace);
    }

    /// Ends tx as a closed window while any agent's turn runs: main's,
    /// another instance's, or a subagent's (`app_lifecycle.closeOnHangup`);
    /// returns when no turn is running.
    pub fn closeOnHangup(self: *App) void {
        const owned_t3_thread = if (comptime host_target.is_wasm) false else self.t3_session.ownsThread();
        app_lifecycle.closeOnHangup(owned_t3_thread or AgentsAppRuntime.anyTurnProcessing(self));
    }

    pub fn releaseTerminal(self: *App) void {
        if (!self.terminal.raw_enabled and !self.terminal.signal_handler_installed) return;
        app_lifecycle.shutdownInteractiveShell(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    pub fn releaseTerminalForProcessExit(self: *App) void {
        if (!self.terminal.raw_enabled and !self.terminal.signal_handler_installed) return;
        app_lifecycle.shutdownInteractiveShellForProcessExit(
            &self.terminal,
            &self.shell,
            &self.metrics,
            self.terminalTitle(),
        );
    }

    pub fn flushBeforeBlockingExternalWork(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn suspendToJobControl(self: *App) !void {
        try self.flushBeforeBlockingExternalWork();
        // Suspending clears tx's terminal title and status records; report
        // them again on resume.
        self.terminalTitle().clear();
        defer SessionAppRuntime.syncTerminalTitle(self, agents.screenAgentOf(self));
        defer self.terminal_progress.invalidate();
        defer self.program_status.invalidate();
        defer AgentsAppRuntime.invalidateSubagentStatus(self);
        try SessionAppRuntime.suspendToJobControl(self, footer_rows);
        // The suspend restore turned theme notifications off, and the theme
        // may have changed while tx was stopped.
        self.terminal_input_runtime.terminal_theme_monitor.requestRearm();
    }

    pub fn ensurePromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitPromptCredential(self, agent);
    }

    pub fn admitQueuedPromptCredential(self: *App, agent: *agents.Agent) !bool {
        return AuthAppRuntime.admitQueuedPromptCredential(self, agent);
    }

    pub fn adoptRenewedCredential(self: *App, renewed: *const credentials.Credential) !void {
        try AuthAppRuntime.adoptRenewedCredential(self, renewed);
    }

    pub fn restoreSessionCredential(self: *App, previous_provider: model_provider.ProviderId) !void {
        try AuthAppRuntime.restoreSessionCredential(self, previous_provider);
    }

    pub fn startPromptCredentialPrewarm(self: *App) void {
        if (comptime !host_target.is_wasm) {
            AuthAppRuntime.startPromptCredentialPrewarm(self);
        }
    }

    pub fn collectPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.collectPendingPromptCredential(self, agent);
    }

    pub fn retryPendingPromptCredential(
        self: *App,
        agent: *agents.Agent,
    ) !app_auth_runtime.PendingPromptCredentialReadiness {
        return AuthAppRuntime.retryPendingPromptCredential(self, agent);
    }

    pub fn runProviderCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runProviderCommand(self, agent);
    }

    pub fn requestPromptRetryAfterAuth(_: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.requestPromptRetryAfterAuth(agent);
    }

    pub fn cancelPromptRetryAfterAuth(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.cancelPromptRetryAfterAuth(self, agent);
    }

    pub fn resumePromptAfterAuth(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.resumePromptAfterAuth(self, agent, max_prompt_history);
    }

    pub fn beginRecoverySignIn(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.beginRecoverySignIn(self, agent);
    }

    pub fn closeRecoverySignInForStoredLogin(self: *App, source: credentials.Source) !void {
        try AuthAppRuntime.closeRecoverySignInForStoredLogin(self, source);
    }

    pub fn runLoginCommand(self: *App, agent: *agents.Agent) !void {
        try AuthAppRuntime.runLoginCommand(self, agent);
    }

    pub fn runLogoutCommand(self: *App, agent: *agents.Agent, target: []const u8) !void {
        try AuthAppRuntime.runLogoutCommand(self, agent, target);
    }

    pub fn applyAuthPickerChoice(self: *App, agent: *agents.Agent, choice: auth_runtime.Choice) !void {
        try AuthAppRuntime.applyPickerChoice(self, agent, choice);
    }

    pub fn selectCredentialSource(self: *App, source: credentials.Source) !bool {
        return AuthAppRuntime.selectCredentialSource(self, source);
    }

    pub fn run(self: *App) !void {
        if (comptime !host_target.is_wasm) {
            if (self.usesT3Session()) closer.setBeforeSave(.{
                .context = &self.t3_session,
                .run = t3_app_runtime.State.settleOnClose,
            });
        }
        const callbacks = RenderAppRuntime.eventLoopCallbacks(self);
        // A command's `tx mcp call` asks the loop to build its context, so it
        // wakes the loop instead of waiting for its idle poll.
        agents.setMcpCallWake(shell_runtime.wakeLoop);
        while (true) {
            const exit_cause = try event_loop.run(
                self.terminal,
                &self.should_exit,
                loop_timeout.active_ms,
                callbacks,
            );
            switch (exit_cause) {
                .requested_exit => return,
                .input_closed => return error.TerminalInputClosed,
            }
        }
    }

    pub fn loopOwedOutputHandle(ctx: *anyopaque) ?std.posix.fd_t {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.shell.owedOutputHandle();
    }

    pub fn loopPollTimeoutMs(ctx: *anyopaque, default_timeout_ms: i32) i32 {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (comptime !host_target.is_wasm) {
            return loop_timeout.timeoutMs(self.loopTimeoutFacts());
        }
        return if (self.pacer.hasPending()) default_timeout_ms else loop_timeout.idle_wasm_ms;
    }

    fn loopTimeoutFacts(self: *App) loop_timeout.Facts {
        return .{
            .next_iteration_due = self.takeDrainContinuationDue() or
                self.screenAgent().session_persistence.session_picker_open.replayDue(),
            .first_frame_pending = self.shell.render_requests.hasReason(.first_frame),
            .auth_refresh_active = self.auth.sourceInventoryRefreshActive(),
            .skills_refresh_active = self.skills.refreshActive(),
            .transcript_page_work_active = self.fullTranscriptFocusedWorkActive(),
            .file_listing_hold_pending = InputAppRuntime.fileListingHoldPending(self, app_permission_runtime.monotonicMillis()),
            .pending_input_restore_active = self.pendingInputRestoreActive(),
            .render_pending = self.shell.render_requests.hasPending(),
            .animation_visible = self.shell.render_requests.animation_visible,
            .pacer_pending = self.pacer.hasPending(),
            .agent_active = self.anyAgentLoopActive(),
            .input_pending = self.terminal_input_runtime.hasPendingTerminalInput() or
                self.terminal_input_runtime.native_clear_probe.active() or
                InputAppRuntime.terminalPasteActive(self),
            .gesture_armed = self.anyInputGestureArmed(),
            .resize_pending = resize_interlock.resizePending() or !shell_runtime.resizeLifecycleIdle(&self.shell),
            .open_ui_waiting = self.openUiWaitingForBackground(),
        };
    }

    /// A theme change waits while any agent's picker open replays or
    /// finalizes a transcript, since the worker's finalize reads the theme
    /// (`SessionPickerOpen.holdsTheme`).
    fn sessionPickerOpenHoldsTheme(self: *App) bool {
        if (self.main_agent.session_persistence.session_picker_open.holdsTheme()) return true;
        for (self.child_agents.items) |child| {
            if (child.agent.session_persistence.session_picker_open.holdsTheme()) return true;
        }
        return false;
    }

    fn anyAgentLoopActive(self: *App) bool {
        if (AgentsAppRuntime.firstOpen(self) and agentLoopActive(&self.main_agent)) return true;
        for (self.child_agents.items) |child| {
            if (agentLoopActive(&child.agent)) return true;
        }
        return false;
    }

    fn agentLoopActive(agent: *agents.Agent) bool {
        return agent.stream.active or agent.worker.isProcessing() or agent.worker.hasPendingEvents();
    }

    fn anyInputGestureArmed(self: *const App) bool {
        const gestures = self.input_runtime.gestures;
        return gestures.ctrlCExitArmed() or
            gestures.escapeClearArmed() or
            gestures.escapeInterruptArmed();
    }

    fn openUiWaitingForBackground(self: *App) bool {
        const picker = &self.input_runtime.picker.file_completion;
        const file_listing_in_flight = picker.active and !picker.indexed and picker.directory_request != null;
        // A held `/model <name>` applies as soon as its load ends.
        const model_loading = (self.model_cache.menu.active or self.model_cache.holdsModelQuery()) and self.model_cache.isLoading();
        const mcp_loading = self.mcp.host_menu.active and self.mcp.host_menu_tools == .loading;
        const session_picker = &self.screenAgent().session_persistence.session_picker;
        const session_loading = session_picker.isLoading() or
            (session_picker.active and session_picker.loading_more) or
            self.screenAgent().session_persistence.session_picker_open.busy();
        return self.input_runtime.usage_menu.active or
            file_listing_in_flight or
            model_loading or
            mcp_loading or
            session_loading;
    }

    /// Whether any agent's budgeted drain put events back for the loop's next
    /// turn, which then polls without waiting. Takes every agent's flag.
    fn takeDrainContinuationDue(self: *App) bool {
        var due = self.main_agent.worker.takeDrainContinuationDue();
        for (self.child_agents.items) |child| {
            if (child.agent.worker.takeDrainContinuationDue()) due = true;
        }
        return due;
    }

    fn fullTranscriptFocusedWorkActive(self: *App) bool {
        return self.shell.fullTranscriptFocusedWorkActive() or
            (self.shell.fullTranscriptOpenOrOpening() and
                self.screenAgent().session_persistence.transcript_archive_read.busy());
    }

    fn pendingInputRestoreActive(self: *App) bool {
        if (comptime !host_profile.durable_sessions) return false;
        return self.screenAgent().session_persistence.pending_input_restore.needsFastPoll();
    }

    fn processNextCooperativePrompt(self: *App, agent: *agents.Agent) !void {
        if (comptime !host_target.is_wasm) return;
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, agent);
        try app_process_runtime.Runtime(App).processNextCooperativePrompt(
            self,
            agent,
            app_callbacks.Bindings(App).workerEventHandlers(agent),
            flushRequestedFrame,
        );
        try SessionAppRuntime.settlePendingLiveSessionTransition(self, agent);
    }

    fn flushRequestedFrame(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(self, self.screenAgent());
    }

    pub fn handleCommand(self: *App, cmd: []const u8) !void {
        try app_commands.Handlers(App).route(self, cmd);
    }

    pub fn clearPendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.clearPendingImages(self, agent);
    }

    pub fn releasePendingImages(self: *App, agent: *agents.Agent) void {
        InputAppRuntime.releasePendingImages(self, agent);
    }

    pub fn nextImageId(_: *App, agent: *agents.Agent) usize {
        return image_attachments.allocateImageId(&agent.next_image_id);
    }

    pub fn peekNextImageId(_: *const App, agent: *const agents.Agent) usize {
        return agent.next_image_id;
    }

    pub fn captureImageAttachment(self: *App, agent: *agents.Agent, attachment: *types.ImageAttachment) !void {
        try SessionAppRuntime.captureImageAttachment(self, agent, attachment);
    }

    pub fn enqueuePrompt(self: *App, agent: *agents.Agent, prompt: []const u8) !bool {
        return self.enqueuePromptWithSkillBindings(agent, prompt, &.{});
    }

    pub fn enqueuePromptWithSkillBindings(self: *App, agent: *agents.Agent, prompt: []const u8, skill_tokens: []const registered_entities.SkillTokenSpan) !bool {
        // The user typed it, on this agent's screen.
        return self.enqueueAuthoredPrompt(agent, prompt, skill_tokens, .user);
    }

    /// Queues the message a subagent's parent sent to start its run. The
    /// parent wrote it, so the turn trusts only the user's words the run
    /// carries from the parent, never this text (R4.4).
    pub fn enqueueParentMessage(self: *App, agent: *agents.Agent, message: []const u8) !bool {
        return self.enqueueAuthoredPrompt(agent, message, &.{}, .parent);
    }

    fn enqueueAuthoredPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(prompt);

        if (debug_trace.isScopeEnabled("prompt")) {
            debug_trace.logf(
                "prompt",
                "enqueue bytes={d} stream_active={s} queued_before={d} preview=\"{s}\"",
                .{
                    prompt.len,
                    if (agent.stream.active) "true" else "false",
                    agent.worker.queuedPromptCount(),
                    debug_trace.preview(prompt, 120),
                },
            );
        }
        if (!try self.snapshotAndAdmitInteractivePromptWithSkillBindings(
            agent,
            prompt,
            skill_tokens,
            author,
        )) return false;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
        return true;
    }

    /// A prompt the user submitted is activity, so a stale or failed model
    /// catalog refetches in the background. Only these submission paths call
    /// it: a recovery continuation can queue during startup, before the App
    /// reaches the address a fetch thread may hold. Cooperative hosts fetch
    /// inline and skip it.
    fn noteModelCatalogActivity(self: *App) void {
        if (comptime !host_profile.cooperative_agent) self.startModelCacheWarmup();
    }

    pub fn adoptPendingUserPrompt(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try self.writeUserPromptCardWithSkillBindings(
            agent,
            .{ .text = draft.prompt, .images = draft.images },
            &.{},
            draft.skill_display_spans,
        );
    }

    pub fn finalizePendingSubmission(
        self: *App,
        agent: *agents.Agent,
        draft: *const input_submit_runtime.PendingPromptDraft,
    ) !void {
        try AgentAppRuntime.refreshProjectContext(self, agent);
        self.noteModelCatalogActivity();
        agent.session.setConversationLanguageFromUserMessage(draft.prompt);

        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(
            self.alloc,
            draft.skill_display_spans,
        );
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        if (!try self.snapshotAndQueuePrompt(
            agent,
            draft.prompt,
            skill_tokens,
            null,
            draft.images,
            draft.turn_id,
            true,
        )) return error.PendingPromptQueueRejected;
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn notePendingFrameCommitted(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.noteCommittedFrame(self, agent);
    }

    pub fn acceptPresentedPrompt(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        try InputSubmitRuntime.acceptPresentedPrompt(self, agent, turn_id);
    }

    pub fn cancelPendingSubmission(self: *App, agent: *agents.Agent) bool {
        return InputSubmitRuntime.cancelPendingSubmission(self, agent);
    }

    pub fn clearPendingSubmission(self: *App, agent: *agents.Agent, reason: []const u8) void {
        InputSubmitRuntime.clearPendingSubmission(self, agent, reason);
    }

    pub fn clearPendingSubmissionForSessionTransition(self: *App, agent: *agents.Agent) void {
        InputSubmitRuntime.clearPendingSubmissionForSessionTransition(self, agent);
    }

    pub fn writeUserPromptCard(self: *App, agent: *agents.Agent, user: types.UserTurn) !void {
        try self.writeUserPromptCardWithSpacing(user, agent.session.historyLen() > 0);
    }

    pub fn writeUserPromptCardWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        user: types.UserTurn,
        skill_bindings: []const worker_runtime.SkillBinding,
        skill_display_spans: []const worker_runtime.SkillDisplaySpan,
    ) !void {
        _ = skill_bindings;
        const skill_tokens = try promptCardSkillTokensFromDisplaySpans(self.alloc, skill_display_spans);
        defer if (skill_tokens.len > 0) self.alloc.free(skill_tokens);
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, agent.session.historyLen() > 0, skill_tokens);
    }

    pub fn writeUserPromptCardWithSpacing(self: *App, user: types.UserTurn, has_prior_turns: bool) !void {
        try self.writeUserPromptCardWithSpacingAndSkillTokens(user, has_prior_turns, &.{});
    }

    pub fn writeUserPromptCardWithSpacingAndSkillTokens(
        self: *App,
        user: types.UserTurn,
        has_prior_turns: bool,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !void {
        // A turn a subagent's report or message started is not the user's
        // words, so it shows as a finished subagent call, as the parent's
        // own calls do.
        if (try subagent_reports.row(self.alloc, user)) |shown| {
            defer shown.deinit(self.alloc);
            const entry_id = try self.writeCompletedToolStatusReturningEntryId(shown.outcome, shown.status, true);
            try self.shell.attachSubagentReportDetail(self.alloc, entry_id, subagent_reports.Row.call, shown.result(io_mod.milliTimestamp()));
            return;
        }
        _ = try self.shell.writeUserPromptCard(
            self.alloc,
            &self.metrics,
            user,
            has_prior_turns,
            skill_tokens,
        );
    }

    pub fn stopStream(self: *App, agent: *agents.Agent) void {
        agent.stream = .{};
        self.shell.resetCommandOutputDisplay(self.alloc, "stream stopped");
        self.shell.render_requests.request(.footer);
    }

    pub fn clearSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.clearSession(self, agent);
    }

    pub fn newSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.newSession(self, agent);
    }

    pub fn resetSession(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.resetSession(self, agent);
    }

    pub fn prepareLiveSessionResume(self: *App, agent: *agents.Agent) !void {
        try SessionAppRuntime.prepareLiveSessionResume(self, agent);
    }

    pub fn finishLiveSessionResume(self: *App) !void {
        try SessionAppRuntime.finishLiveSessionResume(self);
    }

    pub fn startResumedSessionWarmup(self: *App) void {
        SessionAppRuntime.startResumedSessionWarmup(self);
    }

    /// Sends the request a resumed session left unfinished, once the worker
    /// runs.
    pub fn startPendingResume(self: *App, agent: *agents.Agent) void {
        SessionAppRuntime.startPendingResume(self, agent);
    }

    /// Queues the turn that continues one a previous tx process stopped: one
    /// that yielded between steps for an upgrade's restart, or one a crash or
    /// a close stopped. It goes on from `checkpoint` as the same turn; the
    /// model reads the resume notice in the checkpoint's steering, if the stop
    /// left one, and no `<session_resumed>` note. The transcript shows the
    /// resume line instead of a user card. `resumed` lets the recovery module
    /// decide how the first request goes (`tests/tla/recovery/Resume.tla`).
    pub fn queueContinuedTurn(
        self: *App,
        agent: *agents.Agent,
        checkpoint: *const session_codec.RecoveryCheckpoint,
        resumed: types.RecoveryResume,
        kind: continuation.Stop,
    ) !void {
        // The same project instructions the turn sent before the restart, so
        // the prompt before each signed thinking block is unchanged. This runs
        // in a fresh process, whose context snapshot is still empty.
        try AgentAppRuntime.refreshProjectContext(self, agent);
        // The turn keeps who opened it. One a subagent's report opened stays
        // the subagent's, so its text never stands as the user's request in
        // auto mode's review (R4.4).
        var queued = try self.snapshotPrompt(agent, checkpoint.user.text, checkpoint.user.author, &.{}, checkpoint, null, 0, false);
        errdefer releaseUnadmittedPrompt(agent, queued);
        queued.resumed.request = resumed;
        queued.resumed.stop = kind;
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        WorkerAppRuntime.syncState(
            self,
            agent,
            app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent),
        );
    }

    pub fn resumeSelectedSession(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.resumeSelectedSession(self, agent);
    }

    /// As the picker's open installs its session: whether this is the
    /// startup picker, which resumes a whole host, where an in-app
    /// `/resume` brings back only the session chosen. Asked once. A
    /// conversation that saves no session also has none, so only one
    /// before any conversation began is the startup picker's.
    pub fn takeStartupPickerGroupRestore(self: *App, agent: *agents.Agent) bool {
        const startup_pick = self.instances.restore_on_pick and agent == &self.main_agent and
            SessionAppRuntime.activeSessionId(agent) == null and agent.session_persistence.conversation == 0;
        if (agent == &self.main_agent) self.instances.restore_on_pick = false;
        return startup_pick;
    }

    pub fn restoreStartupPickerGroup(self: *App) void {
        InstancesAppRuntime.restoreGroup(self);
    }

    pub fn submitForkMenu(self: *App, agent: *agents.Agent, bring: ?bool) !?[]u8 {
        return SessionAppRuntime.submitForkMenu(self, agent, bring);
    }

    pub fn loadMoreSessionPicker(self: *App, agent: *agents.Agent) !bool {
        return SessionAppRuntime.loadMoreSessionPicker(self, agent);
    }

    pub fn beginResumeProjection(self: *App, agent: *agents.Agent) !ResumeProjection {
        return ResumeProjection.init(
            self.alloc,
            &self.shell,
            io_mod.milliTimestamp(),
            agent.next_diff_id,
        );
    }

    pub fn installResumeProjection(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        holds_previous_cycle: bool,
    ) !void {
        return self.installResumeProjectionInto(agent, projection, &self.shell, holds_previous_cycle);
    }

    /// `installResumeProjection` into `target`: the agent in context takes
    /// the projection's diffs, and `target` its transcript.
    /// `holds_previous_cycle` when the replayed turns are the cycle before
    /// the newest compaction.
    pub fn installResumeProjectionInto(
        self: *App,
        agent: *agents.Agent,
        projection: *ResumeProjection,
        target: *TranscriptRuntime,
        holds_previous_cycle: bool,
    ) !void {
        const c_alloc = std.heap.c_allocator;
        try agent.diff_entries.ensureUnusedCapacity(
            c_alloc,
            projection.pending_diffs.items.len,
        );
        for (projection.pending_diffs.items) |entry| {
            agent.diff_entries.appendAssumeCapacity(entry);
        }
        projection.pending_diffs.clearRetainingCapacity();
        agent.next_diff_id = projection.next_diff_id;
        projection.install(target);
        try target.transcriptWindowResumed(self.alloc, holds_previous_cycle);
    }

    pub fn historicalToolActivityKind(
        self: *App,
        agent: *agents.Agent,
        call: types.ToolCall,
    ) types.ToolActivityKind {
        return tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
    }

    pub fn commitStartupResumeReplayAnchor(self: *App) !void {
        try self.flushRequestedFrame();
    }

    pub fn flushDirectTerminalShutdownOutcome(self: *App) !void {
        try RenderAppRuntime.flushRequestedFrame(@as(*Self, self), self.screenAgent());
    }

    fn snapshotAndAdmitInteractivePromptWithSkillBindings(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        author: types.MessageAuthor,
    ) !bool {
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            author,
            skill_tokens,
            null,
            null,
            0,
            false,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.admitInteractivePrompt(std.heap.c_allocator, queued);
        return true;
    }

    fn snapshotAndQueuePrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !bool {
        // The user submitted it: `finalizePendingSubmission` is its only caller.
        const queued = try self.snapshotPrompt(
            agent,
            prompt,
            .user,
            skill_tokens,
            recovery_checkpoint,
            prompt_images,
            turn_id,
            user_prompt_already_presented,
        );
        errdefer releaseUnadmittedPrompt(agent, queued);
        try agent.worker.enqueuePrompt(std.heap.c_allocator, queued);
        return true;
    }

    /// Frees a prompt the worker refused, giving back the stale shell handles
    /// note it took so the next prompt carries it.
    fn releaseUnadmittedPrompt(agent: *agents.Agent, queued: worker_runtime.QueuedPrompt) void {
        if (queued.stale_shell_handles) agent.session.returnStaleShellHandles(queued.turn_id);
        worker_runtime.freeQueuedPrompt(std.heap.c_allocator, queued);
    }

    // Caller owns the returned prompt until worker admission succeeds.
    fn snapshotPrompt(
        self: *App,
        agent: *agents.Agent,
        prompt: []const u8,
        /// Who wrote `prompt`. The turn's trusted context reads it when the
        /// turn starts (`auto_classifier_context.forTurn`).
        author: types.MessageAuthor,
        skill_tokens: []const registered_entities.SkillTokenSpan,
        recovery_checkpoint: ?*const session_codec.RecoveryCheckpoint,
        prompt_images: ?[]const types.ImageAttachment,
        turn_id: u64,
        user_prompt_already_presented: bool,
    ) !worker_runtime.QueuedPrompt {
        // A subagent's turn runs under its run's admission: its model,
        // provider, permissions, and credential, never main's. One that runs
        // on main's credential has its first task titled as main's first
        // prompt is; one with a credential of its own keeps the title its
        // task gives it. An instance's turn uses its own model and provider:
        // the app's selection for the first, a launched one's own session
        // choice.
        const child_run = agent.child_run;
        const titled_like_main = if (child_run) |current| current.credential == null else true;
        if (recovery_checkpoint == null and titled_like_main) {
            SessionAppRuntime.maybeStartSessionTitleGeneration(self, agent, prompt);
        }
        const source_images = if (recovery_checkpoint) |checkpoint|
            checkpoint.user.images
        else if (prompt_images) |images|
            images
        else
            agent.pending_images.items;

        const prompt_copy = try std.heap.c_allocator.dupe(u8, prompt);
        errdefer std.heap.c_allocator.free(prompt_copy);

        const model_copy = try std.heap.c_allocator.dupe(u8, if (child_run) |active_run|
            active_run.admission.model
        else
            provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model_copy);

        const gateway_credential: auth_runtime.GatewayCredential = if (child_run) |active_run| routed: {
            const credential = active_run.credential orelse break :routed self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
            break :routed .{
                .api_key = credential.token,
                .gateway_team = credential.gatewayTeam(),
                .source = credential.source,
                .team_slug = credential.team_slug,
            };
        } else self.auth.queuedPromptCredential() orelse return error.MissingApiKey;
        const api_key_copy = if (gateway_credential.api_key) |api_key|
            try std.heap.c_allocator.dupe(u8, api_key)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key_copy);

        const gateway_team_copy = if (gateway_credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team_copy) |team| std.heap.c_allocator.free(team);
        const gateway_team_label_copy = if (gateway_credential.team_slug) |slug|
            try std.heap.c_allocator.dupe(u8, slug)
        else
            null;
        errdefer if (gateway_team_label_copy) |label| std.heap.c_allocator.free(label);
        const account_id_value = if (child_run) |active_run|
            if (active_run.credential) |credential| credential.accountId() else self.auth.accountId()
        else
            self.auth.accountId();
        const account_id_copy = if (account_id_value) |account_id|
            try std.heap.c_allocator.dupe(u8, account_id)
        else
            null;
        errdefer if (account_id_copy) |account_id| std.heap.c_allocator.free(account_id);

        const authorized_image_catalog = if (recovery_checkpoint) |checkpoint| blk: {
            const history_catalog = try agent.session.snapshotImageCatalog(std.heap.c_allocator, &.{});
            defer types.freeImageAttachmentSlice(std.heap.c_allocator, history_catalog);
            break :blk try session_runtime.merge_image_catalog_history_turn(
                std.heap.c_allocator,
                history_catalog,
                checkpoint.interruptedTurn(),
            );
        } else try agent.session.snapshotImageCatalog(std.heap.c_allocator, source_images);
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, authorized_image_catalog);

        const history_copy = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history_copy);

        const images_copy = try types.dupeImageAttachmentSlice(
            std.heap.c_allocator,
            source_images,
        );
        errdefer types.freeImageAttachmentSlice(std.heap.c_allocator, images_copy);

        var recovery_checkpoint_copy = if (recovery_checkpoint) |checkpoint|
            try checkpoint.dupe(std.heap.c_allocator)
        else
            null;
        errdefer if (recovery_checkpoint_copy) |*checkpoint|
            checkpoint.deinit(std.heap.c_allocator);

        const grants_copy = if (child_run) |active_run|
            try types.dupePermissionGrantSlice(std.heap.c_allocator, active_run.admission.grants)
        else
            try app_permission_runtime.Runtime(App).copyGrants(self, agent, std.heap.c_allocator);
        errdefer types.freePermissionGrantSlice(std.heap.c_allocator, grants_copy);

        var context_snapshot_copy = if (self.context_enabled)
            try agent.context_snapshot.dupe(std.heap.c_allocator)
        else
            context_contract.GatheredContextSnapshot{};
        errdefer context_snapshot_copy.deinit(std.heap.c_allocator);

        const skill_bindings = try dupeUniqueSkillBindingsFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillBindings(std.heap.c_allocator, skill_bindings);

        const skill_display_spans = try dupeSkillDisplaySpansFromTokens(std.heap.c_allocator, skill_tokens);
        errdefer worker_runtime.freeSkillDisplaySpans(std.heap.c_allocator, skill_display_spans);

        const work_id_copy: ?[]u8 = if (agent.prompt_work_id) |id| try std.heap.c_allocator.dupe(u8, id) else null;
        errdefer if (work_id_copy) |id| std.heap.c_allocator.free(id);

        return .{
            .turn_id = if (recovery_checkpoint) |checkpoint| checkpoint.turn_id else turn_id,
            .work_id = work_id_copy,
            .author = author,
            .prompt = prompt_copy,
            .images = images_copy,
            .authorized_image_catalog = authorized_image_catalog,
            .model = model_copy,
            .provider = if (child_run) |active_run| active_run.admission.provider else provider_runtime.providerOf(self, agent),
            .api_key = api_key_copy,
            .gateway_team = gateway_team_copy,
            .gateway_team_label = gateway_team_label_copy,
            .credential_source = gateway_credential.source,
            .account_id = account_id_copy,
            .permission_mode = if (child_run) |active_run| active_run.admission.permission_mode else app_permission_runtime.Runtime(App).viewOf(self, agent).mode,
            .history = history_copy,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
            .grants = grants_copy,
            .skill_bindings = skill_bindings,
            .skill_display_spans = skill_display_spans,
            .context_snapshot = context_snapshot_copy,
            .resumed = .{
                .checkpoint = recovery_checkpoint_copy,
                .source_presented = recovery_checkpoint != null,
            },
            .user_prompt_already_presented = user_prompt_already_presented,
            .stale_shell_handles = agent.session.takeStaleShellHandles(),
        };
    }

    pub fn request_context_compaction(self: *App, agent: *agents.Agent) !void {
        try InputSubmitRuntime.request_context_compaction(self, agent);
    }

    pub fn submitUserPrompt(self: *App, text: []const u8) !void {
        try InputSubmitRuntime.submitUserPrompt(self, text);
    }

    pub fn enqueueContextCompaction(self: *App, agent: *agents.Agent, operation_id: @import("core/output/compaction_activity.zig").OperationId) !bool {
        if (agent.worker.isProcessing() or agent.worker.queuedPromptCount() > 0) return false;
        const model = try std.heap.c_allocator.dupe(u8, provider_runtime.modelOf(self, agent));
        errdefer std.heap.c_allocator.free(model);
        const credential = self.auth.gatewayCredential() orelse return error.MissingApiKey;
        const api_key = if (credential.api_key) |value|
            try std.heap.c_allocator.dupe(u8, value)
        else
            @constCast(&[_]u8{});
        errdefer secret.zeroAndFree(std.heap.c_allocator, api_key);
        const gateway_team = if (credential.gateway_team) |team|
            try std.heap.c_allocator.dupe(u8, team)
        else
            null;
        errdefer if (gateway_team) |team| std.heap.c_allocator.free(team);
        const account_id = if (self.auth.accountId()) |id|
            try std.heap.c_allocator.dupe(u8, id)
        else
            null;
        errdefer if (account_id) |id| std.heap.c_allocator.free(id);
        const history = try agent.session.snapshotHistory(std.heap.c_allocator);
        errdefer types.freeHistoryTurnSlice(std.heap.c_allocator, history);

        try agent.worker.enqueueContextCompaction(.{
            .operation_id = operation_id,
            .model = model,
            .provider = provider_runtime.providerOf(self, agent),
            .api_key = api_key,
            .gateway_team = gateway_team,
            .credential_source = credential.source,
            .account_id = account_id,
            .history = history,
            .unversioned_history_count = agent.session.unversionedHistoryEnd(),
        });
        return true;
    }

    pub fn hasContextToCompact(_: *const App, agent: *const agents.Agent) bool {
        return agent.session.hasContextToCompact();
    }

    pub fn loadMcpHost(self: *App, agent: *agents.Agent, load: mcp_host.LoadFn) !void {
        try self.mcp.loadHost(load, self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .{ .form = true, .url = true });
    }

    /// Before a `/mcp` command runs: what changed outside this session is
    /// loaded first, so `/mcp login NAME` finds a server `tx mcp add` added
    /// in a shell.
    pub fn runMcpVerbs(self: *App, rest: []const u8) !void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        try self.mcp.runVerbs(io_mod.homeDir() orelse "", self.workspace_root, rest);
    }

    /// From any thread: a warning for the notice row, such as a question tx declined.
    pub fn addMcpHostNotice(self: *App, text: []const u8) void {
        self.mcp.addHostWarning(text);
    }

    pub fn takeMcpHostNotices(self: *App) []app_mcp_runtime.State.HostNotice {
        return self.mcp.takeHostNotices();
    }

    pub fn takeStartupTrustNotice(self: *App) Allocator.Error!?[]const u8 {
        return self.mcp.takeStartupTrustNotice(self.alloc, self.workspace_root);
    }

    pub fn runModVerbs(self: *App, rest: []const u8) !void {
        if (comptime build_options.libtx or !host_profile.mods) return;
        try self.mods.runVerbs(io_mod.homeDir() orelse "", rest);
    }

    pub fn takeModNotices(self: *App) if (build_options.libtx) []struct { text: []u8, warning: bool } else []app_mods_runtime.ModNotice {
        if (comptime build_options.libtx or !host_profile.mods) return &.{};
        return self.mods.takeNotices();
    }

    pub fn takeModSkillsRefresh(self: *App) bool {
        if (comptime build_options.libtx or !host_profile.mods) return false;
        return self.mods.takeSkillsRefresh();
    }

    pub fn takeModMcpReload(self: *App) bool {
        if (comptime build_options.libtx or !host_profile.mods) return false;
        return self.mods.takeMcpReload();
    }

    pub fn requestMcpHostReload(self: *App) void {
        self.mcp.requestHostReload();
    }

    pub fn refreshMcpCompletion(self: *App) void {
        self.mcp.refreshCompletion();
    }

    pub fn openMcpHostMenu(self: *App) void {
        _ = self.refreshMcpHostFromFiles(self.screenAgent());
        self.mcp.openHostMenu();
    }

    /// Whether terminal bytes wait for the event loop to read them.
    pub fn terminalInputWaiting(self: *App) bool {
        return self.terminal.inputWaiting();
    }

    /// The composer's text is the menu's filter.
    pub fn mcpHostMenuKey(self: *App, key: mcp_host.menu.Key) !void {
        const was = self.mcp.host_menu.screen;
        try self.mcp.hostMenuKey(key, self.input_runtime.edit_state.input.items, io_mod.homeDir() orelse "", self.workspace_root);
        try self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state);
        self.shell.render_requests.request(.footer);
    }

    pub fn mcpHostStatuses(self: *App, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        return self.mcp.hostStatuses(alloc);
    }

    pub fn mcpHostStatusesNow(self: *App, alloc: Allocator) Allocator.Error!?[]mcp_host.Status {
        return self.mcp.hostStatusesNow(alloc);
    }

    /// How this process's MCP sign-ins ended, for `/trace`.
    pub fn mcpHostSignInEvents(_: *App, alloc: Allocator) Allocator.Error!mcp_host.sign_in_events.Snapshot {
        return mcp_host.sign_in_events.snapshot(alloc);
    }

    pub fn refreshMcpHostStatus(self: *App) void {
        if (self.mcp.refreshHostStatus(io_mod.milliTimestamp())) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
    }

    pub fn startMcpHostServers(self: *App) void {
        self.mcp.startHostServers();
    }

    pub fn refreshMcpHostMenu(self: *App) void {
        // The refresh keeps the selection in the lines drawn now.
        input_completion_runtime.CompletionRuntime(App).syncMcpHostMenuWindow(self, self.screenAgent());
        const was = self.mcp.host_menu.screen;
        const changed = self.mcp.refreshHostMenu(self.input_runtime.edit_state.input.items);
        self.mcp.swapHostMenuFilter(was, self.alloc, &self.input_runtime.edit_state) catch |err|
            debug_trace.logf("mcp", "MCP menu kept the tool filter in the composer err={s}", .{@errorName(err)});
        if (changed) self.shell.render_requests.request(.footer);
    }

    pub fn applyMcpHostReload(self: *App, agent: *agents.Agent) void {
        _ = self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .requested);
        self.mcp.signInAfterAdd();
    }

    pub fn refreshMcpHostFromFiles(self: *App, agent: *agents.Agent) bool {
        return self.mcp.refreshHost(self.alloc, io_mod.homeDir(), self.workspace_root, self.toolRegistry(agent), .files);
    }

    /// Before `agent`'s prompt: loads the MCP config again when it changed
    /// outside this session, such as through `tx mcp add` in a shell or
    /// another tx. Every agent uses the same servers, so a running or queued
    /// turn of any of them keeps the servers it has; the next prompt after
    /// it picks the change up. True when it loaded.
    pub fn refreshMcpHostForPrompt(self: *App, agent: *agents.Agent) bool {
        if (AgentsAppRuntime.anyWorkGoing(self)) return false;
        return self.refreshMcpHostFromFiles(agent);
    }

    pub fn mcpServerNames(self: *App, alloc: Allocator) ![]const []const u8 {
        return self.mcp.serverNames(alloc);
    }

    fn effectiveToolSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) {
            return agent.profile_tools orelse builtin_tools.advertisement_set;
        }
        return browser_workspace_tools.selectToolSet(
            false,
            self.workspaceHostInfo() != null,
        );
    }

    pub fn toolRegistry(self: *const App, agent: *const agents.Agent) tool_dispatch.Registry {
        return self.effectiveToolSet(agent).registry;
    }

    pub fn toolAdvertisementSet(self: *const App, agent: *const agents.Agent) tool_set_contract.ToolSet {
        return self.effectiveToolSet(agent);
    }

    /// tx's tools before any agent profile narrows them: what a profile that
    /// sets tools chooses from.
    pub fn baseToolSet(self: *const App) tool_set_contract.ToolSet {
        if (comptime host_profile.tools) return builtin_tools.advertisement_set;
        return browser_workspace_tools.selectToolSet(false, self.workspaceHostInfo() != null);
    }

    pub fn wireMcp(self: *App, tc: *tool_runtime.Context) void {
        self.mcp.wire(tc);
    }

    pub fn addMcpSlack(self: *App) !void {
        return app_commands.Handlers(App).addSlack(self);
    }

    /// The refresh of `agent`'s selected tool, under the agent's own mode and MCP view.
    pub fn snapshotMcpDefinition(self: *App, agent: *agents.Agent, alloc: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
        return AgentAppRuntime.snapshotMcpDefinition(self, agent, alloc, name, known, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn snapshotMcpToolNames(self: *App, alloc: Allocator) ![][]u8 {
        return self.mcp.snapshotToolNames(alloc);
    }

    pub fn snapshotMcpAccessView(
        self: *App,
        alloc: Allocator,
        owner_id: []const u8,
        parent_id: []const u8,
    ) !?mcp_access_policy.View {
        return self.mcp.snapshotAccessView(alloc, owner_id, parent_id);
    }

    pub fn snapshotModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
    ) !tool_projection.EffectiveToolProjection {
        self.permission_state.authority_mutex.lockUncancelable(io_mod.getIo());
        defer self.permission_state.authority_mutex.unlock(io_mod.getIo());
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            self.permission_engine.rules,
        );
    }

    pub fn snapshotSubagentModelToolProjection(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        return self.snapshotModelToolProjectionForRules(
            agent,
            alloc,
            permission_mode,
            permission_rules,
        );
    }

    /// Whether `agent` runs monitors: only the main conversation does. The
    /// main loop polls, saves, and stops only its monitors, so another
    /// instance or a subagent never gets the tool.
    pub fn runsMonitors(self: *const App, agent: *const agents.Agent) bool {
        return !host_target.is_wasm and self.monitor_enabled and agent == &self.main_agent;
    }

    fn snapshotModelToolProjectionForRules(
        self: *App,
        agent: *agents.Agent,
        alloc: Allocator,
        permission_mode: types.PermissionMode,
        permission_rules: types.PermissionRuleSet,
    ) !tool_projection.EffectiveToolProjection {
        const subagent_available = agent.session_persistence.subagent_host != null;
        // Listed fresh for each turn, so a profile saved during the session shows.
        var profile_arena = std.heap.ArenaAllocator.init(alloc);
        defer profile_arena.deinit();
        const subagent_profiles: []const profiles.Entry = if (subagent_available) listed: {
            const workspace_root = io_mod.realpathAlloc(profile_arena.allocator(), ".") catch null;
            const roots = try profiles.Roots.init(profile_arena.allocator(), io_mod.homeDir(), workspace_root);
            break :listed try profiles.list(profile_arena.allocator(), roots);
        } else &.{};
        return shell_projection.buildModelToolProjectionForSet(alloc, self.toolAdvertisementSet(agent), .{
            .permission_mode = permission_mode,
            .permission_rules = permission_rules,
            .subagent_available = subagent_available,
            .monitor_available = self.runsMonitors(agent),
            .subagent_profiles = subagent_profiles,
            .behind_toolbox = self.toolbox_behind.slice(),
        }, .{ .runner = self.sandbox_policy != null });
    }

    pub fn subagentToolContextForAdmission(
        self: *App,
        agent: *agents.Agent,
        admission: subagent_domain.AdmissionSnapshot,
    ) tool_runtime.Context {
        return AgentAppRuntime.toolContextForSubagent(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl(), admission);
    }

    pub fn bindSubagentWorker(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!void {
        return AgentAppRuntime.bindSubagentWorker(raw, turn, cancel);
    }

    pub fn subagentRestartWaits(raw: ?*anyopaque) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.restartWaits(self);
    }

    pub fn runSubagentChild(
        raw: ?*anyopaque,
        turn: *subagent_execution.TurnContext,
        message: subagent_domain.QueuedMessage,
        admission: subagent_domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) subagent_execution.ServiceError!subagent_execution.RunOutcome {
        return AgentAppRuntime.runSubagentChild(raw, turn, message, admission, cancel);
    }

    /// The subagent host's report sink (`subagent_tool_host.ReportSink`):
    /// queues the delivery for the main loop, which gives it to its agent.
    pub fn postSubagentReport(
        raw: ?*anyopaque,
        reporting_host: *subagent_tool_host.Runtime,
        delivery: subagent_tool_host.Delivery,
    ) subagent_tool_host.PostReportError!void {
        const self: *App = @ptrCast(@alignCast(raw.?));
        // A message needs room where it goes; a report never does.
        const from_owner = delivery == .message and delivery.message.to == .owners_parent;
        if (delivery == .message) try AgentsAppRuntime.reserveMessagePlace(self, reporting_host, from_owner);
        const started_by = if (delivery == .message) AgentsAppRuntime.messageStartedBy(self, reporting_host, from_owner, delivery.message.child_id) else null;
        app_agents_runtime.postDelivery(&self.child_handoffs, reporting_host, delivery, started_by) catch |err| {
            if (delivery == .message) AgentsAppRuntime.releaseMessagePlace(self, reporting_host, from_owner);
            return err;
        };
    }

    /// The subagent host's `ReportSink.mail_waiting_fn`: whether mail that
    /// `postSubagentReport` queued has yet to reach the owner's worker.
    pub fn subagentMailWaiting(raw: ?*anyopaque, waiting_host: *subagent_tool_host.Runtime) bool {
        const self: *App = @ptrCast(@alignCast(raw.?));
        return AgentsAppRuntime.hostMailWaiting(self, waiting_host);
    }

    /// The user stopped `agent`'s turn on its own screen.
    pub fn noteUserStop(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.noteUserStop(self, agent);
    }

    /// `agent`'s worker began a turn with `author`'s prompt; a subagent's
    /// turn the parent didn't start opens its work in the parent's log.
    pub fn noteChildTurnBegun(self: *App, agent: *agents.Agent, author: types.MessageAuthor) void {
        AgentsAppRuntime.noteChildTurnBegun(self, agent, author);
    }

    /// Sends `agent` a message another agent wrote, such as its subagent's
    /// report. It joins a running turn when nothing older waits, or starts
    /// the agent's next turn, and never interrupts the model. `author` names
    /// the agent that wrote it, so that turn trusts the user's last request
    /// as root context when it starts, never the message, and takes none of
    /// the images waiting in the composer.
    /// `mail` names what it is; a `.message` uses the place
    /// `reserveMessagePlace` held for it.
    pub fn postAgentMessage(self: *App, agent: *agents.Agent, text: []const u8, author: types.MessageAuthor, mail: agent_frame.MailKind) !void {
        std.debug.assert(author != .user);
        // Until the worker takes it, a message still holds its place.
        var place_held = mail == .message;
        defer if (place_held) agent.worker.releaseAgentMessage();
        // A new process has no project instructions until its first user
        // turn; a mail turn gathers them, so it sends the same ones. A
        // failed read does not lose the mail: the turn goes out without
        // them, and a notice says so.
        AgentAppRuntime.ensureProjectContextForMail(self, agent);
        var prompt = try self.snapshotPrompt(agent, text, author, &.{}, null, &.{}, debug_trace.nextTurnId(), false);
        var owned = true;
        defer if (owned) worker_runtime.freeQueuedPrompt(std.heap.c_allocator, prompt);
        prompt.mail = mail;
        if (mail == .message) {
            place_held = false;
            try agent.worker.postReservedMail(std.heap.c_allocator, prompt);
        } else {
            try agent.worker.postMail(std.heap.c_allocator, prompt);
        }
        owned = false;
        WorkerAppRuntime.syncState(self, agent, app_callbacks.Bindings(App).worker_tool_lifecycle_presenter(agent));
    }

    pub fn requestSkillsRefresh(self: *App) !u64 {
        const home = try skill_loading.resolveSkillsHome(std.heap.c_allocator);
        defer if (home) |value| std.heap.c_allocator.free(value);
        return self.skills.requestRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            home,
            builtin_skills.root_policy,
        );
    }

    /// Holds the first prompt of a session while the Token Pass check that
    /// decides its model runs.
    pub fn collectPendingTokenPass(self: *App, agent: *agents.Agent) token_pass_check.Readiness {
        if (comptime host_target.is_wasm) return .current;
        return TokenPassCheckRuntime.collectPendingPrompt(self, agent);
    }

    pub fn collectPendingSkillRefresh(
        self: *App,
        pending: *input_submit_runtime.PendingSubmission,
    ) !input_submit_runtime.PendingSkillRefresh {
        if (comptime host_target.is_wasm) return .current;
        const generation = pending.skill_refresh_generation orelse blk: {
            const requested = try self.requestSkillsRefresh();
            pending.skill_refresh_generation = requested;
            break :blk requested;
        };
        return switch (self.skills.generationStatus(generation)) {
            .pending => .pending,
            .current => .current,
            .failed => error.SkillCatalogRefreshFailed,
        };
    }

    fn pollSkillsRefresh(self: *App) !skill_runtime.RefreshCompletion {
        const completion = try self.skills.pollRefresh(
            std.heap.c_allocator,
            self.workspace_root,
            builtin_skills.root_policy,
        );
        if (completion == .adopted) {
            skill_runtime.traceDiagnostics(
                "interactive_refresh",
                self.skills.diagnostics,
            );
        }
        return completion;
    }

    /// Records an "always" approval from `agent`'s turn on its instance.
    pub fn allowToolForSession(self: *App, agent: *agents.Agent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
        try app_permission_runtime.Runtime(App).allowForSession(self, agent, tool_name, target_path, shell_epoch);
    }

    /// The safety reviewer of `agent`'s provider.
    pub fn permissionReviewerProvider(self: *const App, agent: *const agents.Agent) ?permission_auto_classifier.Provider {
        return self.providerSet()
            .select(provider_runtime.providerOf(self, agent))
            .permission_reviewer;
    }

    pub fn providerSet(self: *const App) provider_set.Set {
        if (self.provider_selection.model_requests_blocked) return .{ .gateway = .{}, .codex = .{}, .grok = .{}, .google = .{} };
        if (comptime host_target.is_wasm) {
            return provider_set.gateway_only(.{
                .capabilities = .{
                    .gateway_prompt_caching = true,
                    .vision_fallback = host_profile.tools,
                },
                .presentation = provider_catalog.find(.gateway),
                .auth_strategy = .vercel,
                .fallback_model_capabilities_fn = vercel_model_policy.capabilitiesForModel,
                .agent_stream = js_host_stream_provider.provider(),
                .model_catalog = js_host_model_catalog.provider,
                .permission_reviewer = if (comptime host_profile.tools)
                    builtin_gateway.permission_reviewer.provider
                else
                    null,
            });
        }
        var providers = builtin_providers.native;
        providers.definitions = self.provider_selection.definitions.definitions;
        if (self.provider_selection.gateway_http_pool) |pool| providers.useGatewayHttpPool(pool);
        if (comptime !host_profile.tools) {
            providers.gateway.permission_reviewer = null;
            providers.codex.permission_reviewer = null;
            providers.grok.permission_reviewer = null;
            providers.google.permission_reviewer = null;
        }
        return providers;
    }

    pub fn describeToolAction(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolAction(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveToolActionDisplayTarget(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.resolveToolActionDisplayTarget(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveCommandPlacement(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
        return AgentAppRuntime.resolveCommandPlacement(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolAction(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionCompleted(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionCompleted(self, agent, arena, call, display_target, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionCompletedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionCompleted(agent, arena, call, display_target, advertised_dynamic_tool_names);
    }

    pub fn describeToolActionDenied(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.describeToolActionDenied(self, agent, arena, call, display_target, label, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn describeToolActionDeniedWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.describeToolActionDenied(agent, arena, call, display_target, label, advertised_dynamic_tool_names);
    }

    pub fn requestToolPermissionSync(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestToolPermissionSync(self, agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn requestToolPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
        return self.requestToolPermissionSync(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
    }

    pub fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
        return AgentAppRuntime.requestPreparedFileMutationPermissionSync(self, agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn validateToolCallTexts(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        return AgentAppRuntime.validateToolCallTexts(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn resolveUnselectedMcpTool(self: *App, agent: *agents.Agent, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
        return AgentAppRuntime.resolveUnselectedMcpTool(self, agent, arena, name, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn checkToolAvailability(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall) !?[]const u8 {
        return AgentAppRuntime.checkToolAvailability(self, agent, arena, call, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCall(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return AgentAppRuntime.permissionTargetForCall(self, agent, arena, call, advertised_dynamic_tool_names, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn permissionTargetForCallWithAdvertised(self: *App, agent: *agents.Agent, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
        return self.permissionTargetForCall(agent, arena, call, advertised_dynamic_tool_names);
    }

    pub fn preparePermissionStateAction(
        self: *App,
        agent: *agents.Agent,
        arena: Allocator,
        call: ToolCall,
    ) !tool_admission.PreparedPermissionStateAction {
        const ctx = AgentAppRuntime.toolContext(
            self,
            agent,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
        return tool_admission.preparePermissionStateAction(
            ctx.admissionInput(),
            arena,
            call,
        );
    }

    pub fn startModelCacheWarmup(self: *App) void {
        self.loadModelCatalog(.activity);
        // The same credential's team may have Token Pass; ask once per team.
        if (comptime !host_profile.cooperative_agent) {
            if (!AuthAppRuntime.startupCredentialPending(self)) TokenPassCheckRuntime.start(self);
        }
    }

    pub fn noteFirstFrameForModelCache(self: *App) void {
        if (self.model_cache.noteFirstFramePainted()) |trigger| {
            self.loadModelCatalog(trigger);
        }
    }

    /// Opening the model picker revalidates the catalog in the background;
    /// the picker lists the cached models until the refresh lands.
    pub fn revalidateModelCache(self: *App) void {
        self.loadModelCatalog(.picker_open);
    }

    fn loadModelCatalog(self: *App, trigger: model_cache_runtime.LoadTrigger) void {
        if (comptime host_profile.cooperative_agent) {
            // Cooperative hosts fetch inline, so only stale catalogs reload there.
            if (self.auth.credentialNeedsRefresh()) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=credential_refresh_required", .{});
                return;
            }
            self.model_cache.loadCooperative(
                js_host_model_catalog.provider,
                self.auth.modelCatalogAccess(),
            );
        } else {
            // Warming without the launch credential would fetch the catalog
            // twice; the credential's arrival starts the warmup instead.
            if (AuthAppRuntime.startupCredentialPending(self)) {
                debug_trace.logf("auth", "model_cache_warmup_deferred reason=startup_credential_pending", .{});
                return;
            }
            self.model_cache.startWarmupWithSharedSignIn(
                self.providerSet().select(provider_runtime.provider(self)).model_catalog orelse return,
                self.auth.modelCatalogAccess(),
                trigger,
                self.auth.backgroundSignIn(),
            );
        }
    }

    pub fn ensureModelCache(self: *App) void {
        self.startModelCacheWarmup();
    }

    /// Keeps a typed `/model <name>` until the catalog loads, and starts a
    /// load when none runs. Returns false, holding nothing, when no load runs
    /// after that, such as in a failed list's retry backoff: the caller
    /// resolves the name at once. `app_commands` `collectHeldModelQueryFacts`
    /// finishes a held name when the load ends.
    pub fn holdModelQueryForCatalog(self: *App, query: []const u8) !bool {
        // Started first: a load under a new credential resets the catalog,
        // which would leave a query held before it stale.
        if (!self.isModelCacheLoading()) self.startModelCacheWarmup();
        if (!self.isModelCacheLoading()) return false;
        try self.model_cache.holdModelQuery(query);
        return true;
    }

    /// Drops a `/model <name>` still waiting for the catalog: a model chosen
    /// since then wins over it.
    pub fn dropHeldModelQuery(self: *App, reason: []const u8) void {
        self.model_cache.dropHeldModelQuery(reason);
    }

    /// The chat changed, as on `/resume`, `/new`, or `/clear`: a
    /// `/model <name>` still waiting was for the chat that closed.
    /// `collectHeldModelQueryFacts` drops it and says so.
    pub fn markHeldModelQueryStale(self: *App) void {
        self.model_cache.markHeldModelQueryStale();
    }

    /// Drops a typed `/model <name>` still waiting for the catalog when the
    /// screen moves to another agent: the name was for the agent leaving, and
    /// the notice goes on its screen, which is still shown. Never fails.
    pub fn dropHeldModelQueryForScreenChange(self: *App) void {
        const query = self.model_cache.takeHeldModelQuery() orelse return;
        defer self.alloc.free(query);
        debug_trace.logf("catalog", "held model query dropped reason=screen_changed bytes={d}", .{query.len});
        const message = self.alloc.print("Model not changed: you left this chat before the model list loaded. Run /model {f} again.", .{text_utils.terminalSafe(query)}) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
            return;
        };
        defer self.alloc.free(message);
        self.writeDomainNotice(.{ .topic = "model", .tone = .warning, .body = message }, true) catch |err| {
            debug_trace.logf("catalog", "held model query notice dropped err={s}", .{@errorName(err)});
        };
    }

    pub fn isModelCacheLoading(self: *App) bool {
        // The catalog load waits for a deferred launch credential.
        return self.model_cache.isLoading() or AuthAppRuntime.startupCredentialPending(self);
    }

    pub fn isModelCacheFailed(self: *App) bool {
        return self.model_cache.isFailed();
    }

    pub fn isModelCacheReady(self: *App) bool {
        return self.model_cache.isReady();
    }

    pub fn modelCacheFailure(self: *App) ?model_catalog.FailureCategory {
        return self.model_cache.downFailure();
    }

    pub fn snapshotCachedModelIds(self: *App, alloc: Allocator) !?std.ArrayList([]u8) {
        return self.model_cache.snapshotCachedModelIds(alloc);
    }

    /// The capabilities of `model` under the screen's provider, for main-loop
    /// screen code.
    pub fn resolvedModelCapabilities(self: *App, model: []const u8) model_capabilities.Capabilities {
        return self.resolvedModelCapabilitiesOf(self.screenAgent(), model);
    }

    /// The capabilities of `model` under `agent`'s provider.
    pub fn resolvedModelCapabilitiesOf(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.Capabilities {
        const provider = provider_runtime.providerOf(self, agent);
        const bundle = self.providerSet().select(provider);
        // Loading is read before the entry, so a catalog that lands in between shows as listed, which decides.
        const loading = self.isModelCacheLoading();
        var capabilities = model_capabilities.withUltrafastRule(
            model_capabilities.mergeCapabilities(bundle.fallbackModelCapabilities(model), self.model_cache.metadataForModel(model)),
            provider,
            model,
        );
        capabilities.catalog_loading = loading;
        return capabilities;
    }

    pub fn resolveModelCapabilitiesForRequest(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
        _ = try self.model_cache.resolveForRequest(model, &agent.worker.worker_cancel_requested);
        return self.resolvedModelCapabilitiesOf(agent, model);
    }

    /// `model`'s capabilities for a turn that checks a launch `--effort`,
    /// after a bounded wait for the catalog (`model_cache_runtime.launch_effort_catalog_wait_ms`).
    pub fn resolveModelCapabilitiesForLaunchEffort(self: *App, agent: *agents.Agent, model: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
        const has_catalog = self.providerSet().select(provider_runtime.providerOf(self, agent)).model_catalog != null;
        const catalog_read = has_catalog and try self.model_cache.waitForLaunchEffort(&agent.worker.worker_cancel_requested, model_cache_runtime.launch_effort_catalog_wait_ms);
        return .{ .capabilities = self.resolvedModelCapabilitiesOf(agent, model), .catalog_read = catalog_read };
    }

    /// Must be called after init() returns so the loader thread captures
    /// a pointer to the final App location (not a temporary). Same hazard
    /// as `startAutoUpgrade` above.
    pub fn startFileIndex(self: *App) void {
        WorkspaceAppRuntime.startFileIndex(self);
    }

    pub fn fileCompletions(
        self: *App,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletions(self, query, out, match_spans, path_storage);
    }

    pub fn fileCompletionsAtRevision(
        self: *App,
        revision: file_index_mod.ReadableRevision,
        query: []const u8,
        out: []file_index_mod.SearchResult,
        match_spans: []file_index_mod.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return WorkspaceAppRuntime.fileCompletionsAtRevision(self, revision, query, out, match_spans, path_storage);
    }

    pub fn reconcileDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.reconcileDirectoryCompletion(self, eligible);
    }

    pub fn prepareDirectoryCompletion(self: *App) void {
        WorkspaceAppRuntime.prepareDirectoryCompletion(self);
    }

    pub fn harvestDirectoryCompletion(self: *App, eligible: bool) void {
        WorkspaceAppRuntime.harvestDirectoryCompletion(self, eligible);
    }

    pub fn fileCompletionRevision(self: *const App) file_index_mod.ReadableRevision {
        return WorkspaceAppRuntime.fileCompletionRevision(self);
    }

    pub fn fileCompletionScopeEpoch(self: *const App) u64 {
        return WorkspaceAppRuntime.fileCompletionScopeEpoch(self);
    }

    pub fn fileCompletionsDependOnIndex(self: *const App, query: []const u8) bool {
        return WorkspaceAppRuntime.fileCompletionsDependOnIndex(self, query);
    }

    pub fn isFileIndexLoading(self: *App) bool {
        return self.file_index.currentState() == .loading;
    }

    pub fn isFileIndexFailed(self: *App) bool {
        return self.file_index.currentState() == .failed;
    }

    pub fn refreshFileIndex(self: *App) void {
        if (comptime !host_profile.file_index) return;
        WorkspaceAppRuntime.refreshFileIndex(self);
    }

    pub fn workspaceAccess(self: *App) *app_workspace_runtime.Access {
        return WorkspaceAppRuntime.access(self);
    }

    pub fn workspaceAccessScope(self: *const App) app_workspace_runtime.AccessScope {
        return WorkspaceAppRuntime.scope(self);
    }

    pub fn adoptWorkspaceAccess(self: *App, access: app_workspace_runtime.Access) void {
        WorkspaceAppRuntime.adopt(self, access);
    }

    pub fn installWorkspaceAccess(self: *App, access: *app_workspace_runtime.Access) bool {
        return WorkspaceAppRuntime.install(self, access);
    }

    pub fn refreshWorkspaceAccess(self: *App) app_workspace_runtime.Error!bool {
        return WorkspaceAppRuntime.refreshAvailability(self);
    }

    pub fn isCurrentFileCompletion(
        self: *App,
        query: []const u8,
        path: []const u8,
        kind: file_index_mod.CandidateKind,
    ) bool {
        return WorkspaceAppRuntime.isCurrentFileCompletion(self, query, path, kind);
    }

    pub fn modelCompletions(self: *App, query: []const u8, out: [][]const u8) usize {
        self.ensureModelCache();
        return self.model_cache.modelCompletions(query, out);
    }

    pub fn catalogModelCompletion(self: *App, model: []const u8) ?[]const u8 {
        self.ensureModelCache();
        return self.model_cache.catalogModelCompletion(model);
    }

    pub fn pushText(self: *App, agent: *agents.Agent, text: []const u8) !void {
        try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
            .text = @constCast(text),
        } });
        if (comptime host_profile.cooperative_agent) {
            try WorkerAppRuntime.tick(self, agent, app_callbacks.Bindings(App).workerEventHandlers(agent));
            try self.flushRequestedFrame();
        }
    }

    pub fn processQueuedWork(self: *App, agent: *agents.Agent, work: WorkItem, failure_provenance: *?@import("core/output/compaction_activity.zig").ErrorProvenance) !void {
        const result = switch (work) {
            .prompt => |job| AgentAppRuntime.processQueuedPrompt(
                self,
                agent,
                job,
                builtin_gateway.retry_count,
                builtin_gateway.defaultChatUrl(),
                failure_provenance,
            ),
            .compact_context => |task| AgentAppRuntime.processContextCompaction(
                self,
                agent,
                task,
                builtin_gateway.retry_count,
                failure_provenance,
            ),
        };
        result catch |err| {
            if (err == error.TurnFinalizationDeliveryFailed) return;
            return err;
        };
    }

    pub fn executeToolCall(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        if (comptime !host_profile.tools) {
            if (comptime !host_profile.js_host_workspace) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
            if (self.workspaceHostInfo() == null) {
                return agent_runtime.unavailableHostToolResult(request.result_allocator);
            }
        }
        return AgentAppRuntime.executeToolCall(self, agent, request, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn executeToolCallWithAdvertised(self: *App, agent: *agents.Agent, request: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
        return self.executeToolCall(agent, request);
    }

    pub fn releaseAgentTerminalLease(self: *App, agent: *agents.Agent, session_id: []const u8) !void {
        return AgentAppRuntime.releaseAgentTerminalLease(
            self,
            agent,
            session_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn stopSteeringDetachedCommands(self: *App, agent: *agents.Agent, turn_id: u64) !void {
        return AgentAppRuntime.stopSteeringDetachedCommands(
            self,
            agent,
            turn_id,
            &ignored_list_entries,
            max_list_entries,
            max_read_file_bytes,
            max_read_file_lines,
            max_read_file_line_len,
            max_command_output_bytes,
            builtin_gateway.retry_count,
            builtin_gateway.defaultChatUrl(),
        );
    }

    pub fn formatToolExecutionErrorForAgent(self: *App, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return app_process_runtime.Runtime(App).formatToolExecutionError(arena, tool_name, err);
    }

    pub fn appendRuntimeContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendTransientRuntimeContextMessage(self, agent, arena, model, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
    }

    pub fn appendStaticContextMessage(self: *App, agent: *agents.Agent, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
        try AgentAppRuntime.appendStaticContextMessage(self, agent, arena, messages, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        if (comptime host_target.is_wasm) {
            try messages.append(arena, .{
                .role = .system,
                .content = browser_capabilities.model_context,
            });
        }
    }

    pub fn writeTranscript(self: *App, text: []const u8, record: bool) !void {
        try self.shell.writeTranscript(self.alloc, &self.metrics, text, record);
    }

    pub fn writeTranscriptClassified(self: *App, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        try self.shell.writeTranscriptClassified(self.alloc, &self.metrics, text, record, class);
    }

    pub fn writeCompletedToolStatus(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCompletedToolStatus(self.alloc, &self.metrics, kind, text, record);
    }

    pub fn writeCompletedToolStatusReturningEntryId(
        self: *App,
        kind: types.ToolOutcomeKind,
        text: []const u8,
        record: bool,
    ) !u32 {
        return self.shell.writeCompletedToolStatusReturningEntryId(
            self.alloc,
            &self.metrics,
            kind,
            text,
            record,
        );
    }

    pub fn attachHistoricalToolDetail(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetail(self.alloc, entry_id, call, activity_kind, result);
    }

    pub fn attachHistoricalToolDetailWithLifecycle(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
        lifecycle_id: types.ToolLifecycleId,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailWithLifecycle(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
            lifecycle_id,
        );
    }

    pub fn attachHistoricalToolDetailAfterCommandOutput(
        self: *App,
        agent: *agents.Agent,
        entry_id: u32,
        call: types.ToolCall,
        result: types.PersistedToolResult,
    ) !void {
        const activity_kind = tool_dispatch.toolActivityKindForCall(self.toolRegistry(agent), call);
        try self.shell.attachHistoricalToolDetailAfterCommandOutput(
            self.alloc,
            entry_id,
            call,
            activity_kind,
            result,
        );
    }

    pub fn writeHistoricalQuestionResolution(
        self: *App,
        answers: []const types.QuestionAnswer,
    ) !u32 {
        return self.appendQuestionAnswers(answers);
    }

    pub fn attachHistoricalToolCallWithoutResult(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
    ) !void {
        try self.shell.attachHistoricalToolCallWithoutResult(self.alloc, entry_id, call);
    }

    pub fn attachHistoricalBridgeCall(
        self: *App,
        entry_id: u32,
        tool: []const u8,
        outcome: types.ToolOutcomeKind,
    ) !void {
        try self.shell.attachHistoricalBridgeCall(self.alloc, entry_id, tool, outcome);
    }

    pub fn attachHistoricalMcpToolName(self: *App, entry_id: u32, name: types.McpToolName) !void {
        try self.shell.attachHistoricalMcpToolName(self.alloc, entry_id, name);
    }

    pub fn attachHistoricalCommandOutput(self: *App, entry_id: u32) void {
        self.shell.attachHistoricalCommandOutput(self.alloc, entry_id);
    }

    pub fn attachHistoricalCancelledCommandDetail(
        self: *App,
        entry_id: u32,
        call: types.ToolCall,
        command_artifact_handle: ?[]const u8,
        replayed_output: bool,
    ) !void {
        try self.shell.attachHistoricalCancelledCommandDetail(
            self.alloc,
            entry_id,
            call,
            command_artifact_handle,
            replayed_output,
        );
    }

    pub fn appendReplaceableTranscriptLine(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLine(self.alloc, &self.metrics, text);
    }

    /// Copies `answers`; the caller keeps its own.
    pub fn appendQuestionAnswers(self: *App, answers: []const types.QuestionAnswer) !u32 {
        return self.shell.appendQuestionAnswers(self.alloc, answers);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineClassified(self.alloc, &self.metrics, text, class);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *App, text: []const u8) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilent(self.alloc, text);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *App, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineSilentClassified(self.alloc, text, class);
    }

    pub fn replaceTrailingTranscriptLine(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLine(self.alloc, &self.metrics, text);
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *App, text: []const u8) !bool {
        return self.shell.replaceTrailingTranscriptLineSilent(self.alloc, text);
    }

    pub fn writeDomainNotice(self: *App, notice: types.SemanticNotice, record: bool) !void {
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }

    pub fn appendDomainNotice(self: *App, notice: types.SemanticNotice) !u32 {
        return self.shell.appendSemanticNotice(self.alloc, notice);
    }

    pub fn appendReplaceableDomainNotice(self: *App, notice: types.SemanticNotice) !u32 {
        return self.shell.appendReplaceableSemanticNotice(self.alloc, notice);
    }

    pub fn replaceDomainNotice(self: *App, entry_id: u32, notice: types.SemanticNotice) !bool {
        return self.shell.replaceSemanticNotice(self.alloc, entry_id, notice);
    }

    pub fn writeCommandOutputChunk(self: *App, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        try self.shell.writeCommandOutputChunk(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), stream, text, record);
    }

    pub fn writeCommandOutputChunkForLifecycle(
        self: *App,
        lifecycle_id: ?types.ToolLifecycleId,
        stream: command_output_content.Stream,
        text: []const u8,
        record: bool,
    ) !void {
        try self.shell.writeCommandOutputChunkForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            stream,
            text,
            record,
        );
    }

    pub fn flushCommandOutputSummary(self: *App, record: bool) !void {
        try self.shell.flushCommandOutputSummary(self.alloc, &self.metrics, RenderAppRuntime.shellStyles(), record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *App, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        try self.shell.flushCommandOutputSummaryForLifecycle(
            self.alloc,
            &self.metrics,
            RenderAppRuntime.shellStyles(),
            lifecycle_id,
            record,
        );
    }

    pub fn preparePersistedFileDiff(
        self: *App,
        presentation: types.CommittedFilePresentation,
    ) !agent_runtime.DiffEntryPayload {
        _ = self;
        const diff_mod = @import("core/output/diff.zig");
        return diff_mod.formatPersistedFileChangePayload(
            std.heap.c_allocator,
            presentation,
            persistedDiffStyles(),
        );
    }

    /// Reads the active theme, so it is evaluated at each use.
    fn persistedDiffStyles() @import("core/output/diff.zig").FormatStyles {
        return .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        };
    }

    pub fn registerAndEmitDiffBlock(self: *App, agent: *agents.Agent, payload: agent_runtime.DiffEntryPayload) !void {
        const diff_mod = @import("core/output/diff.zig");
        const c_alloc = std.heap.c_allocator;

        const id = agent.next_diff_id;
        var appended = false;
        errdefer if (!appended) diff_mod.freeDiffEntryPayload(c_alloc, payload);

        try agent.diff_entries.append(c_alloc, .{
            .id = id,
            .full = payload.full,
            .deferred = payload.deferred,
        });
        appended = true;
        agent.next_diff_id += 1;

        defer c_alloc.free(payload.preview);
        const wrapped = try diff_mod.wrapWithMarkers(c_alloc, id, payload.preview);
        defer c_alloc.free(wrapped);
        try self.writeTranscriptClassified(wrapped, true, .diff_block);
    }

    pub fn fullTranscriptDiffResolver(self: *App) @import("ui/full_transcript_screen.zig").FullDiffResolver {
        return .{
            .context = self,
            .full_for_marker = fullDiffForMarker,
            .has_full_for_lifecycle = hasFullDiffForLifecycle,
        };
    }

    fn fullDiffForMarker(ctx: *anyopaque, id: u32) ?[]const u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.id != id) continue;
            SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            const full = entry.full orelse return null;
            return full.content;
        }
        return null;
    }

    /// Builds a matching deferred resumed edit first, so the answer stays
    /// exact when its saved snapshots are missing.
    fn hasFullDiffForLifecycle(
        ctx: *anyopaque,
        lifecycle_id: types.ToolLifecycleId,
    ) bool {
        const self: *App = @ptrCast(@alignCast(ctx));
        for (self.screenAgent().diff_entries.items) |*entry| {
            if (entry.deferred) |deferred| {
                if (!deferred.matches(lifecycle_id)) continue;
                SessionAppRuntime.materializeDeferredDiff(self, self.screenAgent(), entry, persistedDiffStyles());
            }
            const full = entry.full orelse continue;
            if (full.lifecycle_id.turn_id != lifecycle_id.turn_id) continue;
            if (std.mem.eql(u8, full.lifecycle_id.call_id, lifecycle_id.call_id)) return true;
        }
        return false;
    }

    pub fn fullTranscriptSidecarCapability(_: *App, agent: *agents.Agent) ?*session_child_store.SessionChildCapability {
        return SessionAppRuntime.childCapability(agent);
    }

    pub fn pacerTailDue(ctx: *anyopaque, tail_id: u64) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        self.shell.applyStagedAssistantTail(self.alloc, tail_id);
    }

    pub fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    pub fn appendAssistantTable(self: *App, table: assistant_presentation.TablePayload) !void {
        _ = try self.shell.appendAssistantTableOwned(self.alloc, table);
    }

    pub fn appendAssistantCodeBlock(self: *App, block: assistant_presentation.CodeBlockPayload) !void {
        _ = try self.shell.appendAssistantCodeBlockOwned(self.alloc, block);
    }

    pub fn appendAssistantThematicRule(self: *App) !void {
        _ = try self.shell.appendAssistantThematicRule(self.alloc);
    }

    pub fn appendHistoryTurn(self: *App, agent: *agents.Agent, turn: types.HistoryTurn) !void {
        try SessionAppRuntime.appendHistoryTurn(self, agent, turn);
    }

    pub fn persistRuntimePreferences(
        self: *App,
        agent: *agents.Agent,
        patch: app_session_runtime.SessionPreferencePatch,
    ) app_session_runtime.PreferenceCommitResult {
        return SessionAppRuntime.commitRuntimePreferences(self, agent, patch);
    }

    pub fn fastModeModelBound(self: *const App, agent: *const agents.Agent) bool {
        return SessionAppRuntime.fastModeModelBound(self, agent);
    }

    pub fn finishPromptPresentation(self: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        return app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
    }

    pub fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *App = @ptrCast(@alignCast(ctx));
        const result = app_callbacks.Bindings(App).finishPromptPresentation(self, presentation);
        if (result == .committed) self.releaseHeldNotifications();
        return result;
    }

    /// Writes a call's Ctrl+O line that the pacer held until its text was
    /// shown. Esc clears the pacer, and a stopped turn's later text never
    /// reaches it, so a line it holds is never of a turn the person stopped.
    pub fn pacerModelCall(ctx: *anyopaque, record: types.ModelCallRecord) anyerror!void {
        try app_worker_runtime.writeModelCallNotice(ctx, App.pacerNotice, record, false);
    }

    fn pacerNotice(ctx: *anyopaque, notice: types.SemanticNotice) anyerror!void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.writeDomainNotice(notice, true);
    }

    pub fn pacerCallbacks(self: *App) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = App.pacerEmit,
            .finish_ctx = self,
            .finish_fn = App.pacerFinish,
            .model_call_fn = App.pacerModelCall,
            .tail_due_fn = App.pacerTailDue,
        };
    }

    fn nativeClearProbeEligible(self: *const App, agent: *const agents.Agent, byte: u8) bool {
        if (byte < 32 or byte == 127) return false;
        if (io_mod.getenv("TMUX") != null) return false;
        // An alternate-screen surface (full transcript, approval review,
        // catalog menu) owns the terminal cursor. The probe compares against
        // the main-grid footer row, so any response from the alternate screen
        // is a guaranteed false mismatch; never begin while one is active.
        if (self.terminal.alternate_screen_owner != .none) return false;
        if (self.terminal_input_runtime.native_clear_probe.disabled() or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.input_runtime.paste.active() or
            self.terminal_input_runtime.hasPendingTerminalAction() or
            agent.question_prompt.isActive() or
            agent.approval_prompt.isActive() or
            self.auth.apiKeyEntryActive() or
            !self.shell.has_committed_frame or
            !self.shell.footer_viewport.has_frame or
            // After a frame a busy terminal cut, its cursor is not where the
            // footer says until the recovery commits, so a probe would see a
            // clear that never happened.
            !self.shell.terminalHoldsCommittedFrame() or
            self.shell.footer_viewport.cursor.row == 0 or
            self.shell.layout.cols < cursor_probe.confirmation_tag_column or
            !shell_runtime.resizeLifecycleIdle(&self.shell) or
            resize_interlock.resizePending() or
            !self.terminal_input_runtime.terminal_cursor_probe.canBegin())
        {
            return false;
        }
        return true;
    }

    pub fn prepareApiKeyInputBoundary(self: *App) void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            const discarded = self.terminal_input_runtime.native_clear_probe.settle().len;
            self.terminal_input_runtime.native_clear_probe.clearSettledInput();
            debug_trace.logf(
                "auth",
                "api key stage discarded native-clear probe input bytes={d}",
                .{discarded},
            );
        }

        self.terminal_input_runtime.terminal_cursor_probe.cancel();
        var discarded: usize = 0;
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |byte| {
            _ = byte;
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
            discarded += 1;
        }
        if (discarded > 0) {
            debug_trace.logf(
                "auth",
                "api key stage discarded cursor-probe input bytes={d}",
                .{discarded},
            );
        }
    }

    fn replayNativeClearProbeInput(self: *App) !void {
        const retained = self.terminal_input_runtime.native_clear_probe.settle();
        defer self.terminal_input_runtime.native_clear_probe.clearSettledInput();
        for (retained) |retained_byte| {
            try self.handleTerminalInputByte(retained_byte);
            if (self.should_exit) return;
        }
    }

    fn handleTerminalInputByte(self: *App, byte: u8) !void {
        try InputAppRuntime.handleTerminalByteAcrossSessionTransition(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn routeTerminalInputIngress(
        self: *App,
        initial_ingress: input_action.TerminalInputIngress,
    ) !void {
        var ingress = initial_ingress;
        while (true) {
            const replay_byte = try InputAppRuntime.handleTerminalInputIngressWithLimits(
                self,
                ingress,
                input_limits,
                max_prompt_history,
            );
            const replay = replay_byte orelse return;
            const context = try InputAppRuntime.prepareTerminalDecode(self, self.screenAgent()) orelse return;
            ingress = self.terminal_input_runtime.decodeReplayedTerminalByte(replay, context);
        }
    }

    fn finishNativeClearProbe(self: *App, reset_visual_epoch: bool) !void {
        if (reset_visual_epoch) {
            _ = try RenderAppRuntime.resetVisualEpoch(self, .native_clear_probe);
        }
        try self.replayNativeClearProbeInput();
    }

    fn retainDeferredNativeClearProbeInput(self: *App) !bool {
        while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |deferred| {
            if (!self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                try self.finishNativeClearProbe(false);
                try self.handleTerminalInputByte(deferred);
                while (self.terminal_input_runtime.terminal_cursor_probe.takeDeferredByte()) |remaining| {
                    std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
                    try self.handleTerminalInputByte(remaining);
                    if (self.should_exit) break;
                }
                return false;
            }
            try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{deferred});
            std.debug.assert(self.terminal_input_runtime.terminal_cursor_probe.consumeDeferredInputDispatch());
        }
        return true;
    }

    fn beginNativeClearProbe(self: *App, byte: u8) !bool {
        if (!self.nativeClearProbeEligible(self.screenAgent(), byte)) return false;

        const expected_row = self.shell.footer_viewport.cursor.row;
        try self.terminal_input_runtime.native_clear_probe.begin(self.alloc, expected_row, byte);
        self.terminal_input_runtime.terminal_cursor_probe.begin(
            .ansi_tagged,
            io_mod.milliTimestamp() + cursor_probe.response_idle_timeout_ms,
        ) catch {
            try self.replayNativeClearProbeInput();
            return true;
        };
        self.terminal.requestResizeCursorPosition(.ansi_tagged) catch |err| {
            self.terminal_input_runtime.terminal_cursor_probe.cancel();
            self.terminal_input_runtime.native_clear_probe.disable(false);
            debug_trace.logf("native_clear", "native_clear_probe_write_failed err={s}", .{@errorName(err)});
            try self.replayNativeClearProbeInput();
            return true;
        };
        debug_trace.logf(
            "native_clear",
            "native_clear_probe requested expected_row={d}",
            .{expected_row},
        );
        return true;
    }

    fn handleNativeClearProbeInput(self: *App, byte: u8) !void {
        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                const expected_row = self.terminal_input_runtime.native_clear_probe.expectedRow();
                // A frame cut while the probe waited leaves the cursor away
                // from the footer: the report says nothing about a clear.
                const holds_frame = self.shell.terminalHoldsCommittedFrame();
                const reset_visual_epoch = position.row != expected_row and holds_frame;
                debug_trace.logf(
                    "native_clear",
                    "native_clear_probe {s} expected_row={d} observed_row={d}",
                    .{ if (reset_visual_epoch) "mismatch" else if (position.row != expected_row) "ignored_after_cut" else "match", expected_row, position.row },
                );
                try self.finishNativeClearProbe(reset_visual_epoch);
            },
            .late_response => {
                debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
            },
            .forward => |forwarded| {
                if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(forwarded.slice().len)) {
                    try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, forwarded.slice());
                    return;
                }

                _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                if (try self.retainDeferredNativeClearProbeInput()) {
                    try self.finishNativeClearProbe(false);
                }
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleTerminalInputByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    fn collectNativeClearProbeFacts(self: *App) !void {
        switch (InputAppRuntime.pollCursorProbe(self, io_mod.milliTimestamp())) {
            .none => {},
            .probe_timed_out => {
                self.terminal_input_runtime.native_clear_probe.disable(true);
                debug_trace.logf("native_clear", "native_clear_probe_timeout", .{});
                if (!try self.retainDeferredNativeClearProbeInput()) {
                    debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
                    return;
                }
                try self.finishNativeClearProbe(false);
            },
            .late_window_expired => {
                self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                debug_trace.logf("native_clear", "native_clear_probe_late_window_expired", .{});
            },
        }
    }

    fn collectThemeFacts(self: *App) !void {
        const now_ms = io_mod.milliTimestamp();
        InputAppRuntime.pollThemeMonitor(self, now_ms);
        // A theme another surface chose, or an edit to the active theme's
        // file, pins included.
        if (!self.sessionPickerOpenHoldsTheme()) app_theme_runtime.Runtime(App).collect(self, now_ms);

        // A configured light|dark pin (TX_THEME or the settings "theme" key)
        // locks the variant; keep owning protocol bytes (monitor started) but
        // never query or apply live theme updates. Custom theme files stay
        // live: updates re-resolve the theme pair.
        if (ui_render.themeInputLocked()) {
            _ = self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate();
            return;
        }

        if (self.sessionPickerOpenHoldsTheme()) {
            self.terminal_input_runtime.terminal_theme_monitor.holdSettledUpdate("session_picker_open");
        } else if (self.terminal_input_runtime.terminal_theme_monitor.takeSettledUpdate()) |update| {
            debug_trace.logf("theme", "theme_update_settled light={s} rgb={s}", .{
                if (update.light) "true" else "false",
                if (update.rgb == null) "fallback" else "terminal",
            });
            try RenderAppRuntime.applyThemeUpdate(self, update.light, update.rgb);
        }
        if (InputAppRuntime.terminalPasteActive(self) or
            self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            return;
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeQueryRequest(now_ms)) |request| {
            debug_trace.logf("theme", "theme_query_requested kind={s}", .{@tagName(request)});
            const query_result = switch (request) {
                .response_fence => self.terminal.requestThemeResponseFence(),
                .background => self.terminal.requestThemeBackground(),
            };
            query_result catch |err| {
                self.terminal_input_runtime.terminal_theme_monitor.failQuery(now_ms);
                debug_trace.logf("theme", "theme_query_failed kind={s} err={s}", .{
                    @tagName(request),
                    @errorName(err),
                });
            };
        }
        if (self.terminal_input_runtime.terminal_theme_monitor.takeRearmRequest(now_ms)) {
            debug_trace.logf("theme", "theme_notifications_rearmed", .{});
            self.terminal.enableThemeNotifications() catch |err| {
                debug_trace.logf("theme", "theme_notification_enable_failed err={s}", .{@errorName(err)});
            };
            self.terminal.requestThemeColorScheme() catch |err| {
                debug_trace.logf("theme", "theme_color_scheme_query_failed err={s}", .{@errorName(err)});
            };
        }
    }

    fn collectBracketedPasteFacts(self: *App) void {
        if (!self.terminal_input_runtime.bracketed_paste_rearm.take(io_mod.milliTimestamp())) return;
        self.terminal.enableBracketedPaste(self.terminal_input_runtime.paste_events_enabled) catch |err| {
            debug_trace.logf("input", "bracketed_paste_rearm_failed err={s}", .{@errorName(err)});
        };
    }

    pub fn usesT3Session(self: *App) bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.active();
    }

    pub fn t3FollowUpPreviews(self: *App) !?[][]u8 {
        if (!self.usesT3Session()) return null;
        return try self.t3_session.followUpPreviews(self.alloc);
    }

    pub fn t3Footer(self: *App) ?t3_app_runtime.Footer {
        return if (self.usesT3Session()) self.t3_session.footer(self.workspace_root) else null;
    }

    pub fn t3Stream(self: *const App) types.StreamState {
        if (comptime host_target.is_wasm) return .{};
        return self.t3_session.stream();
    }

    pub fn noteT3TurnFinished(self: *App, outcome: types.TurnPresentationOutcome) void {
        self.program_status.noteTurnFinished(outcome);
        if (!self.notificationPreferences().turn_end) return;
        switch (outcome) {
            .completed => self.queueNotification(.{ .kind = .turn_end }),
            .failed => self.queueNotification(.{ .kind = .turn_end, .cue = .@"error" }),
            .interrupted, .paused => {},
        }
    }

    pub fn writeT3AssistantText(self: *App, text: []const u8) !void {
        try SessionAppRuntime.writeAssistantHistoryMarkdown(self, text);
    }

    /// Draws a T3 tool call as the transcript's own tool row.
    pub fn applyT3ToolLifecycle(self: *App, event: types.ToolLifecycleEvent) !void {
        _ = try shell_runtime.applyToolLifecycle(self.alloc, &self.shell, event);
        self.playToolLifecycleSound(event);
        // A running command row reads its command, as native rows do.
        if (event == .authoritative_started) self.shell.nameStartedCommand(self.alloc, self.toolRegistry(self.screenAgent()), self.workspace_root, null, event.authoritative_started);
        self.shell.render_requests.request(.transcript);
    }

    /// Images pasted into the composer, which a T3 send uploads.
    pub fn t3PendingImages(self: *App) []const types.ImageAttachment {
        return self.screenAgent().pending_images.items;
    }

    /// Drops the composer's images and paste blocks once a T3 send owns copies.
    pub fn clearT3ComposerAttachments(self: *App) void {
        const agent = self.screenAgent();
        for (agent.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        agent.pending_images.clearRetainingCapacity();
        paste_blocks_mod.clearBlocks(self.alloc, &self.input_runtime.entities.pasted_blocks);
    }

    pub fn writeT3LiveReply(self: *App, text: []const u8) !void {
        if (text.len == 0) {
            self.shell.clearAssistantTail(self.alloc);
        } else {
            const events = try self.alloc.alloc(assistant_presentation.Event, 1);
            errdefer self.alloc.free(events);
            events[0] = .{ .text = try text_utils.dupeTerminalSafeText(self.alloc, text) };
            const tail_id = self.shell.stageAssistantTail(self.alloc, events);
            self.shell.applyStagedAssistantTail(self.alloc, tail_id);
        }
        self.shell.render_requests.request(.transcript);
    }

    pub fn t3Picker(self: *App) ?t3_app_runtime.Picker {
        if (comptime host_target.is_wasm) return null;
        return self.t3_session.picker(self.input_runtime.edit_state.input.items, self.workspace_root, self.skills.items);
    }

    /// Checks usage again when T3's `/usage` panel is the transcript's tail.
    pub fn refreshT3UsagePanel(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.refreshUsagePanel(self);
    }

    pub fn moveT3Picker(self: *App, delta: i32) bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.movePicker(self, delta);
    }

    pub fn openT3Picker(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.openPicker(self);
    }

    pub fn stopT3Run(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.stopActive(self);
    }

    pub fn requestT3Exit(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.requestExit(self);
    }

    pub fn clearT3Transcript(self: *App) !void {
        self.program_status.noteTurnStarted();
        self.shell.clearTranscript(self.alloc);
        try self.shell.requestTerminalReset(&self.metrics);
    }

    /// Draws a T3 edit's unified diff under its row in Tx's diff rows. It is
    /// its own entry, not an attached diff block, so a finished tool group
    /// does not fold it away.
    pub fn writeT3Diff(self: *App, unified: []const u8) !void {
        const diff_mod = @import("core/output/diff.zig");
        const rows = try diff_mod.formatUnifiedDiff(self.alloc, unified, diff_mod.max_unified_rows, self.shell.layout.cols, .{
            .added_fg = ui_render.diff_added_color_style,
            .removed_fg = ui_render.diff_removed_color_style,
            .context_fg = ui_render.dim_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        });
        defer self.alloc.free(rows);
        if (rows.len != 0) try self.writeTranscript(rows, true);
    }

    pub fn toggleT3Diffs(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.toggleDiffs(self);
    }

    /// Keeps text T3 accepted for Up to recall, as a Tx prompt is kept.
    pub fn recordT3SentText(self: *App, text: []const u8) void {
        InputSubmitRuntime.recordAcceptedTextHistory(self, max_prompt_history, text);
    }

    pub fn submitT3Composer(self: *App) !bool {
        if (comptime host_target.is_wasm) return false;
        return self.t3_session.submit(self);
    }

    pub fn loopCollectFacts(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (comptime !host_target.is_wasm) {
            try self.t3_session.tick(self);
            if (!self.shell.render_requests.hasReason(.first_frame)) {
                input_completion_runtime.CompletionRuntime(App).collectGitHubPicker(self, self.screenAgent());
            }
        }
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;

        if (comptime !host_target.is_wasm) {
            if (self.file_index.joinThreadIfDone(std.heap.c_allocator)) {
                self.shell.render_requests.request(.footer);
            }
            switch (try self.pollSkillsRefresh()) {
                .none, .unchanged => {},
                .adopted, .failed => self.shell.render_requests.request(.footer),
            }
            try app_commands.Handlers(App).collectSkillsRefreshFacts(self, self.screenAgent());
        }
        if (comptime host_profile.native_auth) {
            // Settle a deferred launch credential before admitting prompts.
            try AuthAppRuntime.collectStartupCredentialFacts(self);
            AuthAppRuntime.collectDeferredStartupInventory(self);
        }
        if (comptime host_profile.durable_sessions) {
            SessionAppRuntime.collectInterruptedTurnHint(self);
            SessionAppRuntime.renameRexSessionAfterFirstFrame(self);
            try SessionAppRuntime.pollPendingInputRestore(self, self.screenAgent());
        }
        // Before the submit facts: a held prompt starts with the settings the gate decided in this same tick (R2.1).
        try app_commands.Handlers(App).collectHookGateFacts(self);
        InputSubmitRuntime.collectPendingSubmissionFacts(self, self.screenAgent());
        try InputSubmitRuntime.collectLaunchPromptFacts(self, max_prompt_history);
        InputAppRuntime.collectFilePickerFacts(self, self.screenAgent());
        if (comptime !host_target.is_wasm) try InputAppRuntime.collectClipboardImageFacts(self);

        try self.collectThemeFacts();
        self.collectBracketedPasteFacts();
        if (comptime !host_target.is_wasm) try TerminalClipboardAppRuntime.collectFacts(self);

        if (comptime !host_target.is_wasm) {
            UpgradeAppRuntime.collectUpgradeFacts(self);
        }
        app_permission_runtime.Runtime(App).tick(
            self,
            app_permission_runtime.monotonicMillis(),
        );
        InstancesAppRuntime.syncRecord(self);

        if (try self.model_cache.pollLoadTransition()) {
            TokenPassCheckRuntime.observeCatalog(self);
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectHeldModelQueryFacts(self, self.screenAgent())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectUsageDashboardFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (try app_commands.Handlers(App).collectInfoPanelFacts(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime !build_options.libtx) try app_commands.Handlers(App).collectModFacts(self);
        try app_commands.Handlers(App).collectMcpHostFacts(self, self.screenAgent());
        try app_commands.Handlers(App).collectHookVerbFacts(self);
        try app_commands.Handlers(App).collectFolderTrustFacts(self);
        if (self.launch_completion.refresh(self.alloc, self.input_runtime.edit_state.input.items, io_mod.homeDir(), self.workspace_root, self.instances.seed.launchDefaults())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.theme_catalog.collect(self.alloc, self.input_runtime.edit_state.input.items, @import("core/themes/themes.zig").markedValue())) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        try app_commands.Handlers(App).collectShellSnapshotFacts(self);
        try app_commands.Handlers(App).collectCreditsFacts(self);
        if (try TokenPassCheckRuntime.collect(self)) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (comptime host_profile.native_auth or host_profile.js_host_auth) {
            try AuthAppRuntime.collectProviderPreparationFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSourceInventoryFacts(self, self.screenAgent());
            try AuthAppRuntime.collectSignInFacts(self, self.screenAgent());
        }
        if (comptime host_profile.native_auth) {
            try AuthAppRuntime.collectApiKeySaveFacts(self, self.screenAgent());
            try AuthAppRuntime.collectRemoteRevocationFacts(self);
            try AuthAppRuntime.collectTeamListFacts(self);
        }
        try self.processNextCooperativePrompt(self.screenAgent());

        const cols_before_resize = self.shell.layout.cols;
        if (self.terminal_input_runtime.native_clear_probe.active() or
            self.terminal_input_runtime.native_clear_probe.awaitingLateResponse())
        {
            try self.collectNativeClearProbeFacts();
        } else {
            shell_runtime.collectResizeFacts(
                self.terminal,
                &self.shell,
                &self.metrics,
                &self.terminal_input_runtime.terminal_cursor_probe,
                &resize_interlock,
                footer_rows,
                resize_debounce_ms,
                !InputAppRuntime.terminalPasteActive(self) and !self.auth.apiKeyEntryActive(),
            ) catch |err| {
                if (err != error.TerminalTooSmall and err != error.UnableToReadTerminalSize) {
                    return err;
                }
            };
        }
        // Terminal width changed with the modal open, so the footer
        // panel needs to re-wrap labels and descriptions.
        if (self.screenAgent().question_prompt.isActive() and cols_before_resize != self.shell.layout.cols) {
            self.shell.render_requests.request(.modal);
        }
        if (cols_before_resize != self.shell.layout.cols) {
            self.input_runtime.vertical_navigation.reset();
        }

        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.pollSessionPicker(self, self.screenAgent());
            if (try AgentsAppRuntime.pollSessionTitles(self)) {
                RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
            }
            // A parent's `close` leaves its subagent's agent for the loop to drop.
            const dropped = AgentsAppRuntime.dropClosedSubagents(self) catch |err| blk: {
                debug_trace.logf("host", "closed subagents not dropped err={s}", .{@errorName(err)});
                break :blk false;
            };
            if (dropped) RenderAppRuntime.requestActiveSurfaceFrame(self, .footer);
        }
        if (self.shell.transcript_archive_request) |back| {
            // A Ctrl+O page needs an older compaction cycle from the log,
            // which a background thread reads.
            SessionAppRuntime.loadTranscriptArchive(self, self.screenAgent(), back) catch |err| {
                debug_trace.logf("full_transcript_cache", "archive_load_failed back={d} err={s}", .{ back, @errorName(err) });
                if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
                RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
            };
        }
        const archive_installed = SessionAppRuntime.pollTranscriptArchive(self, self.screenAgent()) catch |err| blk: {
            debug_trace.logf("full_transcript_cache", "archive_load_failed err={s}", .{@errorName(err)});
            if (err == error.TranscriptArchiveDamaged) self.shell.damageTranscriptArchive() else self.shell.failTranscriptArchive();
            break :blk true;
        };
        if (archive_installed and self.shell.fullTranscriptActive()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        try self.shell.prewarmFullTranscriptPage(
            self.fullTranscriptSidecarCapability(self.screenAgent()),
            self.fullTranscriptDiffResolver(),
        );
        if (try self.shell.pollFullTranscriptPageLoad()) {
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (!self.shell.fullTranscriptActive() and
            self.shell.takeReadyFullTranscriptOpen() and
            self.terminal.alternate_screen_owner == .none and
            !self.screenAgent().approval_prompt.isActive())
        {
            try app_lifecycle.openFullTranscript(
                self.alloc,
                &self.terminal,
                &self.shell,
                &self.metrics,
            );
            debug_trace.logf(
                "full_transcript",
                "depth_transition from=inline to=full route=root trigger=ctrl_o",
                .{},
            );
            RenderAppRuntime.requestActiveSurfaceFrame(self, .modal);
        }
        if (self.shell.takeFullTranscriptPreparationFailure()) {
            if (self.shell.fullTranscriptActive()) {
                try app_lifecycle.closeFullTranscript(
                    self.alloc,
                    &self.terminal,
                    &self.shell,
                    &self.metrics,
                );
            }
            try self.writeDomainNotice(.{
                .topic = "transcript",
                .tone = .@"error",
                .body = "Full transcript preparation failed. The reader was closed instead of showing stale content.",
            }, true);
        }
        const input_now_ms = io_mod.milliTimestamp();
        try InputAppRuntime.expireTerminalInputGestures(self, self.screenAgent(), input_now_ms);
        try InputAppRuntime.endStalledContinuation(self, self.screenAgent(), input_now_ms);
        const terminal_input = InputAppRuntime.flushQuietTerminalAction(self, input_now_ms, input_escape_timeout_ms);
        try self.routeTerminalInputIngress(terminal_input);
        // Posts go first, before any agent's events, the shown one's too. A
        // message carries who started the turn that sent it
        // (`messageStartedBy`), so it stays right when that turn's end is
        // handled first.
        AgentsAppRuntime.takePosts(self);
        if (comptime !host_target.is_wasm) {
            if (self.monitor_enabled) MonitorAppRuntime.tick(self);
        }
        try tickAgentInContext({}, self, self.screenAgent());
        // Every other agent keeps working while it is hidden, each handled in
        // its own context.
        try AgentsAppRuntime.tickChildren(self, {}, tickAgentInContext);
        AgentsAppRuntime.noteFinishedTurns(self);
        self.releaseHeldNotifications();
        AgentsAppRuntime.settleChildRuns(self);
        AgentsAppRuntime.settleLentQuestion(self);
        AgentsAppRuntime.settleModelChoiceTarget(self);
        AgentsAppRuntime.settleLentWaitCard(self);
        AgentsAppRuntime.lendPrompt(self);
        AgentsAppRuntime.reportSubagentStatus(self);
        HerdrAppRuntime.reconcile(self);
        if (self.t3_session.active()) self.t3_session.reportResume(self) else SessionAppRuntime.reportProgramResume(self);
        SessionAppRuntime.noticeRexRule(self);
    }

    /// Gives a subagent's question lent to main's prompt back to it, before
    /// main's own question or session change takes the prompt.
    pub fn returnLentQuestion(self: *App) void {
        _ = AgentsAppRuntime.returnQuestion(self);
    }

    /// Gives the wait card a view holds back to its subagent, before a menu,
    /// the alternate screen or another screen takes the footer.
    pub fn returnLentWaitCard(self: *App) void {
        _ = AgentsAppRuntime.returnWaitCard(self);
    }

    /// Whether the view on screen shows a wait card.
    pub fn waitCardShows(self: *const App) bool {
        return self.wait_card_lender != null;
    }

    /// The open agent at address `key`, or null once it closed.
    pub fn openAgentAt(self: *App, key: usize) ?*agents.Agent {
        return AgentsAppRuntime.openAgentAt(self, key);
    }

    /// Whether `agent`'s request waits for the person right now, which is when
    /// a picker's choice for it continues that request.
    pub fn requestWaitsForUser(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentRequestWaitsForUser(self, agent);
    }

    /// Runs the choice the person pressed on the card, in the context of the
    /// subagent that waits. False when no card shows.
    pub fn answerWaitCard(self: *App, choice: wait_card.Choice) !bool {
        return AgentsAppRuntime.answerWaitCard(self, choice);
    }

    /// Opens the model picker for `agent`, so a subagent's wait changes its
    /// own model from the view the person is on.
    pub fn openModelPickerFor(self: *App, agent: *agents.Agent) !void {
        try input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(self, agent, "card_model_picker");
    }

    /// Tells main that a subagent's question prompt waits for the person, with
    /// the fixed reason of its source and none of its text.
    pub fn noteChildQuestionPrompt(self: *App, agent: *agents.Agent, source: worker_runtime.QuestionPromptSource) void {
        AgentsAppRuntime.noteChildQuestionPrompt(self, agent, source);
    }

    /// Whether `agent`'s own wait is for a sign-in, hidden or on screen.
    pub fn agentWaitsForSignIn(self: *App, agent: *agents.Agent) bool {
        return AgentsAppRuntime.agentWaitsForSignIn(self, agent);
    }

    /// `agent`'s fast mode, and the setter the model picker uses so a
    /// subagent's choice never changes the screen's mode.
    pub fn fastModeOf(self: *App, agent: *const agents.Agent) bool {
        return AgentsAppRuntime.fastModeOf(self, agent);
    }

    pub fn setFastModeFor(self: *App, agent: *agents.Agent, enabled: bool) void {
        AgentsAppRuntime.setFastModeFor(self, agent, enabled);
    }

    /// True while main's prompt holds a subagent's question.
    pub fn questionLentToMain(self: *const App) bool {
        return self.question_lender != null;
    }

    /// Runs an answer or cancel of the question on main's screen in the
    /// context of the subagent that asked it. False for main's own question.
    pub fn answerLentQuestion(self: *App, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentQuestion(self, body);
    }

    /// Readies the subagent on screen, if any, for a turn the user starts
    /// there, which then runs as main's does. True when it admitted one.
    pub fn prepareSubagentOnScreen(self: *App, agent: *agents.Agent) !bool {
        return AgentsAppRuntime.prepareOwnTurn(self, agent);
    }

    /// Opens the work for the turn `prepareSubagentOnScreen` admitted, once
    /// the user's text is queued.
    pub fn openSubagentTurnWork(self: *App) void {
        AgentsAppRuntime.openOwnTurnWork(self);
    }

    /// `/launch`: another instance on the host, shown.
    pub fn launchInstance(self: *App, profile_name: ?[]const u8) !void {
        try InstancesAppRuntime.launchAndShow(self, profile_name);
    }

    /// The instances startup was asked for after the first one.
    pub fn launchStartupInstances(self: *App) void {
        InstancesAppRuntime.launchStartupInstances(self);
    }

    /// `/close`: the instance on screen and its subagents.
    pub fn closeInstanceOnScreen(self: *App) !void {
        try InstancesAppRuntime.closeOnScreen(self);
    }

    /// ↓, Ctrl+X, and `/agents`: opens the agent list in place of any other
    /// footer menu or panel.
    pub fn openAgentsMenu(self: *App) !void {
        // The list may show another instance, and a hidden one is never
        // polled, so the session picker closes too
        // (`tests/tla/session_picker/SessionOpen.tla` SwitchAway).
        app_commands.Handlers(App).closeFooterMenus(self);
        try AgentsAppRuntime.openMenu(self);
    }

    /// Closes the menus that search with `agent`'s composer, its session
    /// picker and the open its row runs too (`closeQueryMenus`).
    pub fn closeQueryMenus(self: *App, agent: *agents.Agent, reason: []const u8) void {
        _ = app_commands.Handlers(App).closeQueryMenus(self, agent, reason);
    }

    /// The auth picker takes the footer and Enter on the instance on screen,
    /// whichever request or command opened it.
    fn closeQueryMenusForAuthPicker(context: *anyopaque) void {
        const self: *App = @ptrCast(@alignCast(context));
        self.closeQueryMenus(if (self.agent_on_screen) |child| &child.agent else &self.main_agent, "auth_picker_opened");
    }

    pub fn closeAgentsMenu(self: *App) void {
        _ = AgentsAppRuntime.closeMenu(self);
    }

    /// The instance list as the footer draws it now.
    pub fn agentsMenuProjection(self: *App) render_input.AgentsMenuProjection {
        return AgentsAppRuntime.menuProjection(self);
    }

    /// Applies profile `name` to instance `agent`.
    pub fn applyInstanceProfile(self: *App, agent: *agents.Agent, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyProfile(self, agent, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.reportProfile(self, agent, "instance");
        }
    }

    /// Puts the first instance in profile `name` after startup, as
    /// `--profile` would have: its tools, prompt, and permission mode.
    pub fn applyFirstInstanceProfile(self: *App, name: []const u8) !void {
        if (comptime host_profile.tools) {
            try ProfileAppRuntime.applyLaunchProfile(self, name, builtin_context.prompt_policy.system_prompt, builtin_tools.advertisement_set);
            try ProfileAppRuntime.applyLaunchMode(self);
        }
    }

    /// Instance `agent`'s permission mode: its profile's own, else `parent`.
    pub fn instanceProfileMode(_: *App, agent: *agents.Agent, parent: PermissionMode) PermissionMode {
        return ProfileAppRuntime.profileMode(agent, "instance", parent);
    }

    /// The footer's agent indicator, such as "tx 2/3 ↓".
    pub fn footerAgentLabel(self: *App) []const u8 {
        return AgentsAppRuntime.footerIndicator(self);
    }

    /// True while a subagent, not an instance, is on screen.
    pub fn subagentOnScreen(self: *const App) bool {
        const on_screen = self.agent_on_screen orelse return false;
        return on_screen.agent.role == .subagent;
    }

    /// The instance a notice on a subagent's screen points back to.
    pub fn subagentHome(self: *App, name_buf: []u8) ?AgentsAppRuntime.Home {
        return AgentsAppRuntime.homeOfScreen(self, name_buf);
    }

    /// The trace name of the agent on screen: `main` or the subagent's id.
    pub fn screenAgentId(self: *const App) []const u8 {
        return if (self.agent_on_screen) |child| child.id else "main";
    }

    /// The session id of subagent `agent`, or null for an instance.
    pub fn subagentIdOf(self: *App, agent: *const agents.Agent) ?[]const u8 {
        if (agent.role != .subagent) return null;
        for (self.child_agents.items) |child| {
            if (&child.agent == agent) return child.id;
        }
        return null;
    }

    /// Notes that subagent `agent`'s approval or question just showed, so
    /// the instance's screen shows its tree's prompts oldest first.
    pub fn notePromptAsked(self: *App, agent: *const agents.Agent, kind: AgentsAppRuntime.PromptKind) void {
        AgentsAppRuntime.notePromptAsked(self, agent, kind);
    }

    /// The person answered a subagent's request on its own screen, so its
    /// registry binding goes with it and main's later answer reads that it no
    /// longer waits.
    pub fn withdrawAnsweredApproval(self: *App, agent: *agents.Agent) void {
        AgentsAppRuntime.withdrawAnsweredApproval(self, agent);
    }

    /// Whether `agent` keeps its approval prompt this pass,
    /// because an approval is lent between main and a subagent.
    pub fn keepLentApproval(self: *App, agent: *agents.Agent, pending: ?permission_request.PermissionRequest) bool {
        return AgentsAppRuntime.keepLentApproval(self, agent, pending);
    }

    /// The id of the subagent whose approval main's prompt shows, while main
    /// is on screen, or null for main's own.
    pub fn lentApproval(self: *App) ?[]const u8 {
        const child = AgentsAppRuntime.lentApproval(self, self.screenAgent()) orelse return null;
        return child.id;
    }

    /// The worker that owns the approval on screen: the subagent's while its
    /// request is lent to that screen, else the screen agent's own.
    pub fn approvalWorker(self: *App, agent: *agents.Agent) *WorkerRuntime {
        return AgentsAppRuntime.approvalWorker(self, agent);
    }

    /// Runs a cancel of the approval on main's screen in the context of the
    /// subagent it came from. False for main's own approval.
    pub fn answerLentApproval(self: *App, agent: *agents.Agent, comptime body: fn (*App, *agents.Agent) anyerror!void) !bool {
        return AgentsAppRuntime.answerLentApproval(self, agent, body);
    }

    pub fn subagentDisplayName(self: *App, id: []const u8) []const u8 {
        const child = AgentsAppRuntime.findChild(self, id) orelse return id;
        return child.displayName();
    }

    /// The view's name for `agent`, for a notice about a subagent's own
    /// change made from another view.
    pub fn agentNameOf(self: *App, agent: *const agents.Agent) []const u8 {
        return AgentsAppRuntime.agentNameOf(self, agent);
    }

    /// The footer note for a hidden agent waiting on the user.
    pub fn hiddenAgentWaitingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.waitingNote(self, buf);
    }

    /// The footer note for hidden subagents working, such as
    /// "1 subagent working".
    pub fn hiddenAgentWorkingNote(self: *App, buf: []u8) []const u8 {
        return AgentsAppRuntime.workingNote(self, buf);
    }

    /// The activity row while the agent on screen waits on its subagents.
    pub fn subagentWaitStatus(self: *App) app_agents_runtime.SubagentWait {
        return AgentsAppRuntime.subagentWaitStatus(self);
    }

    /// How many subagents the agent on screen waits on while idle.
    pub fn subagentWaitCount(self: *App) usize {
        return AgentsAppRuntime.subagentWaitCount(self);
    }

    fn tickAgentWorkerOnce(
        self: *App,
        agent: *agents.Agent,
        handlers: app_worker_runtime.WorkerEventHandlers,
    ) anyerror!void {
        if (comptime host_target.is_wasm) {
            try WorkerAppRuntime.tick(self, agent, handlers);
        } else {
            // Past the budget the drain puts the rest back, so the loop reads
            // keys and paints before applying them.
            try WorkerAppRuntime.tickWithinBudget(self, agent, handlers, app_worker_runtime.interactive_drain_budget_ns);
        }
    }

    /// Handles the events and paced text of the agent in context.
    fn tickAgentInContext(_: void, self: *App, agent: *agents.Agent) anyerror!void {
        // An agent's session can start while another's transcript is on
        // screen; its transcript window starts the first time its own is.
        SessionAppRuntime.ensureTranscriptWindow(self, agent);
        const was_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        const handlers = app_callbacks.Bindings(App).workerEventHandlers(agent);
        AgentAppRuntime.serviceMcpCallBuilds(self, agent, &ignored_list_entries, max_list_entries, max_read_file_bytes, max_read_file_lines, max_read_file_line_len, max_command_output_bytes, builtin_gateway.retry_count, builtin_gateway.defaultChatUrl());
        try tickAgentWorkerOnce(self, agent, handlers);
        const now_paused_by_prompt = app_callbacks.Bindings(App).pacerPausedByPrompt(self, agent);
        if (!was_paused_by_prompt and now_paused_by_prompt and agent.worker.hasPendingEvents()) {
            try tickAgentWorkerOnce(self, agent, handlers);
        }
        const now_ns = io_mod.nanoTimestamp();
        if (!now_paused_by_prompt) {
            try self.pacer.tick(self.alloc, now_ns, self.pacerCallbacks());
        } else {
            self.pacer.pause(now_ns);
        }
    }

    pub fn loopCommitFrame(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        defer SessionAppRuntime.finishDeferredSessionInputReplay(self, self.screenAgent());
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        if (self.terminal_input_runtime.native_clear_probe.active()) return;
        _ = self.admitPendingResizeSignal("post_input");
        InputAppRuntime.prepareFilePicker(self, self.screenAgent());
        if (comptime !host_target.is_wasm) {
            if (self.shell.sessionScrollbackHandoffPending()) {
                try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
                if (self.shell.sessionScrollbackHandoffPending()) return;
            }
        }
        _ = try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history);
        if (self.should_exit) return;
        if (!InputAppRuntime.holdFrameForFileListing(self, self.screenAgent(), app_permission_runtime.monotonicMillis())) try self.flushRequestedFrame();
        if (comptime !host_target.is_wasm) {
            try SessionAppRuntime.settlePendingLiveSessionTransition(self, self.screenAgent());
            if (try InputAppRuntime.flushDeferredSessionInput(self, input_limits, max_prompt_history)) try self.flushRequestedFrame();
        }
    }

    pub fn admitPendingApprovalResize(self: *App) bool {
        return self.admitPendingResizeSignal("approval_input");
    }

    pub fn claimApprovalAffirmative(_: *App) bool {
        return resize_interlock.claimAffirmative();
    }

    pub fn releaseApprovalAffirmative(_: *App) void {
        resize_interlock.releaseAffirmative();
    }

    pub fn admitPendingResizeSignal(self: *App, source: []const u8) bool {
        return shell_runtime.admitResizeSignal(
            &self.shell,
            &resize_interlock,
            io_mod.milliTimestamp(),
            resize_debounce_ms,
            source,
        );
    }

    fn handleCursorDeferredInputByte(self: *App, byte: u8) !void {
        if (self.terminal_input_runtime.native_clear_probe.active()) {
            if (self.terminal_input_runtime.native_clear_probe.canRetainBytes(1)) {
                try self.terminal_input_runtime.native_clear_probe.retainBytes(self.alloc, &.{byte});
                return;
            }

            _ = self.terminal_input_runtime.terminal_cursor_probe.expire(io_mod.milliTimestamp());
            self.terminal_input_runtime.native_clear_probe.disable(true);
            debug_trace.logf("native_clear", "native_clear_probe_overflow", .{});
            try self.finishNativeClearProbe(false);
        }
        try self.handleTerminalInputByte(byte);
    }

    fn routeActivePasteTransportByte(self: *App, byte: u8) !bool {
        return InputAppRuntime.routeActivePasteIngressByteWithLimits(
            self,
            byte,
            input_limits,
            max_prompt_history,
        );
    }

    fn handleAfterThemeMonitorByte(self: *App, byte: u8) !void {
        if (try self.routeActivePasteTransportByte(byte)) return;
        if (!self.terminal_input_runtime.terminal_cursor_probe.interceptsInput()) {
            if (try self.beginNativeClearProbe(byte)) return;
            try self.handleTerminalInputByte(byte);
            return;
        }

        if (self.terminal_input_runtime.native_clear_probe.active()) {
            try self.handleNativeClearProbeInput(byte);
            return;
        }

        self.terminal_input_runtime.terminal_cursor_probe.noteInputActivity(io_mod.milliTimestamp());
        switch (self.terminal_input_runtime.terminal_cursor_probe.feed(byte)) {
            .pending => {},
            .position => |position| {
                shell_runtime.completeResizeCursorProbe(&self.shell, position);
            },
            .late_response => {
                if (self.terminal_input_runtime.native_clear_probe.awaitingLateResponse()) {
                    self.terminal_input_runtime.native_clear_probe.finishLateResponse();
                    debug_trace.logf("native_clear", "native_clear_probe_late_response_discarded", .{});
                } else {
                    debug_trace.logf("resize", "cursor_measure_late_response_discarded", .{});
                }
            },
            .forward => |forwarded| {
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleTerminalInputByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    fn handleThemeMonitorByte(self: *App, byte: u8) !void {
        const now_ms = io_mod.milliTimestamp();
        const monitor = &self.terminal_input_runtime.terminal_theme_monitor;
        if (comptime !host_target.is_wasm) {
            monitor.expectClipboardReply(self.terminal_input_runtime.terminal_clipboard_reader.pending());
        }
        switch (monitor.feed(byte, now_ms)) {
            .pending, .consumed => {},
            // The WebAssembly hosts never ask for the clipboard.
            .clipboard_packet => if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.beginPacket(self.alloc, now_ms);
            },
            .clipboard_mode => |support| if (comptime !host_target.is_wasm) {
                self.terminal_input_runtime.terminal_clipboard_reader.noteModeReport(self.alloc, support, now_ms);
            },
            .forward => |forwarded| {
                for (forwarded.slice()) |forwarded_byte| {
                    try self.handleAfterThemeMonitorByte(forwarded_byte);
                    if (self.should_exit) return;
                }
            },
        }
    }

    pub fn loopHandleByte(ctx: *anyopaque, byte: u8) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (!try WorkerAppRuntime.authorizeInteractiveAdmission(self, self.screenAgent())) return;
        const deferred_source = self.terminal_input_runtime.consumeDeferredTerminalInputDispatch();

        if (deferred_source) |source| {
            switch (source) {
                .cursor_probe => {
                    if (try self.routeActivePasteTransportByte(byte)) return;
                    try self.handleCursorDeferredInputByte(byte);
                },
                .theme_monitor => try self.handleAfterThemeMonitorByte(byte),
            }
            return;
        }

        // A clipboard reply takes its bytes before anything else, so none of
        // it reaches the composer. A byte it declines is ordinary input.
        const clipboard_reader = &self.terminal_input_runtime.terminal_clipboard_reader;
        if (comptime !host_target.is_wasm) {
            if (clipboard_reader.ownsInput() and clipboard_reader.feedOwnedByte(
                self.alloc,
                byte,
                io_mod.milliTimestamp(),
            )) return;
        }

        switch (ui_input.terminalInputOwner(
            &self.terminal_input_runtime.terminal_theme_monitor,
            InputAppRuntime.terminalPasteActive(self),
        )) {
            .theme_monitor => {
                try self.handleThemeMonitorByte(byte);
                return;
            },
            .paste => {
                const routed = try self.routeActivePasteTransportByte(byte);
                std.debug.assert(routed);
                return;
            },
            .tx_input => {},
        }

        if (self.terminal_input_runtime.terminal_theme_monitor.enabled) {
            try self.handleThemeMonitorByte(byte);
            return;
        }
        try self.handleAfterThemeMonitorByte(byte);
    }

    pub fn loopSettleInputDeliveryEpoch(ctx: *anyopaque) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.terminal_input_runtime.markDeferredSessionDeliveryEpoch(self.alloc);
        if (!InputAppRuntime.terminalPasteActive(self)) return;
        try InputAppRuntime.settleTerminalPasteDeliveryEpochWithLimits(
            self,
            self.screenAgent(),
            input_limits,
        );
    }

    pub fn loopNextCollectedByte(ctx: *anyopaque) ?u8 {
        const self: *App = @ptrCast(@alignCast(ctx));
        return self.terminal_input_runtime.takeDeferredTerminalInputByte();
    }
};

comptime {
    if (!builtin.is_test and !host_target.is_wasm) {
        @export(&main, .{ .name = "main" });
    }
}

pub fn runWasmTerminal(init: std.process.Init) !void {
    if (comptime !host_target.is_wasm or build_options.wasm_surface != .term) {
        @compileError("runWasmTerminal requires -Dwasm-surface=term");
    }
    io_mod.setIo(init.io);
    io_mod.setEnvironMap(init.environ_map);
    const alloc = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args.deinit();
    _ = args.skip();
    var cli_args: std.ArrayList([:0]const u8) = .empty;
    defer cli_args.deinit(alloc);
    while (args.next()) |arg| try cli_args.append(alloc, arg);

    const parsed = try cli_surface.parseInteractiveLaunch(
        alloc,
        cli_args.items,
        builtin_commands.topLevelRegistry(),
    );
    var launch = switch (parsed) {
        .interactive => |value| value,
        .noninteractive => |value| {
            var noninteractive = value;
            defer noninteractive.deinit(alloc);
            return error.WasmTerminalInteractiveLaunchRequired;
        },
    };
    defer launch.deinit(alloc);
    if (launch.requested_resume) |*target| {
        if (try cli_surface.resolveResumeFolder(alloc, target)) |_| return error.WasmTerminalResumeFolderRefused;
    }
    const outcome = try app_entry_runtime.runInteractiveCooperative(App, alloc, &launch, .local);
    switch (outcome) {
        .returned => {},
        .exit => |code| if (code != 0) return error.WasmTerminalExited,
    }
}

pub fn main(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) callconv(.c) c_int {
    // tx exports its own C main, so Zig's start code does not set up the signal stack or the segfault handler.
    std.Thread.maybeAttachSignalStack();
    std.debug.maybeEnableSegfaultHandler();
    io_mod.reserveClosedStandardStreams();
    mainC(c_argc, c_argv, c_envp) catch return 1;
    return 0;
}

fn mainC(c_argc: c_int, c_argv: [*][*:0]c_char, c_envp: [*:null]?[*:0]c_char) !void {
    // Before any mode reads the environment or starts a program, so none inherits the terminal's token.
    ui_program_resume.takeToken(c_envp);
    if (c_argc > 0) ui_program_resume.rememberProgramName(c_argv[0]);
    const raw_args = rawArgs(c_argc, c_argv);
    const raw_env: RawEnviron = @ptrCast(c_envp);
    // The built-in remote runner comes first (spec L4): no settings, update check, sessions, MCP or terminal setup.
    if (isBuiltinRunnerInvocation(raw_args)) runBuiltinRunner(raw_args, raw_env);
    // Before any mode runs, since terminal helpers write under tx's folder too.
    try useTxHomeFromEnv(raw_env);

    if (rexPluginActionRaw(raw_args)) |action| {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
        const exe_len = try std.process.executablePath(threaded.io(), &exe_buf);
        rex_plugin.run(processAllocator(), action, exe_buf[0..exe_len]) catch |err| {
            const message = switch (err) {
                error.RexConfigFolderUnknown => "tx: couldn't find Rex's config folder. Set REX_CONFIG or HOME and try again.\n",
                error.RexInitBlockUnterminated => "tx: Rex's init.lua has a `-- >>> tx >>>` line without its `-- <<< tx <<<` end. Fix or remove that block, then try again. Nothing was changed.\n",
                else => "tx: couldn't update Rex's config. Nothing was changed if this happened before the files were written.\n",
            };
            std.Io.File.stderr().writeStreamingAll(threaded.io(), message) catch {};
            debug_trace.logf("rex_plugin", "failed err={s}", .{@errorName(err)});
            return err;
        };
        return;
    }

    if (isThreadsCommandRaw(raw_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        // `run` has already said what went wrong on stderr.
        threads_command.run(processAllocator(), threaded.io()) catch std.process.exit(1);
        return;
    }

    if (t3_exit_settle.targetFromRaw(raw_args)) |target| {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        // Nobody reads this process's output; the parent has exited.
        t3_exit_settle.run(processAllocator(), threaded.io(), target) catch std.process.exit(1);
        return;
    }

    if (mcp_owner.isModeRaw(raw_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        // The servers run here now, so a session's trace asks this process
        // for them; it starts in the session's directory.
        debug_trace.configureFromEnv(processAllocator(), ".");
        try mcp_owner.run(processAllocator(), std.mem.sliceTo(raw_args[2], 0), build_options.app_version);
        return;
    }

    if (comptime terminal_native_session.isSupported()) {
        if (terminal_native_session.isControlModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runControlMarker(raw_args);
            return;
        }
        if (terminal_native_session.isLauncherModeRaw(raw_args)) {
            io_mod.setRawEnviron(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
            defer threaded.deinit();
            io_mod.setIo(threaded.io());
            try terminal_native_session.runLauncher(processAllocator());
            return;
        }
    }

    if (shouldRunBenchmarkNoArgRaw(raw_args, raw_env)) {
        switch (cli_surface.parse(builtin_commands.top_level_registry, &.{})) {
            .interactive => exitFast(0),
            else => exitFast(1),
        }
    }

    var cli_arg_buf: [64][:0]const u8 = undefined;
    const cli_args = if (raw_args.len <= 1) &.{} else try cliArgsFromRaw(raw_args, &cli_arg_buf);
    if (command_runner.isForegroundSessionInvocation(cli_args)) {
        io_mod.setRawEnviron(raw_env);
        const process_args = argsFromRaw(raw_args);
        var threaded = std.Io.Threaded.init(processAllocator(), processIoOptions(process_args, environBlockFromRaw(raw_env)));
        defer threaded.deinit();
        io_mod.setIo(threaded.io());
        try command_runner.runForegroundSessionBootstrap(cli_args);
        return;
    }
    if (cli_args.len > 0 and isTopLevelHelp(cli_args)) {
        try writeTopLevelHelpFast(raw_env);
        exitFast(0);
    }
    try runNonBenchmark(raw_args, raw_env, cli_args);
}

/// `TX_HOME` replaces `~/.tx` for the whole process. A bad value stops
/// tx before it reads or writes anything there.
fn useTxHomeFromEnv(raw_env: RawEnviron) !void {
    const value = rawEnvValue(raw_env, "TX_HOME") orelse return;
    profile_paths.useTxHome(value, rawEnvValue(raw_env, "HOME")) catch |err| {
        try writeStderrFast(switch (err) {
            error.TxHomeNotAbsolute => "tx: TX_HOME must be an absolute path\n",
            error.TxHomeIsRoot => "tx: TX_HOME can't be the root folder\n",
            error.TxHomeIsHome => "tx: TX_HOME can't be your home folder; tx keeps its folder private\n",
        });
        exitFast(1);
    };
    if (namesNonFolderRaw(value)) {
        try writeStderrFast("tx: TX_HOME must name a folder, but it or a folder above it is a file\n");
        exitFast(1);
    }
    // tx creates its own folder on first use, but opens the folder that holds
    // it directly, so that one has to exist.
    if (profile_paths.txHomeParent()) |parent| createFolderPathRaw(parent);
}

/// Whether `path` is a file, or a path through one, rather than a folder or
/// nothing yet. Asking for `path/` makes the system resolve it as a folder.
/// This runs before tx's I/O is set up, so it calls libc.
fn namesNonFolderRaw(path: []const u8) bool {
    var buffer: [std.Io.Dir.max_path_bytes + 2]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0 or trimmed.len + 2 > buffer.len) return false;
    @memcpy(buffer[0..trimmed.len], trimmed);
    buffer[trimmed.len] = '/';
    buffer[trimmed.len + 1] = 0;
    const rc = std.c.access(@ptrCast(&buffer), std.c.F_OK);
    return rc != 0 and std.posix.errno(rc) == .NOTDIR;
}

/// Creates `path` and every folder above it that is missing. This runs before
/// tx's I/O is set up, so it calls libc; a folder that already exists, or
/// one tx can't create, is left for the first use to report.
fn createFolderPathRaw(path: []const u8) void {
    var buffer: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
    if (path.len == 0 or path.len >= buffer.len) return;
    var end: usize = 1;
    while (end <= path.len) : (end += 1) {
        if (end != path.len and path[end] != '/') continue;
        @memcpy(buffer[0..end], path[0..end]);
        buffer[end] = 0;
        _ = std.c.mkdir(@ptrCast(&buffer), 0o755);
    }
}

fn writeTopLevelHelpFast(raw_env: RawEnviron) !void {
    const columns = topLevelHelpColumns(raw_env);
    const style = topLevelHelpStyle(raw_env);
    var buffer: [builtin_commands.top_level_help_fast_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    // The registry reads the profile to know whether mods are on.
    io_mod.setRawEnviron(raw_env);
    const text = try command_specs.renderTopLevelHelpWithStyle(
        fixed.allocator(),
        builtin_commands.topLevelRegistry(),
        columns,
        version,
        style,
    );
    try writeStdoutFast(text);
}

/// `tx rex install` or `tx rex uninstall`; null for any other command line.
/// `tx threads --json`, which Rex's "Tx: Threads…" runs.
fn isThreadsCommandRaw(raw_args: []const [*:0]const u8) bool {
    return raw_args.len == 3 and std.mem.eql(u8, std.mem.span(raw_args[1]), "threads") and
        std.mem.eql(u8, std.mem.span(raw_args[2]), "--json");
}

fn rexPluginActionRaw(raw_args: []const [*:0]const u8) ?rex_plugin.Action {
    if (raw_args.len != 3 or !std.mem.eql(u8, std.mem.span(raw_args[1]), "rex")) return null;
    return std.meta.stringToEnum(rex_plugin.Action, std.mem.span(raw_args[2]));
}

fn isBuiltinRunnerInvocation(raw_args: []const [*:0]const u8) bool {
    return raw_args.len >= 2 and std.mem.eql(u8, std.mem.span(raw_args[1]), sandbox_policy.subcommand);
}

fn runBuiltinRunner(raw_args: []const [*:0]const u8, raw_env: RawEnviron) noreturn {
    io_mod.setRawEnviron(raw_env);
    const alloc = processAllocator();
    var arena = std.heap.ArenaAllocator.init(alloc);
    const words = arena.allocator().alloc([]const u8, raw_args.len) catch exitFast(sandbox_policy.exit_did_not_run);
    for (raw_args, words) |raw, *word| word.* = std.mem.span(raw);
    var threaded = std.Io.Threaded.init(alloc, processIoOptions(argsFromRaw(raw_args), environBlockFromRaw(raw_env)));
    io_mod.setIo(threaded.io());
    const code = sandbox_policy.runBuiltin(arena.allocator(), words);
    threaded.deinit();
    arena.deinit();
    exitFast(code);
}

fn runNonBenchmark(raw_args: []const [*:0]const u8, raw_env: RawEnviron, cli_args: []const [:0]const u8) !void {
    io_mod.setRawEnviron(raw_env);

    const alloc = processAllocator();
    const auth_mode = credentials.parseAuthMode(rawEnvValue(raw_env, "TX_AUTH_MODE")) catch {
        try writeStderrFast("tx: TX_AUTH_MODE must be local or host-managed\n");
        exitFast(1);
    };
    const cfg = if (cli_args.len == 0)
        emptyEntryConfig(auth_mode)
    else if (needsFullEntryConfig(cli_args))
        fullEntryConfig(auth_mode)
    else
        localEntryConfig(auth_mode);

    var early_threaded: ?std.Io.Threaded = null;
    defer if (early_threaded) |*threaded| threaded.deinit();
    if (needsEarlyThreadedIo(cli_args)) {
        const env_block = environBlockFromRaw(raw_env);
        const process_args = argsFromRaw(raw_args);
        early_threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
        if (early_threaded) |*threaded| io_mod.setIo(threaded.io());
    }

    app_entry_runtime.armCrashRecord(cfg, cli_args);
    const before = try app_entry_runtime.runBeforeInteractive(alloc, cli_args, cfg);
    switch (before) {
        .interactive => |launch| {
            if (t3_app_runtime.enabled(rawEnvValue(raw_env, "TX_T3_URL")) and (launch.requested_resume != null or launch.initial_prompt != null)) {
                try writeStderrFast("tx: Open Tx and select a T3 thread before sending a prompt.\n");
                exitFast(2);
            }
            const env_block = environBlockFromRaw(raw_env);
            const process_args = argsFromRaw(raw_args);
            var threaded = std.Io.Threaded.init(alloc, processIoOptions(process_args, env_block));
            io_mod.setIo(threaded.io());

            var owned_launch = launch;
            // Interactive shutdown has already persisted the session and
            // terminated child processes. What remains is freeing memory and
            // joining threads that can still be waiting on DNS, the network,
            // or a disk scan, so end the process here. The app is declared in
            // this scope because those threads still reference it.
            var app: App = undefined;
            const interactive_auth_mode = if (t3_app_runtime.enabled(rawEnvValue(raw_env, "TX_T3_URL"))) .host_managed else auth_mode;
            const outcome = app_entry_runtime.runInteractive(App, &app, alloc, &owned_launch, interactive_auth_mode) catch exitFast(1);
            exitFast(switch (outcome) {
                .returned => 0,
                .exit => |code| code,
            });
        },
        .returned => {
            if (comptime !build_options.libtx) command_auth.shutdown();
            exitFast(0);
        },
        .exit => |code| {
            if (comptime !build_options.libtx) command_auth.shutdown();
            exitFast(code);
        },
    }
}

fn rawArgs(c_argc: c_int, c_argv: [*][*:0]c_char) []const [*:0]const u8 {
    const argc: usize = @intCast(c_argc);
    const argv: [*][*:0]const u8 = @ptrCast(c_argv);
    return argv[0..argc];
}

fn argsFromRaw(raw_args: []const [*:0]const u8) std.process.Args {
    return .{ .vector = raw_args };
}

/// Options for every process Io. tx starts its own tasks with `io.concurrent`,
/// and they count against the capacity that limits `io.async`. Once tx holds
/// that many tasks, std runs each `io.async` call inline, so
/// `HostName.connect` tries a host's addresses one at a time and waits on an
/// unreachable address instead of returning the reachable one.
fn processIoOptions(process_args: std.process.Args, env_block: std.process.Environ.Block) std.Io.Threaded.InitOptions {
    return .{
        .argv0 = .init(process_args),
        .environ = .{ .block = env_block },
        .async_limit = .unlimited,
    };
}

fn environBlockFromRaw(raw_env: RawEnviron) std.process.Environ.Block {
    var count: usize = 0;
    while (raw_env[count] != null) : (count += 1) {}
    return .{ .slice = raw_env[0..count :null] };
}

fn shouldRunBenchmarkNoArgRaw(raw_args: []const [*:0]const u8, raw_env: RawEnviron) bool {
    return raw_args.len <= 1 and benchmarkEnvPresent(raw_env);
}

fn benchmarkEnvPresent(raw_env: RawEnviron) bool {
    if (comptime builtin.link_libc) {
        if (std.c.getenv("TX_BENCH") != null) return true;
    }
    return rawEnvHas(raw_env, "TX_BENCH");
}

fn rawEnvHas(raw_env: RawEnviron, comptime key: []const u8) bool {
    return rawEnvValue(raw_env, key) != null;
}

fn rawEnvValue(raw_env: RawEnviron, comptime key: []const u8) ?[]const u8 {
    @setRuntimeSafety(false);
    var i: usize = 0;
    while (raw_env[i]) |entry_z| : (i += 1) {
        const entry = std.mem.sliceTo(entry_z, 0);
        if (entry.len <= key.len or entry[key.len] != '=') continue;
        if (std.mem.eql(u8, entry[0..key.len], key)) return entry[key.len + 1 ..];
    }
    return null;
}

fn topLevelHelpColumns(raw_env: RawEnviron) usize {
    if (terminal_env.stdoutColumns()) |columns| return columns;
    if (rawEnvValue(raw_env, "COLUMNS")) |value| {
        if (parseColumnCount(value)) |columns| return columns;
    }
    if (comptime builtin.link_libc) {
        if (std.c.getenv("COLUMNS")) |value_z| {
            if (parseColumnCount(std.mem.sliceTo(value_z, 0))) |columns| return columns;
        }
    }
    return command_specs.top_level_help_default_width;
}

fn topLevelHelpStyle(raw_env: RawEnviron) command_specs.HelpStyle {
    const no_color = terminal_env.noColorValue(rawEnvValue(raw_env, "NO_COLOR"));
    const dumb_terminal = terminal_env.dumbTerminalValue(rawEnvValue(raw_env, "TERM"));
    return topLevelHelpStyleForValues(terminal_env.stdoutIsTerminal(), no_color, dumb_terminal);
}

fn topLevelHelpStyleForValues(is_terminal: bool, no_color: bool, dumb_terminal: bool) command_specs.HelpStyle {
    return if (is_terminal and !no_color and !dumb_terminal) .ansi else .plain;
}

fn parseColumnCount(value: []const u8) ?usize {
    const trimmed = std.mem.trim(u8, value, " \t");
    if (trimmed.len == 0) return null;
    const columns = std.fmt.parseUnsigned(usize, trimmed, 10) catch return null;
    return if (columns == 0) null else columns;
}

fn cliArgsFromRaw(raw_args: []const [*:0]const u8, stack_buf: [][:0]const u8) ![]const [:0]const u8 {
    @setRuntimeSafety(false);
    if (comptime hasPosixArgVector()) {
        if (raw_args.len <= 1) return &.{};
        const cli_len = raw_args.len - 1;
        if (cli_len <= stack_buf.len) {
            for (raw_args[1..], 0..) |arg, i| {
                stack_buf[i] = std.mem.sliceTo(arg, 0);
            }
            return stack_buf[0..cli_len];
        }
    }

    const args = try argsFromRaw(raw_args).toSlice(processAllocator());
    return if (args.len > 0) args[1..] else args[0..0];
}

fn isTopLevelHelp(args: []const [:0]const u8) bool {
    if (args.len == 0) return false;
    return command_specs.matchesTopLevel(builtin_commands.top_level_registry, args[0], .help);
}

fn processAllocator() Allocator {
    if (comptime builtin.link_libc) return std.heap.c_allocator;
    return std.heap.page_allocator;
}

fn writeStdoutFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDOUT_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stdout().writeStreamingAll(io_mod.getIo(), text);
}

fn writeStderrFast(text: []const u8) !void {
    @setRuntimeSafety(false);
    if (comptime builtin.target.os.tag != .windows) {
        var remaining = text;
        while (remaining.len > 0) {
            const written = std.c.write(std.posix.STDERR_FILENO, remaining.ptr, remaining.len);
            if (written <= 0) return error.WriteFailed;
            remaining = remaining[@intCast(written)..];
        }
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), text);
}

fn exitFast(code: u8) noreturn {
    if (comptime builtin.link_libc and builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi) {
        std.c._exit(@intCast(code));
    }
    std.process.exit(code);
}

fn hasPosixArgVector() bool {
    return switch (builtin.target.os.tag) {
        .windows, .freestanding, .other => false,
        .wasi => builtin.link_libc,
        else => true,
    };
}

fn needsFullEntryConfig(args: []const [:0]const u8) bool {
    const command = cli_surface.commandAfterGlobalLaunchArgs(args) orelse return false;
    return std.mem.eql(u8, command, "ask") or
        std.mem.eql(u8, command, "pr") or
        std.mem.eql(u8, command, "issue");
}

fn needsEarlyThreadedIo(args: []const [:0]const u8) bool {
    if (needsFullEntryConfig(args)) return true;
    const effective_args = cli_surface.argsAfterGlobalLaunchArgs(args);
    if (effective_args.len == 0) return false;
    const command = effective_args[0];
    if (std.mem.eql(u8, command, "mcp")) {
        if (effective_args.len < 2) return false;
        // `add` connects to a new HTTP server to sign in when it needs a login.
        return (effective_args.len >= 3 and std.mem.eql(u8, effective_args[1], "add")) or
            std.mem.eql(u8, effective_args[1], "auth") or
            std.mem.eql(u8, effective_args[1], "list") or
            std.mem.eql(u8, effective_args[1], "logout") or
            // The MCP verbs start a host or delete a stored login.
            std.mem.eql(u8, effective_args[1], "show") or
            std.mem.eql(u8, effective_args[1], "login") or
            std.mem.eql(u8, effective_args[1], "remove") or
            std.mem.eql(u8, effective_args[1], "approve") or
            std.mem.eql(u8, effective_args[1], "reject");
    }
    if (std.mem.eql(u8, command, "hook") or std.mem.eql(u8, command, "hooks")) {
        // `tx hook test` starts the hook commands as child processes.
        return effective_args.len >= 2 and std.mem.eql(u8, effective_args[1], "test");
    }
    return std.mem.eql(u8, command, "slack") or
        std.mem.eql(u8, command, "login") or
        std.mem.eql(u8, command, "logout") or
        std.mem.eql(u8, command, "teams") or
        std.mem.eql(u8, command, "provider") or
        std.mem.eql(u8, command, "upgrade") or
        std.mem.eql(u8, command, "update") or
        // Resolve a stored credential, which reads the platform key store out of process.
        std.mem.eql(u8, command, "status") or
        std.mem.eql(u8, command, "doctor") or
        std.mem.eql(u8, command, "models") or
        std.mem.eql(u8, command, "credits") or
        std.mem.eql(u8, command, "balance") or
        // Reads AI Gateway usage reports over HTTP with a deadline.
        std.mem.eql(u8, command, "usage") or
        // `add` and `update` run git, and starting a program allocates.
        std.mem.eql(u8, command, "mod") or
        std.mem.eql(u8, command, "mods");
}

fn fullEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = builtin_context.prompt_policy,
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &ignored_list_entries,
        .max_list_entries = max_list_entries,
        .max_read_file_bytes = max_read_file_bytes,
        .max_read_file_lines = max_read_file_lines,
        .max_read_file_line_len = max_read_file_line_len,
        .max_command_output_bytes = max_command_output_bytes,
        .max_tool_result_bytes = @import("core/tooling/tool_result_limits.zig").default_max_tool_result_bytes,
        .max_history_turns = max_history_turns,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
    };
}

fn localEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = builtin_gateway.default_model,
        .default_agent_step_limit = default_max_agent_steps,
        .models_path = builtin_gateway.models_path,
        .gateway_retry_count = builtin_gateway.retry_count,
        .gateway_chat_url = builtin_gateway.default_chat_url,
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
    };
}

fn emptyEntryConfig(auth_mode: credentials.AuthMode) app_entry_runtime.Config {
    return .{
        .version = version,
        .revision = build_options.git_commit,
        .build_number = build_options.build_number,
        .build_channel = compiled_update_channel,
        .auth_mode = auth_mode,
        .command_catalog = builtin_commands.topLevelRegistry(),
        .default_model = "",
        .default_agent_step_limit = 0,
        .models_path = "",
        .gateway_retry_count = 0,
        .gateway_chat_url = "",
        .gateway_provider = native_gateway_provider,
        .provider_set = builtin_providers.native,
        .process_provider = shell_process_provider.provider,
        .url_opener = url_opener.native_opener,
        .secret_store = native_host.secret_store,
        .prompt_policy = .{ .system_prompt = "" },
        .skill_root_policy = builtin_skills.root_policy,
        .ignored_list_entries = &.{},
        .max_list_entries = 0,
        .max_read_file_bytes = 0,
        .max_read_file_lines = 0,
        .max_read_file_line_len = 0,
        .max_command_output_bytes = 0,
        .max_tool_result_bytes = 0,
        .max_history_turns = 0,
        .context_registry = default_context_registry,
        .mode_registry = builtin_modes.registry,
        .tool_set = builtin_tools.advertisement_set,
        .inspect_mcp_profile_config = builtin_mcp.inspectProfileConfig,
        .inspect_mcp_local_config = builtin_mcp.inspectLocalConfig,
        .load_mcp_host = builtin_mcp.loadHost,
    };
}

fn handleSigWinchNative(_: std.posix.SIG) callconv(.c) void {
    resize_interlock.noteResizeSignal();
    shell_runtime.notifyResizeWakePipe();
}

fn handleSigWinchWeb() callconv(.c) void {
    resize_interlock.noteResizeSignal();
}

const handle_sigwinch: app_lifecycle.ResizeHandler = if (host_target.is_wasm)
    handleSigWinchWeb
else
    handleSigWinchNative;

fn addTestChildAgent(app: *App, id: []const u8) !*app_agents_runtime.ChildAgent {
    const child = try app.alloc.create(app_agents_runtime.ChildAgent);
    errdefer app.alloc.destroy(child);
    child.* = .{ .id = try app.alloc.dupe(u8, id), .agent = .{ .app = @ptrCast(app), .role = .subagent } };
    errdefer app.alloc.free(child.id);
    App.AgentsAppRuntime.shareRestartPhase(app, &child.agent);
    try app.child_agents.append(app.alloc, child);
    return child;
}

/// Records each agent the tick visits and the assistant text of every event
/// it takes, in order. Events live in the C allocator, as the worker's own
/// teardown frees what is left in its queue with it.
const HiddenWorkVisits = struct {
    seen: std.ArrayList(*agents.Agent) = .empty,
    texts: std.ArrayList([]u8) = .empty,

    fn record(self: *HiddenWorkVisits, a: *App, agent: *agents.Agent) anyerror!void {
        try self.seen.append(a.alloc, agent);
        var events = agent.worker.takeEvents();
        defer {
            for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            events.deinit(std.heap.c_allocator);
        }
        for (events.items) |event| switch (event) {
            .assistant_presentation => |presentation| {
                const text = try a.alloc.dupe(u8, presentation.text);
                errdefer a.alloc.free(text);
                try self.texts.append(a.alloc, text);
            },
            else => {},
        };
    }

    fn deinit(self: *HiddenWorkVisits, alloc: Allocator) void {
        for (self.texts.items) |text| alloc.free(text);
        self.texts.deinit(alloc);
        self.seen.deinit(alloc);
    }
};

/// What the tests of a subagent's end build: an app that writes its tab title
/// to /dev/null, and the cleanup its parts need, in the order they need it.
/// Its children point at its `app`, so it stays where `init` built it.
const EndsFixture = struct {
    sink: std.Io.File,
    app: App,

    fn init(self: *EndsFixture) !void {
        // A switch writes the tab title, so keep it off the test runner's stdout.
        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        self.app = .{ .alloc = std.testing.allocator, .shell = .{ .stdout_file = self.sink } };
    }

    fn deinit(self: *EndsFixture) void {
        const alloc = std.testing.allocator;
        self.app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.input_runtime.deinit(alloc);
        self.app.pacer.deinit(alloc);
        self.app.shell.deinit(alloc);
        self.sink.close(std.testing.io);
    }
};

/// Saves a crash report on a thread of its own, so a test can hold what the
/// save must not wait on, see whether the save finished within the test limit,
/// and then let go, so the thread always ends.
const CrashSave = struct {
    app: *App,
    thread: std.Thread = undefined,
    finished: std.Io.Event = .unset,
    saved: ?trace_report.SavedCrashReport = null,
    failure: ?anyerror = null,

    fn start(self: *CrashSave) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *CrashSave) void {
        defer self.finished.set(io_mod.getIo());
        self.saved = self.app.writeCrashReport(error.Unexpected) catch |err| {
            self.failure = err;
            return;
        };
    }

    /// Waits for the save to end and returns the report it saved, which the
    /// caller owns.
    fn report(self: *CrashSave, alloc: Allocator) ![]u8 {
        self.thread.join();
        if (self.failure) |err| return err;
        const saved = self.saved.?;
        defer alloc.free(saved.path);
        return readSavedCrashReport(alloc, saved.path);
    }
};

/// The crash report saved at `path`, read whole. The caller owns it.
fn readSavedCrashReport(alloc: Allocator, path: []const u8) ![]u8 {
    const report_max_bytes: usize = 16 * 1024 * 1024;
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    return io_mod.readFileToEnd(alloc, &file, report_max_bytes);
}

/// An `App` for a test of session approvals. `deinit` stops the subagents the
/// test added, frees the approvals, and tears the `App` down in the order it
/// needs.
const ApprovalsFixture = struct {
    app: App,

    fn deinit(self: *ApprovalsFixture) void {
        App.AgentsAppRuntime.shutdownChildren(&self.app);
        app_permission_runtime.Runtime(App).deinitSessionGrants(&self.app, &self.app.main_agent);
        App.AgentsAppRuntime.deinitChildren(&self.app);
        self.app.pacer.deinit(self.app.alloc);
        self.app.shell.deinit(self.app.alloc);
    }
};

/// Points tx's own files at a temporary `home` for one test, as
/// `src/core/app/app_session_runtime.zig` does, and keeps sound off.
const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn install(alloc: Allocator, home: []const u8) !*TestHome {
        const self = try alloc.create(TestHome);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .map = std.process.Environ.Map.init(alloc) };
        errdefer self.map.deinit();
        try self.map.put("HOME", home);
        try self.map.put("TX_SOUND", "0");
        io_mod.setEnvironMap(&self.map);
        return self;
    }

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};

/// A subagent that keeps its own preferences, as an attached child does.
fn giveTestPreferences(alloc: Allocator, child: *app_agents_runtime.ChildAgent, model: []const u8) !void {
    child.agent.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, model),
        .effort = .auto,
        .fast_mode = false,
    };
}

/// A profile whose hooks are `hooks_text`, every one trusted, and an App on it
/// with a catalog that has `openai/gpt-5-mini` and two subagents: `payer`,
/// which keeps its own preferences on `openai/gpt-5`, and `other`. `init` fills
/// the fixture in place, because the App points into itself.
const HookHeldFixture = struct {
    alloc: Allocator,
    tmp: std.testing.TmpDir,
    home: []u8,
    test_home: *TestHome,
    sink: std.Io.File,
    app: App,
    payer: *app_agents_runtime.ChildAgent,
    other: *app_agents_runtime.ChildAgent,
    /// Main's model before the test, to show a pick never reaches main.
    main_model_before: []u8,

    fn init(self: *HookHeldFixture, alloc: Allocator, hooks_text: []const u8) !void {
        self.alloc = alloc;
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.home = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, ".");
        errdefer alloc.free(self.home);
        self.test_home = try TestHome.install(alloc, self.home);
        errdefer self.test_home.deinit();
        try self.test_home.map.put("PATH", "/usr/bin:/bin");
        try self.writeTrustedHooks(hooks_text);

        self.sink = try std.Io.Dir.openFileAbsolute(std.testing.io, "/dev/null", .{ .mode = .write_only });
        errdefer self.sink.close(io_mod.getIo());
        self.app = App{ .alloc = alloc, .shell = .{ .stdout_file = self.sink } };
        errdefer self.deinitApp();
        const app = &self.app;
        app.rebindAfterInit(&app.main_agent);
        app.workspace_root = try alloc.dupe(u8, self.home);
        var hook_runtime = try hooks_host.Runtime.init(alloc, .{
            .enabled = true,
            .home = self.home,
            .workspace_root = self.home,
        });
        hook_runtime.native.base_env = &self.test_home.map;
        hook_runtime.refresh();
        app.user_hooks = hook_runtime;
        try addTestCatalogModel(app, "openai/gpt-5-mini");

        self.payer = try addTestChildAgent(app, "payer-id");
        self.payer.name = try alloc.dupe(u8, "payer");
        try giveTestPreferences(alloc, self.payer, "openai/gpt-5");
        self.other = try addTestChildAgent(app, "other-id");
        self.other.name = try alloc.dupe(u8, "other");
        self.main_model_before = try alloc.dupe(u8, provider_runtime.modelOf(app, &app.main_agent));
    }

    fn deinit(self: *HookHeldFixture) void {
        self.alloc.free(self.main_model_before);
        self.deinitApp();
        self.sink.close(io_mod.getIo());
        self.test_home.deinit();
        self.alloc.free(self.home);
        self.tmp.cleanup();
    }

    fn deinitApp(self: *HookHeldFixture) void {
        const alloc = self.alloc;
        const app = &self.app;
        for (app.child_agents.items) |child| deinitTestAgentParts(alloc, &child.agent);
        deinitTestAgentParts(alloc, &app.main_agent);
        if (app.workspace_root.len != 0) {
            alloc.free(app.workspace_root);
            app.workspace_root = &.{};
        }
        app.hook_gate.deinit();
        if (app.user_hooks) |*rt| rt.deinit();
        app.instances.agents_menu.deinit(alloc);
        App.AgentsAppRuntime.deinitChildren(app);
        app.auth.deinit(alloc);
        app.provider_selection.deinit();
        app.model_cache.deinit();
        app.input_runtime.deinit(alloc);
        app.pacer.deinit(alloc);
        app.shell.deinit(alloc);
    }

    fn writeTrustedHooks(self: *HookHeldFixture, hooks_text: []const u8) !void {
        const alloc = self.alloc;
        try self.tmp.dir.createDirPath(io_mod.getIo(), ".tx");
        const hooks_path = try profile_paths.rootPath(alloc, self.home, &.{"hooks.json"});
        defer alloc.free(hooks_path);
        try io_mod.writeFileAtomic(alloc, hooks_path, hooks_text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), hooks_path, std.Io.File.Permissions.fromMode(0o600), .{});
        var listed = try hooks_host.folder_trust.review(alloc, .{ .home = self.home, .workspace_root = self.home });
        defer listed.deinit();
        _ = try hooks_host.folder_trust.apply(alloc, self.home, &listed);
    }
};

/// An agent's own prompts and preferences, which the App's deinit leaves to
/// its owner in a test.
fn deinitTestAgentParts(alloc: Allocator, agent: *agents.Agent) void {
    agent.approval_prompt.deinit(alloc);
    agent.question_prompt.deinit(alloc);
    if (agent.session_persistence.session_preferences) |*preferences| preferences.deinit(alloc);
    agent.session_persistence.session_preferences = null;
}

/// Adds `id` to the model catalog with low and high effort, and marks the
/// catalog ready.
fn addTestCatalogModel(app: *App, id_text: []const u8) !void {
    const cache_alloc = std.heap.c_allocator;
    const id = try cache_alloc.dupe(u8, id_text);
    errdefer cache_alloc.free(id);
    const model_type = try cache_alloc.dupe(u8, "language");
    errdefer cache_alloc.free(model_type);
    var efforts: std.ArrayList(types.ReasoningEffort) = .empty;
    errdefer efforts.deinit(cache_alloc);
    try efforts.append(cache_alloc, types.ReasoningEffort.literal("low"));
    try efforts.append(cache_alloc, types.ReasoningEffort.literal("high"));
    try app.model_cache.catalog.append(cache_alloc, .{
        .id = id,
        .model_type = model_type,
        .has_reasoning = true,
        .reasoning_efforts = efforts,
    });
    app.model_cache.state = .ready;
}

test {
    _ = @import("tx_tests.zig");
}
