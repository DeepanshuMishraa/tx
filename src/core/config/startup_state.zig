//! The state a run starts from: its workspace, model, provider,
//! credentials, permission mode, and settings, and the loaders that read
//! them. The terminal app, `fx ask`, `fx acp`, and libfx all start from it,
//! so it imports nothing from the screen.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const agent_steps = @import("agent_steps.zig");
const env_settings = @import("env_settings.zig");
const config_runtime = @import("config_runtime.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const host = @import("../hosts/host.zig");
const oauth_transport = @import("../auth/oauth_transport.zig");
const model_provider = @import("model_provider.zig");
const model_capabilities = @import("model_capabilities.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const themes = @import("../themes/themes.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const update_target = @import("../upgrade/update_target.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;
const PermissionMode = types.PermissionMode;
const default_permission_mode = config_runtime.default_permission_mode;

pub const StartupState = struct {
    workspace_root: []u8 = &.{},
    workspace_access: workspace_access.WorkspaceAccess = .{},
    credential: ?credentials.Credential = null,
    /// Set instead of `credential` when the interactive launch leaves a
    /// Keychain-backed credential to be resolved after the first frame.
    deferred_credential: ?auth_runtime.StartupCredentialRequest = null,
    credential_load_failure: ?credentials.LoadFailure = null,
    /// What the credential read that set `credential` and its statuses was
    /// for. Null when startup read no credential.
    credential_read: ?CredentialRead = null,
    auth_mode: credentials.AuthMode = .local,
    credential_source_preference: ?credentials.Source = null,
    credential_onboarding_skipped: bool = false,
    stored_key_status: credentials.StoredKeyReadStatus = .not_attempted,
    fx_login_status: credentials.FxLoginReadStatus = .not_attempted,
    configured_providers: @import("../config/configured_provider.zig").Registry = .{},
    model_requests_blocked: bool = false,
    provider: model_provider.ProviderId = .gateway,
    selected_model: []u8 = &.{},
    configured_model: []u8 = &.{},
    /// The model a `--provider` flag's provider resolves to from the settings
    /// files and its own default alone, without `--config`, `FX_MODEL` or
    /// `--model`. Owned; null without the flag, or when that provider has no
    /// default and the settings name no model for it. A session keeps a
    /// flagged provider with this model (`session_codec.runChoices`).
    durable_provider_model: ?[]u8 = null,
    /// The provider and model a new session starts with: the provider the
    /// settings files name, else AI Gateway, with its model from the
    /// settings files or its own default. Never a flag, an environment
    /// value or `--config`, which a session keeps only as the run's choices
    /// (`session_codec.runChoices`). A provider with neither, such as a
    /// custom connection with no saved model, gives that provider and no
    /// model (`session_codec.no_model`), never AI Gateway's default.
    seed_provider: model_provider.ProviderId = .gateway,
    seed_model: []u8 = &.{},
    /// The effort, Fast and Ultrafast a new session starts with: the
    /// settings files' alone, never this run's `--config` values, flags or
    /// environment values, which a session keeps only as the run's choices.
    seed_effort: types.ReasoningEffort = .auto,
    seed_fast_mode: bool = false,
    seed_ultrafast_mode: bool = false,
    model_source: config_runtime.ModelSource = .compiled_default,
    permission_mode: PermissionMode = default_permission_mode,
    yolo_acknowledged: bool = false,
    permission_rules: types.PermissionRuleSet = .{},
    agent_step_limit: usize,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    auto_compact_percent: u8 = compactor.default_percent,
    context_limits: config_runtime.context_limits.Values = .{},
    /// Where built-in tools are offered, from the settings files; a host
    /// applies `--tool-placement` over it.
    tool_placement: config_runtime.tool_placement.Overrides = .{},
    context_enabled: bool = true,
    fast_mode: bool = false,
    ultrafast_mode: bool = false,
    configured_ultrafast_mode: bool = false,
    ultrafast_process_override: ?bool = null,
    ultrafast_mode_source: config_runtime.ConfigSource = .compiled_default,
    fast_mode_model_bound: bool = false,
    fast_mode_source: config_runtime.ConfigSource = .compiled_default,
    slash_menu_categories: bool = true,
    collapse_tool_calls: bool = false,
    auto_upgrade: bool = true,
    rex_resume_rule: bool = true,
    update_channel: update_target.Channel = .stable,
    prompt_history_enabled: bool = true,
    prompt_history_store_allowed: bool = true,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},
    effort: types.ReasoningEffort = .auto,
    /// The effort a turn uses instead of a launch `--effort` that the model
    /// does not list: the one the settings chose. Null without a launch
    /// effort that names a level (`AgentTurnSettings.effort_if_unlisted`).
    effort_if_unlisted: ?types.ReasoningEffort = null,
    /// Owned gateway provider slugs in preference order; empty leaves routing
    /// to the gateway.
    provider_order: [][]const u8 = &.{},
    provider_strict: bool = false,
    /// Resolved review-model override for automatic permission review. Owned;
    /// empty keeps the reviewer's compiled default.
    review_model: []u8 = &.{},
    first_call_tool_choice: types.ToolChoice = .auto,
    statusline_context: bool = false,
    statusline_session: bool = false,
    statusline_workspace: bool = false,
    session_title_generation: bool = true,
    /// Resolved `cache_warming` preference.
    cache_warming: bool = true,
    /// Resolved `rex_session_rename` preference.
    rex_session_rename: bool = true,
    /// Resolved `message_background` preference.
    message_background: bool = false,
    notification_turn_end: ?bool = null,
    /// `experimental.workspace_capture`: capture the repository at each
    /// turn's start and end.
    workspace_capture: bool = false,
    /// `experimental.sandbox_execution`: run the shell commands that the
    /// sandbox config places in a sandbox.
    sandbox_execution: bool = false,
    /// `experimental.monitor`: offer the monitor tool.
    monitor: bool = false,
    /// Resolved `sandbox_team` slug from the profile; empty when unset or rejected.
    sandbox_team: []u8 = &.{},
    /// Resolved `sandbox_project` name from the profile; empty when unset or rejected.
    sandbox_project: []u8 = &.{},
    notification_attention_required: ?bool = null,
    notification_max: bool = false,
    experimental_hooks: bool = false,
    theme_monitor_enabled: bool = false,
    theme: ?[]const u8 = null,
    /// `shortcuts` from the profile, read by the same settings load as the rest.
    /// Heap-allocated only when the profile defines shortcuts so `StartupState`
    /// stays ~1 KiB instead of embedding a 38 KiB map. Owned by `StartupState`
    /// and freed in `deinit`.
    personal_shortcuts: ?*shortcut_rules.Map = null,
    theme_source: themes.Source = .{},
    /// Why fx shows its own colors in place of the configured theme, for the
    /// first frame's notices. Null when the theme shows.
    theme_notice: ?[]u8 = null,

    pub fn deinit(self: *StartupState, alloc: Allocator) void {
        self.theme_source.deinit(alloc);
        self.workspace_access.deinit(alloc);
        self.configured_providers.deinit(alloc);
        if (self.workspace_root.len > 0) alloc.free(self.workspace_root);
        if (self.credential) |*credential| credential.deinit(alloc);
        if (self.selected_model.len > 0) alloc.free(self.selected_model);
        if (self.configured_model.len > 0) alloc.free(self.configured_model);
        if (self.durable_provider_model) |model| alloc.free(model);
        if (self.seed_model.len > 0) alloc.free(self.seed_model);
        if (self.review_model.len > 0) alloc.free(self.review_model);
        if (self.sandbox_team.len > 0) alloc.free(self.sandbox_team);
        if (self.sandbox_project.len > 0) alloc.free(self.sandbox_project);
        if (self.provider_order.len > 0) {
            for (self.provider_order) |slug| alloc.free(@constCast(slug));
            alloc.free(self.provider_order);
        }
        self.permission_rules.deinit(alloc);
        if (self.config_diagnostics.len > 0) {
            for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.config_diagnostics);
        }
        if (self.theme) |value| alloc.free(value);
        if (self.theme_notice) |text| alloc.free(text);
        if (self.personal_shortcuts) |map| alloc.destroy(map);
        self.* = .{ .agent_step_limit = self.agent_step_limit };
    }

    pub fn takeWorkspaceRoot(self: *StartupState) []u8 {
        const value = self.workspace_root;
        self.workspace_root = &.{};
        return value;
    }

    pub fn takeWorkspaceAccess(self: *StartupState) workspace_access.WorkspaceAccess {
        const value = self.workspace_access;
        self.workspace_access = .{};
        return value;
    }

    pub fn apiKey(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.token;
    }

    pub fn modelCatalogAccess(self: *const StartupState) credentials.CatalogAccess {
        if (self.auth_mode == .host_managed) return .host_managed;
        const access = credentials.catalogAccessAt(self.credential, io_mod.milliTimestamp());
        return if (self.credential_source_preference == null)
            access
        else
            access.withExplicitAuthority();
    }

    pub fn gatewayTeam(self: *const StartupState) ?[]const u8 {
        const credential = self.credential orelse return null;
        if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        return credential.gatewayTeam();
    }

    /// Moves the credential out. Startup's read no longer holds it, so
    /// `takeCredentialRead` gives nothing after this.
    pub fn takeCredential(self: *StartupState) ?credentials.Credential {
        const value = self.credential;
        self.credential = null;
        self.credential_read = null;
        return value;
    }

    /// Moves out what startup's credential read found when that read is the
    /// one the caller would make: `provider`'s credential with `preferred`,
    /// in `mode`, compared as `credentials.resolveForProvider` reads
    /// `preferred` (`credentials.effectivePreferred`). Each Keychain read starts a helper process, so the caller
    /// takes this result instead of reading the store again. Null when startup
    /// made another read or none, or when its credential has since reached
    /// its refresh deadline, so the caller's own read refreshes it.
    pub fn takeCredentialRead(
        self: *StartupState,
        provider: model_provider.ProviderId,
        preferred: ?credentials.Source,
        mode: CredentialLoadMode,
    ) ?credentials.Resolution {
        const read = self.credential_read orelse return null;
        const effective = credentials.effectivePreferred(provider, preferred);
        if (!read.provider.same_authority(provider) or !std.meta.eql(read.preferred, effective) or read.mode != mode) return null;
        if (self.credential) |credential| {
            if (credential.needsRefreshAt(io_mod.milliTimestamp())) return null;
        }
        self.credential_read = null;
        return .{
            .credential = self.takeCredential(),
            .stored_key_status = self.stored_key_status,
            .fx_login_status = self.fx_login_status,
            .failure = self.credential_load_failure,
        };
    }

    pub fn takeSelectedModel(self: *StartupState) []u8 {
        const value = self.selected_model;
        self.selected_model = &.{};
        return value;
    }

    /// Applies an interactive launch `--model` override. Like FX_MODEL, it
    /// marks a process override and drops compiled-default fast mode; an
    /// explicit --fast restores fast separately in applyLaunchTurnOverrides.
    pub fn applyLaunchModelOverride(self: *StartupState, alloc: Allocator, model: []const u8) !void {
        const owned = try alloc.dupe(u8, model);
        if (self.selected_model.len > 0) alloc.free(self.selected_model);
        self.selected_model = owned;
        self.model_source = .process_override;
        if (self.fast_mode_source == .compiled_default) {
            self.fast_mode = false;
            self.fast_mode_model_bound = false;
        }
    }

    /// Applies per-launch turn overrides after session preferences are
    /// configured, so they shape runtime state without rewriting persistence.
    pub fn applyLaunchTurnOverrides(self: *StartupState, effort: ?types.ReasoningEffort, fast: ?bool, ultrafast: ?bool) void {
        if (effort) |value| {
            // The first turn checks it against the model's levels, also when
            // it equals the saved effort, since the person named it.
            self.effort_if_unlisted = model_capabilities.launchEffortMark(value, self.effort);
            self.effort = value;
        }
        if (fast) |value| {
            self.fast_mode = value;
            // An explicit --fast is bound to the launch model selection so the
            // footer indicator reflects it; --no-fast clears the binding.
            self.fast_mode_model_bound = value;
        }
        if (ultrafast) |value| {
            self.ultrafast_process_override = value;
            self.ultrafast_mode = value;
        }
        if (self.ultrafast_mode) self.fast_mode = false;
    }

    /// Applies per-launch `--provider-order`/`--provider-strict` flags. Like
    /// the turn overrides, flags shape this launch only and never rewrite
    /// stored settings.
    pub fn applyLaunchProviderRouting(self: *StartupState, alloc: Allocator, order: ?[]const []const u8, strict: ?bool) !void {
        if (order) |slugs| {
            const owned = try alloc.alloc([]const u8, slugs.len);
            var filled: usize = 0;
            errdefer {
                for (owned[0..filled]) |slug| alloc.free(@constCast(slug));
                alloc.free(owned);
            }
            for (slugs, 0..) |slug, index| {
                owned[index] = try alloc.dupe(u8, slug);
                filled += 1;
            }
            if (self.provider_order.len > 0) {
                for (self.provider_order) |slug| alloc.free(@constCast(slug));
                alloc.free(self.provider_order);
            }
            self.provider_order = owned;
        }
        if (strict) |value| self.provider_strict = value;
    }

    pub fn takePermissionRules(self: *StartupState) types.PermissionRuleSet {
        const value = self.permission_rules;
        self.permission_rules = .{};
        return value;
    }

    /// Moves the held custom-theme source (and any mod pin) out.
    pub fn takeThemeSource(self: *StartupState) themes.Source {
        const value = self.theme_source;
        self.theme_source = .{};
        return value;
    }
};

/// Where `fx status` found the selected model.
pub const ModelOrigin = enum {
    env,
    settings,
    default,

    pub fn label(self: ModelOrigin) []const u8 {
        return switch (self) {
            .env => "FX_MODEL",
            .settings => "settings",
            .default => "default",
        };
    }

    pub fn of(settings: *const config_runtime.Settings, provider: model_provider.ProviderId, env_model: ?[]const u8) ModelOrigin {
        if (env_model != null) return .env;
        return if (settings.models.get(provider) != null) .settings else .default;
    }
};

pub const StartupStatus = struct {
    workspace_root: []u8,
    provider_endpoint: ?[]u8 = null,
    provider: model_provider.ProviderId = .gateway,
    selected_model: []const u8,
    owned_selected_model: ?[]u8 = null,
    model_origin: ModelOrigin = .default,
    /// The reasoning effort a new session starts with, as `StartupState` resolves it.
    effort: types.ReasoningEffort = .auto,
    ultrafast_mode: bool = false,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: PermissionMode,
    agent_step_limit: usize,
    update_channel: update_target.Channel = .stable,
    config_diagnostics: []config_runtime.ConfigDiagnostic = &.{},
    /// Resolved `experimental.hooks`; `fx status` and `fx doctor` report the hooks state with it.
    experimental_hooks: bool = false,

    pub fn deinit(self: *StartupStatus, alloc: Allocator) void {
        alloc.free(self.workspace_root);
        if (self.provider_endpoint) |endpoint| alloc.free(endpoint);
        if (self.owned_selected_model) |model| alloc.free(model);
        self.auth.deinit(alloc);
        if (self.config_diagnostics.len > 0) {
            for (self.config_diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.config_diagnostics);
        }
        self.* = undefined;
    }
};

const StartupStatusModel = struct {
    value: []const u8,
    owned: ?[]u8 = null,
};

pub fn loadStartupState(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !StartupState {
    return loadStartupStateWithAuthMode(
        alloc,
        transport,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
    );
}

pub fn loadStartupStateWithAuthMode(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupState {
    return loadStartupStateForRun(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, null, null);
}

/// `provider_override` is the run's `--provider`; it wins over FX_PROVIDER and
/// settings and binds configured provider names like the launch flag does.
/// `model_override` is the run's `--model`. It stands in for a provider without
/// a saved model; callers still apply it over the selected or resumed model.
pub fn loadStartupStateForRun(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    return loadStartupStateForRunWithOverrides(alloc, transport, secret_store, default_model, default_agent_step_limit, auth_mode, provider_override, model_override, &.{});
}

/// `loadStartupStateForRun` with one run's `--config` values applied as the top
/// settings layer (`fx ask --config key=value`).
pub fn loadStartupStateForRunWithOverrides(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    settings_overrides: []const config_runtime.SettingOverride,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainRead(alloc, transport, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .refresh_if_needed, provider_override, model_override, .blocking, settings_overrides);
}

pub fn loadStartupStateWithoutCredentials(alloc: Allocator, default_model: []const u8, default_agent_step_limit: usize) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, host.unavailable_secret_store, workspace_root, default_model, default_agent_step_limit, .local, null, null, null, null);
}

pub fn loadEmbeddedStartupState(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    model_override: ?[]const u8,
) !StartupState {
    const owned_workspace_root = try io_mod.realpathAlloc(alloc, workspace_root);
    return loadStartupStateFromOwnedWorkspace(
        alloc,
        oauth_transport.unavailable_provider,
        host.unavailable_secret_store,
        owned_workspace_root,
        default_model,
        default_agent_step_limit,
        .local,
        home_dir,
        null,
        null,
        model_override,
    );
}

pub fn loadLibfxStartupState(
    alloc: Allocator,
    workspace_root: []const u8,
    model: []const u8,
    default_agent_step_limit: usize,
) Allocator.Error!StartupState {
    const owned_workspace = try alloc.dupe(u8, workspace_root);
    errdefer alloc.free(owned_workspace);
    const selected_model = try alloc.dupe(u8, model);
    errdefer alloc.free(selected_model);
    const configured_model = try alloc.dupe(u8, model);
    return .{
        .workspace_root = owned_workspace,
        .selected_model = selected_model,
        .configured_model = configured_model,
        .permission_mode = .auto,
        .agent_step_limit = default_agent_step_limit,
        .context_enabled = false,
        .auto_upgrade = false,
        .rex_resume_rule = false,
        .prompt_history_enabled = false,
        .prompt_history_store_allowed = false,
    };
}

pub fn loadCatalogStartupStateWithAuthMode(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateFromOwnedWorkspace(alloc, oauth_transport.unavailable_provider, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .stored, provider_override, model_override);
}

/// The interactive launch counterpart of `loadCatalogStartupStateWithAuthMode`:
/// a credential that would be read from the macOS Keychain is left in
/// `deferred_credential` so the caller can resolve it after the first frame.
pub fn loadInteractiveStartupState(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    return loadStartupStateWithKeychainRead(alloc, oauth_transport.unavailable_provider, secret_store, workspace_root, default_model, default_agent_step_limit, auth_mode, null, .stored, provider_override, model_override, .deferred, &.{});
}

pub fn loadStartupStatus(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
) !StartupStatus {
    return loadStartupStatusWithAuthMode(
        alloc,
        secret_store,
        default_model,
        default_agent_step_limit,
        .local,
    );
}

pub fn loadStartupStatusWithAuthMode(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
) !StartupStatus {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    errdefer alloc.free(workspace_root);
    debug_trace.configureFromEnv(alloc, workspace_root);

    var detailed = try config_runtime.loadMergedSettingsDetailed(alloc, workspace_root);
    defer detailed.deinit(alloc);
    const settings = &detailed.settings;

    const run_model = config_runtime.modelEnvOverride();
    const configured_selection = try config_runtime.selectProviderModel(default_model, settings, null, run_model);
    const selected_model = try loadStartupStatusModel(alloc, configured_selection.model, null);
    errdefer if (selected_model.owned) |model| alloc.free(model);

    var auth_status = if (auth_mode == .host_managed)
        auth_runtime.StatusSnapshot{
            .active_source = .host_managed,
            .gateway_connected = true,
            .chatgpt_connected = true,
            .grok_connected = true,
            .google_connected = true,
        }
    else
        try auth_runtime.loadStatusSnapshotForProvider(
            alloc,
            secret_store,
            configured_selection.provider,
            settings.credential_source,
        );
    errdefer auth_status.deinit(alloc);

    const definitions: @import("../config/configured_provider.zig").Registry = settings.providers orelse .{};
    const result = StartupStatus{
        .workspace_root = workspace_root,
        .provider_endpoint = if (definitions.get(configured_selection.provider.label())) |definition| try alloc.dupe(u8, definition.base_url) else null,
        .provider = configured_selection.provider,
        .selected_model = selected_model.value,
        .owned_selected_model = selected_model.owned,
        .model_origin = ModelOrigin.of(settings, configured_selection.provider, run_model),
        .effort = settings.effort orelse .auto,
        .ultrafast_mode = detailed.ultrafast_mode_env_override orelse (settings.ultrafast_mode orelse false),
        .auth = auth_status,
        .permission_mode = loadPermissionMode(settings.permission_mode),
        .agent_step_limit = loadAgentStepLimit(default_agent_step_limit, settings.max_agent_steps),
        .update_channel = settings.update_channel orelse .stable,
        .config_diagnostics = detailed.diagnostics,
        .experimental_hooks = settings.experimental_hooks orelse false,
    };
    auth_status.owned_team = null;
    detailed.diagnostics = &.{};
    return result;
}

pub fn applyWorkspaceLaunch(
    self: *StartupState,
    alloc: Allocator,
    command_line_directories: []const []const u8,
    saved_suppressed: bool,
) !void {
    try self.workspace_access.applyLaunch(
        alloc,
        self.workspace_root,
        command_line_directories,
        saved_suppressed,
    );
}

const CredentialLoadMode = credentials.LoadMode;

/// The inputs of one `credentials.resolveForProvider` call, with `preferred`
/// as that call acts on it (`credentials.effectivePreferred`).
const CredentialRead = struct {
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    mode: CredentialLoadMode,
};

/// Whether a launch credential stored in the macOS Keychain is read during
/// startup or left in `StartupState.deferred_credential` for the caller.
const KeychainRead = enum { blocking, deferred };

/// Reading the Keychain spawns a helper process that dominates launch time,
/// so only lookups that can reach it are worth resolving after the first
/// frame. An environment credential wins precedence without touching the
/// Keychain, and other providers read profile files.
fn keychainReadDeferrable(
    is_macos: bool,
    keychain_disabled: bool,
    provider: model_provider.ProviderId,
    preferred: ?credentials.Source,
    env_credential_present: bool,
) bool {
    if (!is_macos or keychain_disabled or provider != .gateway) return false;
    const source = preferred orelse return !env_credential_present;
    return switch (source) {
        .fx_login, .stored_key => true,
        .vercel_oidc_token, .ai_gateway_api_key, .chatgpt_subscription, .grok_subscription, .gemini_api_key, .google_subscription, .host_managed, .configured => false,
    };
}

fn envCredentialPresent(secret_store: host.SecretStore) bool {
    return credentials.sourcePresence(secret_store, .vercel_oidc_token) == .present or
        credentials.sourcePresence(secret_store, .ai_gateway_api_key) == .present;
}

fn loadStartupStateFromOwnedWorkspace(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    owned_workspace_root: []u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    credential_mode: ?CredentialLoadMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
) !StartupState {
    return loadStartupStateWithKeychainRead(alloc, transport, secret_store, owned_workspace_root, default_model, default_agent_step_limit, auth_mode, profile_home, credential_mode, provider_override, model_override, .blocking, &.{});
}

fn loadStartupStateWithKeychainRead(
    alloc: Allocator,
    transport: oauth_transport.Provider,
    secret_store: host.SecretStore,
    owned_workspace_root: []u8,
    default_model: []const u8,
    default_agent_step_limit: usize,
    auth_mode: credentials.AuthMode,
    profile_home: ?[]const u8,
    credential_mode: ?CredentialLoadMode,
    provider_override: ?model_provider.ProviderId,
    model_override: ?[]const u8,
    keychain_read: KeychainRead,
    settings_overrides: []const config_runtime.SettingOverride,
) !StartupState {
    var state = StartupState{
        .agent_step_limit = default_agent_step_limit,
        .auth_mode = auth_mode,
    };
    errdefer state.deinit(alloc);

    state.workspace_root = owned_workspace_root;
    debug_trace.configureFromEnv(alloc, state.workspace_root);
    var detailed = if (profile_home) |home_dir|
        try config_runtime.loadMergedSettingsDetailedFromHome(alloc, home_dir, state.workspace_root)
    else
        try config_runtime.loadMergedSettingsDetailed(alloc, state.workspace_root);
    defer detailed.deinit(alloc);
    // Read before this run's --config values join the settings: they apply
    // to the run alone. A provider that only --config defines has no such
    // model.
    state.durable_provider_model = if (provider_override) |override| durable: {
        const bound = override.bind(detailed.settings.providers orelse .{}) catch break :durable null;
        const selection = config_runtime.selectProviderModel(default_model, &detailed.settings, bound, null) catch break :durable null;
        break :durable try alloc.dupe(u8, selection.model);
    } else null;
    // A provider the settings name with no model, which fx has none of its
    // own for, starts a new session with that provider and no model
    // (`session_codec.no_model`): never with this run's FX_MODEL, and never
    // on another provider (R4.7).
    const seed_provider = detailed.profile_provider orelse .gateway;
    const seed = config_runtime.selectProviderModel(default_model, &detailed.settings, seed_provider, null) catch
        model_provider.ProviderSelection{ .provider = seed_provider, .model = "" };
    state.seed_provider = seed.provider;
    state.seed_model = try alloc.dupe(u8, seed.model);
    const seed_speeds: SeedSpeeds = .{
        .effort = detailed.settings.effort orelse .auto,
        .fast_mode = detailed.settings.fast_mode,
        .fast_mode_source = detailed.sources.fast_mode,
        .fast_mode_model_bound = detailed.settings.fast_mode_model_bound,
        .fast_mode_model_bound_source = detailed.sources.fast_mode_model_bound,
        .ultrafast_mode = detailed.settings.ultrafast_mode orelse false,
    };
    try config_runtime.applySettingOverrides(alloc, &detailed.settings, settings_overrides);
    const settings = &detailed.settings;
    // A malformed process override must never silently fall through to a
    // potentially paid profile preference, or to sending past the providers
    // the person allowed, regardless of credential mode.
    for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.refusedEnvOverride()) |override| return override.startupError();
    }
    // A rejected local profile cannot safely identify the destination of model data.
    if (auth_mode == .local) for (detailed.diagnostics) |diagnostic| {
        if (diagnostic.layer != .user) continue;
        switch (diagnostic.cause) {
            .durable_path_unsafe => {
                if (credential_mode != .stored) return error.InvalidProfileConfiguration;
                state.model_requests_blocked = true;
            },
            .malformed_settings,
            .settings_too_large,
            .invalid_model_id,
            => return error.InvalidProfileConfiguration,
            else => {},
        }
    };

    state.workspace_access = try workspace_access.WorkspaceAccess.init(
        alloc,
        state.workspace_root,
        detailed.additional_directory_sources orelse &.{},
        &.{},
        false,
    );
    // Skill authority checks run across discovery, refresh, and the skill tool,
    // so the profile setting is installed process-wide like the env var.
    try skill_runtime.setConfiguredSymlinkAuthorities(settings.skill_symlink_authorities orelse &.{});

    // A launch --provider override must bind configured provider names against
    // the registry just like the settings and FX_PROVIDER paths do.
    const bound_override = if (provider_override) |override|
        try override.bind(settings.providers orelse .{})
    else
        null;
    const run_model = model_override orelse config_runtime.modelEnvOverride();
    const configured_selection = try config_runtime.selectProviderModel(default_model, settings, bound_override, run_model);
    state.provider = configured_selection.provider;
    state.configured_providers = settings.providers orelse .{};
    settings.providers = null;
    state.configured_model = try alloc.dupe(u8, configured_selection.model);
    state.model_source = if (bound_override) |override|
        detailed.sources.models.get(model_provider.NameKey.fromProvider(override))
    else
        detailed.model_source orelse .compiled_default;
    state.selected_model = try loadInitialModel(alloc, configured_selection.model, null);
    if (hasProcessModelOverride()) state.model_source = .process_override;
    state.config_diagnostics = detailed.diagnostics;
    detailed.diagnostics = &.{};
    state.prompt_history_store_allowed = detailed.prompt_history_store_allowed;
    state.credential_source_preference = settings.credential_source;
    if (auth_mode == .local and !state.model_requests_blocked) {
        if (credential_mode) |mode| defer_or_resolve: {
            if (keychain_read == .deferred and mode == .stored and keychainReadDeferrable(
                builtin.target.os.tag == .macos,
                secret_store.isDisabled(),
                state.provider,
                settings.credential_source,
                envCredentialPresent(secret_store),
            )) {
                state.deferred_credential = .{
                    .provider = state.provider,
                    .preferred = settings.credential_source,
                };
                break :defer_or_resolve;
            }
            const resolution = try credentials.resolveForProvider(
                alloc,
                transport,
                secret_store,
                mode,
                state.provider,
                settings.credential_source,
            );
            state.credential = resolution.credential;
            state.credential_load_failure = resolution.failure;
            state.stored_key_status = resolution.stored_key_status;
            state.fx_login_status = resolution.fx_login_status;
            state.credential_read = .{
                .provider = state.provider,
                .preferred = credentials.effectivePreferred(state.provider, settings.credential_source),
                .mode = mode,
            };
        }
    }
    try resolveSettings(alloc, &state, &detailed);
    state.seed_effort = seed_speeds.effort;
    state.seed_fast_mode = resolveStartupFastMode(state.model_source, seed_speeds.fast_mode, seed_speeds.fast_mode_source, seed_speeds.fast_mode_model_bound, seed_speeds.fast_mode_model_bound_source).enabled;
    state.seed_ultrafast_mode = seed_speeds.ultrafast_mode;

    return state;
}

/// Turns merged settings into the values a run uses, defaults and `FX_*`
/// overrides included. The session and `fx config get` both read settings
/// through it, so the two can't disagree. Call it with `state.agent_step_limit`
/// holding the default and `state.model_source` already set.
/// The settings files' effort and speeds, read before a run's `--config`
/// values join them (`StartupState.seed_effort`).
const SeedSpeeds = struct {
    effort: types.ReasoningEffort,
    fast_mode: ?bool,
    fast_mode_source: config_runtime.ConfigSource,
    fast_mode_model_bound: ?bool,
    fast_mode_model_bound_source: config_runtime.ConfigSource,
    ultrafast_mode: bool,
};

pub fn resolveSettings(alloc: Allocator, state: *StartupState, detailed: *const config_runtime.DetailedSettings) !void {
    const settings = &detailed.settings;
    state.prompt_history_enabled = settings.prompt_history_enabled orelse true;
    state.permission_mode = loadPermissionMode(settings.permission_mode);
    state.yolo_acknowledged = settings.yolo_acknowledged orelse false;
    state.permission_rules = try types.dupePermissionRuleSet(alloc, settings.permission_rules);
    state.agent_step_limit = loadAgentStepLimit(state.agent_step_limit, settings.max_agent_steps);
    state.max_tool_result_bytes = tool_result_limits.resolveMaxToolResultBytes(settings.max_tool_result_bytes, tool_result_limits.default_max_tool_result_bytes);
    state.auto_compact_percent = compactor.resolvePercent(settings.auto_compact_percent, io_mod.getenv("FX_AUTO_COMPACT_PERCENT"));
    state.context_limits = config_runtime.resolveContextLimits(settings, &.{});
    state.tool_placement = settings.tool_placement;
    state.context_enabled = settings.context orelse true;
    const fast_mode = resolveStartupFastMode(
        state.model_source,
        settings.fast_mode,
        detailed.sources.fast_mode,
        settings.fast_mode_model_bound,
        detailed.sources.fast_mode_model_bound,
    );
    state.fast_mode = fast_mode.enabled;
    state.fast_mode_model_bound = fast_mode.model_bound;
    state.fast_mode_source = detailed.sources.fast_mode;
    state.configured_ultrafast_mode = settings.ultrafast_mode orelse false;
    state.ultrafast_process_override = detailed.ultrafast_mode_env_override;
    state.ultrafast_mode = state.ultrafast_process_override orelse state.configured_ultrafast_mode;
    state.ultrafast_mode_source = detailed.sources.ultrafast_mode;
    state.slash_menu_categories = settings.slash_menu_categories orelse true;
    state.collapse_tool_calls = settings.collapse_tool_calls orelse false;
    state.auto_upgrade = settings.auto_upgrade orelse true;
    state.rex_resume_rule = settings.rex_resume_rule orelse true;
    state.update_channel = settings.update_channel orelse .stable;
    state.theme = if (settings.theme) |value| try alloc.dupe(u8, value) else null;
    state.effort = settings.effort orelse .auto;
    state.review_model = try alloc.dupe(u8, settings.review_model orelse "");
    state.first_call_tool_choice = settings.first_call_tool_choice orelse .auto;
    state.provider_strict = settings.provider_strict orelse false;
    if (settings.provider_order) |order| {
        const owned_order = try alloc.alloc([]const u8, order.len);
        var filled: usize = 0;
        errdefer {
            for (owned_order[0..filled]) |slug| alloc.free(@constCast(slug));
            alloc.free(owned_order);
        }
        for (order, 0..) |slug, index| {
            owned_order[index] = try alloc.dupe(u8, slug);
            filled += 1;
        }
        state.provider_order = owned_order;
    }
    state.statusline_context = settings.statusline_context orelse false;
    state.statusline_session = settings.statusline_session orelse false;
    state.statusline_workspace = settings.statusline_workspace orelse false;
    state.session_title_generation = settings.session_titles orelse true;
    state.cache_warming = settings.cache_warming orelse true;
    state.rex_session_rename = settings.rex_session_rename orelse true;
    state.message_background = settings.message_background orelse false;
    if (state.personal_shortcuts) |old| {
        alloc.destroy(old);
        state.personal_shortcuts = null;
    }
    if (settings.shortcuts) |map| {
        const owned = try alloc.create(shortcut_rules.Map);
        owned.* = map.*;
        state.personal_shortcuts = owned;
    }
    const sound_override = soundEnvOverride();
    const sound_on_override: ?bool = if (sound_override) |level| level != .off else null;
    const max_override: ?bool = if (sound_override) |level| level == .max else null;
    state.notification_turn_end = sound_on_override orelse settings.notification_turn_end;
    state.workspace_capture = settings.experimental_workspace_capture orelse false;
    state.sandbox_execution = settings.experimental_sandbox_execution orelse false;
    state.monitor = settings.experimental_monitor orelse false;
    state.sandbox_team = try alloc.dupe(u8, settings.sandbox_team orelse "");
    state.sandbox_project = try alloc.dupe(u8, settings.sandbox_project orelse "");
    state.notification_attention_required = sound_on_override orelse settings.notification_attention_required;
    state.notification_max = max_override orelse settings.notification_max orelse false;
    state.experimental_hooks = settings.experimental_hooks orelse false;
}

/// `FX_THEME`, which beats the `theme` setting. An empty value counts as unset.
pub fn themeEnvOverride() ?[]const u8 {
    const value = io_mod.getenv("FX_THEME") orelse return null;
    return if (value.len > 0) value else null;
}

const StartupFastMode = struct {
    enabled: bool,
    model_bound: bool,
};

fn resolveStartupFastMode(
    model_source: config_runtime.ModelSource,
    configured_fast_mode: ?bool,
    fast_mode_source: config_runtime.ConfigSource,
    model_bound: ?bool,
    binding_source: config_runtime.ConfigSource,
) StartupFastMode {
    if (configured_fast_mode) |enabled| {
        return .{
            .enabled = enabled,
            .model_bound = enabled and
                model_bound == true and
                model_source == fast_mode_source and
                fast_mode_source == binding_source,
        };
    }
    return .{ .enabled = false, .model_bound = false };
}

const loadPermissionMode = config_runtime.resolvePermissionMode;

/// The permission mode startup would load now, including `FX_PERMISSION_MODE`.
/// Long-running hosts read it when a session starts, so a mode saved by
/// another fx process since startup applies. `home_dir` defaults to `HOME`.
pub fn loadSavedPermissionMode(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !PermissionMode {
    var paths = if (home_dir) |home|
        try config_runtime.discoverPathsFromHome(alloc, home, workspace_root)
    else
        try config_runtime.discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);
    var settings = try config_runtime.loadStartupStatusSettingsFromPaths(alloc, paths);
    defer settings.deinit(alloc);
    return loadPermissionMode(settings.permission_mode);
}

fn loadAgentStepLimit(fallback: usize, configured: ?usize) usize {
    return agent_steps.resolveMaxAgentStepsWithOverride(
        configured,
        fallback,
        io_mod.getenv("FX_MAX_AGENT_STEPS"),
    );
}

fn initialModelId(default_model: []const u8, configured: ?[]const u8) []const u8 {
    return config_runtime.modelEnvOverride() orelse configured orelse default_model;
}

fn loadInitialModel(alloc: Allocator, default_model: []const u8, configured: ?[]const u8) ![]u8 {
    return alloc.dupe(u8, initialModelId(default_model, configured));
}

fn hasProcessModelOverride() bool {
    return config_runtime.modelEnvOverride() != null;
}

fn loadStartupStatusModel(alloc: Allocator, default_model: []const u8, configured: ?[]const u8) !StartupStatusModel {
    const owned = try alloc.dupe(u8, initialModelId(default_model, configured));
    return .{ .value = owned, .owned = owned };
}

pub fn credentialOnboardingDisabled() bool {
    return env_settings.testSwitchOn(io_mod.getenv("FX_TEST_SKIP_ONBOARDING"));
}

fn soundEnvOverride() ?env_settings.SoundPreset {
    return env_settings.soundPreset(io_mod.getenv("FX_SOUND") orelse return null);
}

const TestEnv = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn deinit(self: *TestEnv) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};
