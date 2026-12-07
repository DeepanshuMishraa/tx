const std = @import("std");
const build_options = @import("build_options");
const command_auth = if (build_options.libfx) struct {} else @import("../auth/command_auth.zig");
const mods = if (build_options.libfx) struct {} else @import("../mods/mods.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const experiments = @import("experiments.zig");
const io_mod = @import("../shared/io.zig");
const host_target = @import("../hosts/target.zig");
const net_proxy = if (build_options.libfx) struct {} else @import("../shared/net_proxy.zig");
const gateway_base_url = @import("../shared/gateway_base_url.zig");
const provider_order = @import("../shared/provider_order.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");
const compactor = @import("../compactor/compactor.zig");
const types = @import("../shared/types.zig");
const workspace_access = @import("../workspace/workspace_access.zig");
const settings_store = @import("settings_store.zig");
const settings_keys = @import("settings_keys.zig");
const project_config = @import("../mcp/project_config.zig");
const model_provider = @import("model_provider.zig");
const google_gemini_models = @import("../../gateway/google_gemini_models.zig");
const model_preferences = @import("model_preferences.zig");
const configured_provider = @import("configured_provider.zig");
const update_target = @import("../upgrade/update_target.zig");
pub const context_limits = @import("context_limits.zig");
pub const tool_placement = @import("tool_placement.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const builtin_commands = @import("../../builtins/commands.zig");

const Allocator = std.mem.Allocator;
const max_settings_bytes: usize = 64 * 1024;
pub const default_permission_mode: types.PermissionMode = .auto;

pub const Paths = struct {
    home_dir: ?[]u8 = null,
    user_settings: ?[]u8 = null,
    workspace_settings: []u8,
    home_fx_dir: ?[]u8 = null,
    sessions_dir: ?[]u8 = null,
    workspace_root: []u8,

    pub fn deinit(self: *Paths, alloc: Allocator) void {
        if (self.home_dir) |path| alloc.free(path);
        if (self.user_settings) |path| alloc.free(path);
        alloc.free(self.workspace_settings);
        if (self.home_fx_dir) |path| alloc.free(path);
        if (self.sessions_dir) |path| alloc.free(path);
        alloc.free(self.workspace_root);
        self.* = undefined;
    }
};

pub const Settings = struct {
    providers: ?configured_provider.Registry = null,
    models: model_preferences.Preferences = .{},
    provider: ?model_provider.ProviderId = null,
    permission_mode: ?types.PermissionMode = null,
    credential_source: ?types.CredentialSource = null,
    yolo_acknowledged: ?bool = null,
    max_agent_steps: ?usize = null,
    max_tool_result_bytes: ?usize = null,
    /// Share of usable input, 10 to 80 percent, at which automatic
    /// compaction starts. Profile-only.
    auto_compact_percent: ?u8 = null,
    context_limits: context_limits.Overrides = .{},
    /// Where built-in tools are offered, by tool. Profile-only.
    tool_placement: tool_placement.Overrides = .{},
    /// Personal key shortcuts, heap-owned and freed in deinit. Profile-only;
    /// null when the profile sets none, so an unset profile costs one pointer.
    shortcuts: ?*shortcut_rules.Map = null,
    /// The `shortcuts` entry that failed to parse, such as `shortcuts.ctrl+2.model`,
    /// owned. The rest of the profile still loads; the detailed loader reports it.
    shortcut_problem: ?[]u8 = null,
    first_call_tool_choice: ?types.ToolChoice = null,
    context: ?bool = null,
    fast_mode: ?bool = null,
    ultrafast_mode: ?bool = null,
    fast_mode_model_bound: ?bool = null,
    /// Owned gateway provider slugs in preference order; null leaves routing
    /// to the gateway. Freed in deinit.
    provider_order: ?[][]const u8 = null,
    provider_strict: ?bool = null,
    slash_menu_categories: ?bool = null,
    collapse_tool_calls: ?bool = null,
    auto_upgrade: ?bool = null,
    /// Whether fx adds its resume command to Rex. Profile-only.
    rex_resume_rule: ?bool = null,
    update_channel: ?update_target.Channel = null,
    theme: ?[]const u8 = null,
    prompt_history_enabled: ?bool = null,
    experimental_hooks: ?bool = null,
    effort: ?types.ReasoningEffort = null,
    /// Optional review-model override for automatic permission review. Owned by
    /// this Settings; freed in deinit. Null keeps the provider's default.
    review_model: ?[]const u8 = null,
    /// Vercel team slug the remote runner copies a repository into, owned. Null
    /// leaves the team to the Vercel CLI. Profile-only.
    sandbox_team: ?[]const u8 = null,
    /// Vercel project name the remote runner copies a repository into, owned.
    /// Null uses `fx-sandbox`. Profile-only.
    sandbox_project: ?[]const u8 = null,
    statusline_context: ?bool = null,
    statusline_session: ?bool = null,
    statusline_workspace: ?bool = null,
    session_titles: ?bool = null,
    /// Ping a waiting Claude conversation's prompt cache so it stays alive.
    cache_warming: ?bool = null,
    /// Name the Rex session after the chat's title. Profile-only.
    rex_session_rename: ?bool = null,
    /// Fill the background behind sent messages. Profile-only.
    message_background: ?bool = null,
    notification_turn_end: ?bool = null,
    notification_attention_required: ?bool = null,
    notification_max: ?bool = null,
    /// `experimental.workspace_capture`, profile-only.
    experimental_workspace_capture: ?bool = null,
    /// `experimental.sandbox_execution`, profile-only.
    experimental_sandbox_execution: ?bool = null,
    /// `experimental.monitor`, profile-only: offer the monitor tool.
    experimental_monitor: ?bool = null,
    permission_rules: types.PermissionRuleSet = .{},
    has_permission_rules: bool = false,
    /// Owned absolute directories whose contents symlinked skills may resolve
    /// into. Profile-only; a later layer replaces the whole list. Freed in deinit.
    skill_symlink_authorities: ?[][]u8 = null,

    /// Hands a parse problem to the caller, who then owns its key.
    fn takeShortcutProblem(self: *Settings) ?[]u8 {
        const key = self.shortcut_problem;
        self.shortcut_problem = null;
        return key;
    }

    pub fn deinit(self: *Settings, alloc: Allocator) void {
        if (self.shortcuts) |map| alloc.destroy(map);
        if (self.shortcut_problem) |key| alloc.free(key);
        if (self.skill_symlink_authorities) |paths| freeStringSlice(alloc, paths);
        self.models.deinit(alloc);
        if (self.providers) |*providers| providers.deinit(alloc);
        self.permission_rules.deinit(alloc);
        if (self.review_model) |value| alloc.free(value);
        if (self.sandbox_team) |value| alloc.free(value);
        if (self.sandbox_project) |value| alloc.free(value);
        if (self.theme) |value| alloc.free(value);
        if (self.provider_order) |order| {
            for (order) |slug| alloc.free(@constCast(slug));
            alloc.free(order);
        }
        self.* = .{};
    }
};

pub const ProjectMcpChoiceLoad = struct {
    choices: project_config.ProjectMcpChoices = .{},
    diagnostics: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty,

    pub fn deinit(self: *ProjectMcpChoiceLoad, alloc: Allocator) void {
        self.choices.deinit(alloc);
        for (self.diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        self.diagnostics.deinit(alloc);
        self.* = undefined;
    }
};

pub const StartupStatusSettings = struct {
    model: ?[]u8 = null,
    permission_mode: ?types.PermissionMode = null,
    max_agent_steps: ?usize = null,

    pub fn deinit(self: *StartupStatusSettings, alloc: Allocator) void {
        if (self.model) |value| alloc.free(value);
        self.* = .{};
    }
};

pub const ConfigLayer = enum {
    user,
    project,
};

pub const ConfigSource = enum {
    compiled_default,
    user_global,
    project,
    user_workspace,
    process_override,
};

pub const ModelSource = ConfigSource;

pub const ConfigSources = struct {
    models: ProviderModelSources = .{},
    provider: ConfigSource = .compiled_default,
    permission_mode: ConfigSource = .compiled_default,
    effort: ConfigSource = .compiled_default,
    fast_mode: ConfigSource = .compiled_default,
    ultrafast_mode: ConfigSource = .compiled_default,
    fast_mode_model_bound: ConfigSource = .compiled_default,
    slash_menu_categories: ConfigSource = .compiled_default,
    collapse_tool_calls: ConfigSource = .compiled_default,
    prompt_history_enabled: ConfigSource = .compiled_default,
    experimental_hooks: ConfigSource = .compiled_default,
    statusline_context: ConfigSource = .compiled_default,
    statusline_session: ConfigSource = .compiled_default,
    session_titles: ConfigSource = .compiled_default,
    cache_warming: ConfigSource = .compiled_default,
    rex_session_rename: ConfigSource = .compiled_default,
    message_background: ConfigSource = .compiled_default,
    notification_turn_end: ConfigSource = .compiled_default,
    notification_attention_required: ConfigSource = .compiled_default,
    notification_max: ConfigSource = .compiled_default,
};

pub const ProviderModelSources = struct {
    const Entry = struct { provider: model_provider.NameKey, source: ConfigSource };
    entries: [model_preferences.max_preferences]?Entry = @splat(null),

    pub fn get(self: *const ProviderModelSources, provider: model_provider.NameKey) ConfigSource {
        for (self.entries) |entry| if (entry) |*value| {
            if (value.provider.eqlName(provider.label())) return value.source;
        };
        return .compiled_default;
    }

    pub fn set(self: *ProviderModelSources, provider: model_provider.NameKey, source: ConfigSource) !void {
        for (&self.entries) |*entry| {
            if (entry.*) |*value| {
                if (!value.provider.eqlName(provider.label())) continue;
                value.source = source;
                return;
            } else {
                entry.* = .{ .provider = provider, .source = source };
                return;
            }
        }
        return error.TooManyModelPreferences;
    }
};

pub fn resolveContextLimits(settings: *const Settings, command_line: []const context_limits.Override) context_limits.Values {
    var values = context_limits.Values{};
    values.apply(settings.context_limits);
    values.applyCommandLine(command_line);
    return values;
}

pub const PermissionSourceViews = struct {
    user: types.PermissionRuleSet = .{},
    local: types.PermissionRuleSet = .{},
    user_shadowed_by_local: bool = false,

    pub fn deinit(self: *PermissionSourceViews, alloc: Allocator) void {
        self.user.deinit(alloc);
        self.local.deinit(alloc);
        self.* = .{};
    }
};

pub const ConfigDiagnosticCause = enum {
    malformed_settings,
    settings_too_large,
    durable_path_unsafe,
    private_state_permissions_unsupported,
    private_state_permissions_tightened,
    invalid_model_id,
    ignored_project_user_only_setting,
    legacy_workspace_preferences,
    manual_backup_available,
    retired_skill_match_fuzzy,
    invalid_context_limits,
    invalid_tool_placement,
    invalid_shortcuts,
    invalid_additional_directories,
    invalid_skill_symlink_authorities,
    /// An `FX_*` variable holds a value startup refuses, one cause for each
    /// `types.RefusedEnvOverride`, named after it (`refusedCause`).
    invalid_ultrafast_mode_override,
    invalid_provider_order_override,
    invalid_provider_strict_override,
    invalid_review_model_override,
    invalid_permission_mode_override,
    reserved_provider_id,
    mod_provider_problem,
    unsupported_proxy,
    refused_gateway_base_url,
};

pub const ConfigDiagnostic = struct {
    layer: ConfigLayer,
    cause: ConfigDiagnosticCause,
    setting_key: ?[]u8 = null,
    recovery_path: ?[]u8 = null,
    message: ?[]u8 = null,

    pub fn reportAtStartup(self: ConfigDiagnostic) bool {
        return self.cause != .legacy_workspace_preferences and self.note() == null;
    }

    /// Whether `note()` is a warning that a setting or variable was ignored, not a plain note.
    pub fn isWarning(self: ConfigDiagnostic) bool {
        return switch (self.cause) {
            .refused_gateway_base_url, .unsupported_proxy => true,
            else => false,
        };
    }

    /// A one-line note for the user instead of a configuration issue.
    pub fn note(self: ConfigDiagnostic) ?[]const u8 {
        return switch (self.cause) {
            .private_state_permissions_tightened => profile_paths.displayText("Other users could write to ~/.fx, so fx took that access away. " ++
                "If you didn't write ~/.fx/settings.json yourself, check it."),
            else => self.message,
        };
    }

    /// The `FX_*` override this diagnostic refuses, or null when it is about
    /// something else, such as a settings file.
    pub fn refusedEnvOverride(self: ConfigDiagnostic) ?types.RefusedEnvOverride {
        inline for (comptime std.enums.values(types.RefusedEnvOverride)) |override| {
            if (self.cause == comptime refusedCause(override)) return override;
        }
        return null;
    }

    pub fn deinit(self: *ConfigDiagnostic, alloc: Allocator) void {
        if (self.setting_key) |key| alloc.free(key);
        if (self.recovery_path) |path| alloc.free(path);
        if (self.message) |msg| alloc.free(msg);
        self.* = undefined;
    }
};

/// The diagnostic cause that records a refused `FX_*` override.
fn refusedCause(override: types.RefusedEnvOverride) ConfigDiagnosticCause {
    return switch (override) {
        inline else => |known| @field(ConfigDiagnosticCause, "invalid_" ++ @tagName(known) ++ "_override"),
    };
}

pub fn writeDiagnosticMetadata(writer: *std.Io.Writer, diagnostic: ConfigDiagnostic) !void {
    if (diagnostic.cause == .reserved_provider_id) {
        if (diagnostic.setting_key) |warning| try writer.print("; {s}", .{warning});
        return;
    }
    if (diagnostic.setting_key) |key| try writer.print("; key={s}", .{key});
    if (diagnostic.recovery_path) |path| try writer.print("; recovery={s}", .{path});
    if (diagnostic.message) |msg| try writer.print("; {s}", .{msg});
    if (diagnostic.cause == .retired_skill_match_fuzzy) {
        try writer.writeAll("; remove skill_match_fuzzy; skills now load only through explicit invocation or toolbox open");
    }
    if (diagnostic.cause == .invalid_context_limits) {
        try writer.writeAll("; context_limits keys must be documented limit names with a non-negative integer or \"off\" value");
    }
    if (diagnostic.cause == .invalid_tool_placement) {
        try writer.writeAll("; tool_placement keys must be built-in tools that can move (" ++ tool_placement.movable_list ++ ") with the value \"toolbox\" or \"direct\"");
    }
    if (diagnostic.cause == .invalid_shortcuts) {
        try writer.print("; the shortcuts map is ignored; other settings still load; bind each key to a command or a model preset (see fx config schema); at most {d} shortcuts", .{shortcut_rules.max_entries});
    }
    if (diagnostic.cause == .invalid_additional_directories) {
        try writer.print(
            "; additional_directories must be an array of at most {d} unique absolute directory paths for the current primary workspace",
            .{workspace_access.max_additional_directories},
        );
    }
    if (diagnostic.cause == .invalid_skill_symlink_authorities) {
        try writer.print(
            "; skill_symlink_authorities must be an array of at most {d} absolute directory paths without .. components",
            .{max_skill_symlink_authorities},
        );
    }
    if (diagnostic.refusedEnvOverride()) |override| try writer.print("; {s}", .{override.rule()});
}

/// Upper bound on profile `skill_symlink_authorities` entries.
const max_skill_symlink_authorities: usize = 32;

pub const DetailedSettings = struct {
    settings: Settings,
    diagnostics: []ConfigDiagnostic = &.{},
    model_source: ?ModelSource = null,
    sources: ConfigSources = .{},
    /// The provider the settings files name, bound to its connection, before
    /// `FX_PROVIDER`; null when they name none or one that does not bind.
    profile_provider: ?model_provider.ProviderId = null,
    /// Process-only override; null leaves the profile preference in effect.
    ultrafast_mode_env_override: ?bool = null,
    permission_sources: PermissionSourceViews = .{},
    prompt_history_store_allowed: bool = true,
    additional_directories: ?[][]u8 = null,
    additional_directory_sources: ?[][]u8 = null,

    pub fn deinit(self: *DetailedSettings, alloc: Allocator) void {
        self.settings.deinit(alloc);
        self.permission_sources.deinit(alloc);
        if (self.additional_directories) |paths| freeStringSlice(alloc, paths);
        if (self.additional_directory_sources) |paths| freeStringSlice(alloc, paths);
        if (self.diagnostics.len > 0) {
            for (self.diagnostics) |*diagnostic| diagnostic.deinit(alloc);
            alloc.free(self.diagnostics);
        }
        self.* = undefined;
    }
};

pub fn discoverPaths(alloc: Allocator, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, io_mod.homeDir(), workspace_root);
}

pub fn discoverPathsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Paths {
    return discoverPathsWithOptionalHome(alloc, home_dir, workspace_root);
}

pub fn providerEnvOverride() ?[]const u8 {
    const raw = io_mod.getenv("FX_PROVIDER") orelse return null;
    if (std.mem.trim(u8, raw, " \t\r\n").len == 0) return null;
    return raw;
}

/// Trimmed FX_MODEL, or null when unset or blank. Borrows process environment storage.
pub fn modelEnvOverride() ?[]const u8 {
    const raw = io_mod.getenv("FX_MODEL") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return if (trimmed.len > 0) trimmed else null;
}

pub const ModelSelectionError = error{
    CodexModelNotSelected,
    GrokModelNotSelected,
    ConfiguredModelNotSelected,
};

/// Chooses the provider and the model it persists as its preference. A saved
/// model wins. Gateway falls back to `default_model`, and Google to its fixed
/// default; `run_model` (--model or FX_MODEL) wins over the Google default for
/// this run. Codex, Grok, and custom connections have no default and accept
/// `run_model` only. The result borrows from its arguments.
pub fn selectProviderModel(
    default_model: []const u8,
    settings: *const Settings,
    provider_override: ?model_provider.ProviderId,
    run_model: ?[]const u8,
) ModelSelectionError!model_provider.ProviderSelection {
    const provider = provider_override orelse settings.provider orelse .gateway;
    const model = settings.models.get(provider) orelse switch (provider) {
        .gateway => default_model,
        .google => run_model orelse google_gemini_models.default_model,
        .codex, .grok, .configured => run_model orelse return modelNotSelectedError(provider).?,
    };
    return .{ .provider = provider, .model = model };
}

/// Why a run on `provider` has no model when nothing names one, or null when
/// fx has a model of its own for it (`model_provider.hasDefaultModel`).
pub fn modelNotSelectedError(provider: model_provider.ProviderId) ?ModelSelectionError {
    if (model_provider.hasDefaultModel(provider)) return null;
    return switch (provider) {
        .codex => error.CodexModelNotSelected,
        .grok => error.GrokModelNotSelected,
        .gateway, .google, .configured => error.ConfiguredModelNotSelected,
    };
}

/// What fx says about a provider name that isn't built in and isn't defined
/// under "providers". `fx provider` and `fx ask --provider` both print it.
pub fn unknownProviderMessage(alloc: Allocator, name: []const u8) ![]u8 {
    return alloc.print(
        "unknown provider {s}; expected " ++ provider_catalog.provider_name_list ++ ", or a name under \"providers\" in {s}",
        .{ name, profile_paths.displayText("~/.fx/settings.json") },
    );
}

/// User-facing guidance for a `ModelSelectionError`, or null for any other error.
pub fn modelNotSelectedMessage(err: anyerror) ?[]const u8 {
    const for_this_run = "or set a model for this run with --model or FX_MODEL";
    return switch (err) {
        error.CodexModelNotSelected => "no Codex model is selected; run `fx provider codex` to choose one, " ++ for_this_run,
        error.GrokModelNotSelected => "no Grok model is selected; run `fx provider grok` to choose one, " ++ for_this_run,
        error.ConfiguredModelNotSelected => profile_paths.displayText("no model is selected for this connection; save one under \"models\" in ~/.fx/settings.json, " ++ for_this_run),
        else => null,
    };
}

fn resolve_provider_selection(settings: *Settings) !void {
    if (providerEnvOverride()) |raw| {
        settings.provider = model_provider.parse(raw) orelse return error.InvalidProviderValue;
    }
    if (settings.provider) |provider| settings.provider = try provider.bind(settings.providers orelse .{});
}

/// Reads profile-global and enabled-mod connection definitions. Caller owns the registry.
pub fn loadConfiguredProviders(alloc: Allocator) !configured_provider.Registry {
    var paths = try discoverPaths(alloc, ".");
    defer paths.deinit(alloc);
    var settings_reg: ?configured_provider.Registry = null;
    errdefer if (settings_reg) |*reg| reg.deinit(alloc);
    if (try readOptionalUserSettingsFile(alloc, paths)) |bytes| {
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" });
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;
        if (parsed.value.object.get("providers")) |definitions| {
            settings_reg = try configured_provider.Registry.parse(alloc, definitions);
        }
    }
    if (comptime build_options.libfx) return settings_reg orelse .{};
    const mods_root = try modsDirFromPaths(alloc, paths);
    defer if (mods_root) |path| alloc.free(path);
    return (try mergeProfileAndModProviders(alloc, settings_reg, mods_root, null)) orelse .{};
}

fn modsDirFromPaths(alloc: Allocator, paths: Paths) !?[]u8 {
    if (paths.home_fx_dir) |fx_dir| {
        return try std.Io.Dir.path.join(alloc, &.{ fx_dir, "mods" });
    }
    if (paths.user_settings) |settings_path| {
        if (std.Io.Dir.path.dirname(settings_path)) |dir| {
            return try std.Io.Dir.path.join(alloc, &.{ dir, "mods" });
        }
    }
    return null;
}

/// Merges profile `settings.json` providers (first, winning on clashes) with
/// enabled mod providers (in mod name order, dropping any name defined by two
/// or more mods) into one bounded registry (`RULES.md` R1.8). Consumes
/// `settings_providers` on success and frees it on error.
fn mergeProfileAndModProviders(
    alloc: Allocator,
    settings_providers: ?configured_provider.Registry,
    mods_root_path: ?[]const u8,
    diagnostics: ?*std.ArrayList(ConfigDiagnostic),
) !?configured_provider.Registry {
    if (comptime build_options.libfx) return settings_providers;
    var settings_reg = settings_providers;
    errdefer if (settings_reg) |*reg| reg.deinit(alloc);

    if (!experiments.on(.mods)) return settings_reg;
    const root_path = mods_root_path orelse return settings_reg;
    // The merged registry keeps the settings definitions as they are, so they
    // must live in the arena it takes over. A registry without an arena owns
    // nothing and must be empty; a view's definitions would point into memory
    // that another registry frees.
    std.debug.assert(settings_reg == null or settings_reg.?.arena != null or settings_reg.?.definitions.len == 0);

    var fresh_arena: ?*std.heap.ArenaAllocator = if (settings_reg != null and settings_reg.?.arena != null)
        null
    else blk: {
        const a = try alloc.create(std.heap.ArenaAllocator);
        a.* = .init(alloc);
        break :blk a;
    };
    errdefer if (fresh_arena) |a| {
        a.deinit();
        alloc.destroy(a);
    };
    const target_arena = if (fresh_arena) |a| a else settings_reg.?.arena.?;

    var mod_loaded = mods.loadModProvidersInto(alloc, root_path, target_arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            if (fresh_arena) |a| {
                a.deinit();
                alloc.destroy(a);
                fresh_arena = null;
            }
            if (diagnostics) |diag_list| {
                try appendModDiagnostic(alloc, diag_list, try alloc.print("mods folder could not be read: {s}.", .{@errorName(err)}));
            }
            return settings_reg;
        },
    };
    defer mod_loaded.deinit(alloc);

    if (diagnostics) |diag_list| {
        for (mod_loaded.problems) |problem| {
            try appendModDiagnostic(alloc, diag_list, try alloc.dupe(u8, problem));
        }
    }

    if (mod_loaded.entries.len == 0) {
        if (fresh_arena) |a| {
            a.deinit();
            alloc.destroy(a);
            fresh_arena = null;
        }
        return settings_reg;
    }

    const base_reg = settings_reg orelse configured_provider.Registry{};
    const owned = target_arena.allocator();

    var merged: std.ArrayList(configured_provider.Definition) = .empty;
    try merged.appendSlice(owned, base_reg.definitions);

    const entries = mod_loaded.entries;
    for (entries, 0..) |entry, idx| {
        const id = entry.definition.id;
        if (base_reg.get(id) != null) {
            if (diagnostics) |diag_list| {
                try appendModDiagnostic(alloc, diag_list, try alloc.print(
                    "mod {s}: provider {s} is already in {s}; using settings.",
                    .{ entry.mod_name, id, profile_paths.displayText("~/.fx/settings.json") },
                ));
            }
            continue;
        }

        // Check if another enabled mod also defines `id`.
        var seen_earlier = false;
        for (entries[0..idx]) |earlier| {
            if (std.mem.eql(u8, earlier.definition.id, id)) {
                seen_earlier = true;
                break;
            }
        }
        if (seen_earlier) continue;

        var clash_count: usize = 1;
        for (entries[idx + 1 ..]) |later| {
            if (std.mem.eql(u8, later.definition.id, id)) clash_count += 1;
        }
        if (clash_count > 1) {
            if (diagnostics) |diag_list| {
                const msg = try formatModClashDiagnostic(alloc, id, entries[idx..]);
                try appendModDiagnostic(alloc, diag_list, msg);
            }
            continue;
        }

        if (merged.items.len >= configured_provider.max_providers) {
            if (diagnostics) |diag_list| {
                try appendModDiagnostic(alloc, diag_list, try alloc.print(
                    "mod {s}: provider {s} skipped; fx supports at most {d} custom connections.",
                    .{ entry.mod_name, id, configured_provider.max_providers },
                ));
            }
            continue;
        }

        try merged.append(owned, entry.definition);
    }

    const definitions = try merged.toOwnedSlice(owned);
    if (fresh_arena != null) {
        fresh_arena = null;
    } else {
        settings_reg = null;
    }

    return .{
        .definitions = definitions,
        .arena = target_arena,
    };
}

fn appendModDiagnostic(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    owned_message: []u8,
) !void {
    errdefer alloc.free(owned_message);
    try diagnostics.append(alloc, .{
        .layer = .user,
        .cause = .mod_provider_problem,
        .message = owned_message,
    });
}

fn formatModClashDiagnostic(
    alloc: Allocator,
    id: []const u8,
    entries: []const mods.ModProviderEntry,
) ![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(alloc);
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.definition.id, id)) continue;
        var dup = false;
        for (names.items) |existing| {
            if (std.mem.eql(u8, existing, entry.mod_name)) {
                dup = true;
                break;
            }
        }
        if (!dup) try names.append(alloc, entry.mod_name);
    }
    if (names.items.len == 2) {
        return alloc.print("provider {s} is defined by both mod {s} and mod {s}; neither loaded.", .{ id, names.items[0], names.items[1] });
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try out.writer.print("provider {s} is defined by mods ", .{id});
    for (names.items, 0..) |name, i| {
        if (i > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(name);
    }
    try out.writer.writeAll("; none loaded.");
    return out.toOwnedSlice();
}

/// What to do when a saved session's custom connection changed or was
/// removed after the session was saved (`model_provider.ProviderId.bind`).
/// Its history may go only to that connection, so nothing is sent
/// (`tests/tla/configured_provider/ConfiguredResume.tla`).
pub fn sessionConnectionNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConfiguredProviderChanged => profile_paths.displayText("This session's custom connection changed in ~/.fx/settings.json or its mod after the session was saved: its protocol, base_url, or auth. Change it back, or start a new session."),
        error.ConfiguredProviderRemoved => profile_paths.displayText("This session's custom connection is no longer in ~/.fx/settings.json or an installed mod. Add it back, or start a new session."),
        else => null,
    };
}

/// fx's words when `/provider` picks a custom connection that changed or went
/// away in the settings after fx loaded them, or null for any other error.
pub fn switchConnectionNotice(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.ConfiguredProviderChanged => profile_paths.displayText("This custom connection changed in ~/.fx/settings.json or its mod after fx started: its protocol, base_url, or auth. Restart fx to use it."),
        error.ConfiguredProviderRemoved => profile_paths.displayText("This custom connection is no longer in ~/.fx/settings.json or an installed mod. Restart fx to update the list."),
        else => null,
    };
}

/// fx's words for an error a custom connection's settings caused: the file,
/// the setting's path, and what to do, the header whose environment variable
/// cannot be sent, or a saved session's changed or removed connection. Null
/// for any other error, and when the settings no longer show it. Reads the
/// settings again, so call it only on a failure. Caller owns the message.
pub fn configuredProviderMessage(alloc: Allocator, err: anyerror) Allocator.Error!?[]u8 {
    if (sessionConnectionNotice(err)) |notice| return try alloc.dupe(u8, notice);
    if (configured_provider.failure_advice(err)) |advice| {
        var at: configured_provider.FailurePath = .{};
        const refusal = (try refusedProviderSetting(alloc, &at)) orelse return null;
        if (refusal.err != err) return null;
        const path = at.text();
        if (path.len == 0) return try alloc.print("{s}: providers: {s}", .{ profile_paths.displayText("~/.fx/settings.json"), advice });
        return try alloc.print("{s}: providers.{s}: {s}", .{ profile_paths.displayText("~/.fx/settings.json"), path, advice });
    }
    if (err == error.MissingConfiguredProviderHeader or err == error.InvalidConfiguredProviderHeader) return headerVariableMessage(alloc);
    if (err == error.ConfiguredCommandAuthLimit) {
        return try alloc.dupe(u8, "fx hit its custom-connection limit; restart fx to clear older connections");
    }
    if (err == error.ConfiguredCommandAuthFailed) {
        if (comptime build_options.libfx) return null;
        return commandAuthFailureMessage(alloc);
    }
    return null;
}

const ProviderRefusal = struct { err: anyerror };

/// The error the profile's providers fail to parse with, leaving in `at` where
/// the refused setting is; null when they parse or cannot be read.
fn refusedProviderSetting(alloc: Allocator, at: *configured_provider.FailurePath) Allocator.Error!?ProviderRefusal {
    var paths = discoverPaths(alloc, ".") catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer paths.deinit(alloc);
    const bytes = (readOptionalUserSettingsFile(alloc, paths) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null) orelse return null;
    defer alloc.free(bytes);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    const providers = parsed.value.object.get("providers") orelse return null;
    var registry = configured_provider.Registry.parse_located(alloc, providers, at) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = err },
    };
    registry.deinit(alloc);
    return null;
}

/// Names each header whose environment variable cannot be sent, by the rule
/// the transport applies (`configured_provider.header_value`), with its
/// connection: the error doesn't say which connection's request failed, so
/// a message about one header must not stand for another's.
fn headerVariableMessage(alloc: Allocator) Allocator.Error!?[]u8 {
    var registry = loadConfiguredProviders(alloc) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer registry.deinit(alloc);
    var listed: std.ArrayList(u8) = .empty;
    defer listed.deinit(alloc);
    var only: ?[]u8 = null;
    defer if (only) |message| alloc.free(message);
    var count: usize = 0;
    for (registry.definitions) |definition| {
        for (definition.headers) |header| {
            const state = configured_provider.header_value(io_mod.getenv(header.env));
            if (state == .usable) continue;
            count += 1;
            if (count == 1) {
                const problem = try headerFixText(alloc, state, definition.mod_name);
                defer alloc.free(problem);
                only = try alloc.print("the header {s} of connection {s} reads {s}, {s}", .{ header.name, definition.id, header.env, problem });
            }
            if (count > max_listed_headers) continue;
            if (count > 1) try listed.appendSlice(alloc, "; ");
            try listed.print(alloc, "{s} of connection {s} reads {s}, {s}", .{ header.name, definition.id, header.env, headerProblem(state) });
        }
    }
    if (count == 0) return null;
    if (count == 1) {
        defer only = null;
        return only.?;
    }
    const advice = profile_paths.displayText("Set or fix each variable, or remove its header from ~/.fx/settings.json or its mod");
    const unlisted = count -| max_listed_headers;
    if (unlisted == 0) return try alloc.print("{d} headers can't be sent: {s}. {s}", .{ count, listed.items, advice });
    return try alloc.print("{d} headers can't be sent: {s} ({d} more). {s}", .{ count, listed.items, unlisted, advice });
}

const max_listed_headers = 3;
const max_command_program_display_bytes: usize = 128;
const max_command_failure_display_bytes: usize = 300;

/// Names each `.command` connection whose last helper run failed, with its
/// program (`argv[0]` only, never later arguments) and terminal-safe message.
fn commandAuthFailureMessage(alloc: Allocator) Allocator.Error!?[]u8 {
    var registry = loadConfiguredProviders(alloc) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer registry.deinit(alloc);
    var listed: std.ArrayList(u8) = .empty;
    defer listed.deinit(alloc);
    var only: ?[]u8 = null;
    defer if (only) |message| alloc.free(message);
    var count: usize = 0;
    const settings_path = profile_paths.displayText("~/.fx/settings.json");
    const settings_or_mod = profile_paths.displayText("~/.fx/settings.json or its mod");
    for (registry.definitions) |definition| {
        const argv = switch (definition.auth) {
            .command => |value| value,
            else => continue,
        };
        const raw_reason = (try command_auth.lastFailure(alloc, definition.binding_identity())) orelse continue;
        defer alloc.free(raw_reason);
        const program = text_utils.utf8PrefixByBytes(argv[0], max_command_program_display_bytes);
        const reason = text_utils.utf8PrefixByBytes(raw_reason, max_command_failure_display_bytes);
        count += 1;
        if (count == 1) {
            if (definition.mod_name) |mod_name| {
                only = try alloc.print(
                    "the sign-in command of connection {s} ({f}) failed: {s}; run it yourself to sign in, or fix mod {s}",
                    .{ definition.id, text_utils.terminalSafe(program), reason, mod_name },
                );
            } else {
                only = try alloc.print(
                    "the sign-in command of connection {s} ({f}) failed: {s}; run it yourself to sign in, or fix providers.{s}.auth.command in {s}",
                    .{ definition.id, text_utils.terminalSafe(program), reason, definition.id, settings_path },
                );
            }
        }
        if (count > max_listed_headers) continue;
        if (count > 1) try listed.appendSlice(alloc, "; ");
        try listed.print(alloc, "{s} ({f}): {s}", .{ definition.id, text_utils.terminalSafe(program), reason });
    }
    if (count == 0) return null;
    if (count == 1) {
        defer only = null;
        return only.?;
    }
    const unlisted = count -| max_listed_headers;
    if (unlisted == 0) {
        return try alloc.print("{d} sign-in commands failed: {s}. Run each yourself to sign in, or fix auth.command in {s}", .{ count, listed.items, settings_or_mod });
    }
    return try alloc.print("{d} sign-in commands failed: {s} ({d} more). Run each yourself to sign in, or fix auth.command in {s}", .{ count, listed.items, unlisted, settings_or_mod });
}

/// Why a listed header's variable can't be sent.
fn headerProblem(state: configured_provider.HeaderValue) []const u8 {
    return switch (state) {
        .usable => "which can be sent",
        .unset => "which is not set",
        .empty => "which is empty",
        .too_long => std.fmt.comptimePrint("whose value is longer than {d} bytes", .{configured_provider.max_header_value_bytes}),
        .unsendable => "whose value has a character a header can't carry",
    };
}

/// Why the only header that can't be sent is refused, and what to do: remove
/// the header from the mod its connection comes from, or from settings.json.
/// Caller owns the text.
fn headerFixText(alloc: Allocator, state: configured_provider.HeaderValue, mod_name: ?[]const u8) Allocator.Error![]u8 {
    const where = if (mod_name) |name| try alloc.print("mod {s}", .{name}) else try alloc.dupe(u8, profile_paths.displayText("~/.fx/settings.json"));
    defer alloc.free(where);
    return switch (state) {
        .usable => alloc.dupe(u8, "which can be sent"),
        .unset => alloc.print("which is not set; set it, or remove the header from {s}", .{where}),
        .empty => alloc.print("which is empty; set it, or remove the header from {s}", .{where}),
        .too_long => alloc.print("whose value is longer than {d} bytes; shorten it", .{configured_provider.max_header_value_bytes}),
        .unsendable => alloc.dupe(u8, "whose value has a character a header can't carry; fix the variable"),
    };
}

pub fn loadMergedSettings(alloc: Allocator, workspace_root: []const u8) !Settings {
    var paths = try discoverPaths(alloc, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettings(alloc: Allocator, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsWithOptionalHome(alloc, io_mod.homeDir(), workspace_root);
    defer paths.deinit(alloc);
    return loadProfileSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettingsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsFromHome(alloc, home_dir, workspace_root);
    defer paths.deinit(alloc);
    return loadProfileSettingsFromPaths(alloc, paths);
}

pub fn loadProfileSettingsFromFxHome(alloc: Allocator, fx_home: []const u8, workspace_root: []const u8) !Settings {
    const trimmed_workspace = normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;
    const settings_path = try std.Io.Dir.path.join(alloc, &.{ fx_home, "settings.json" });
    defer alloc.free(settings_path);
    return loadProfileSettingsFromPaths(alloc, .{
        .user_settings = settings_path,
        .workspace_settings = &.{},
        .workspace_root = @constCast(trimmed_workspace),
    });
}

pub fn loadProjectMcpChoices(
    alloc: Allocator,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    const home = io_mod.homeDir() orelse return .{};
    return loadProjectMcpChoicesFromHome(alloc, home, workspace_root);
}

pub fn loadProjectMcpChoicesFromHome(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
) !ProjectMcpChoiceLoad {
    var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
    defer store.deinit(alloc);
    var primary = try store.loadPrimary(alloc);
    defer primary.deinit(alloc);
    const bytes = switch (primary) {
        .absent => return .{},
        .valid => |value| value,
        .invalid => return error.InvalidSettingsFormat,
        .oversized => return error.SettingsPrimaryTooLarge,
    };
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidSettingsFormat;
    const workspaces = parsed.value.object.get("workspaces") orelse return .{};
    if (workspaces != .object) return error.InvalidSettingsFormat;
    const normalized_root = normalizeWorkspaceRoot(workspace_root);
    const workspace = workspaces.object.get(normalized_root) orelse return .{};

    var result: ProjectMcpChoiceLoad = .{};
    errdefer result.deinit(alloc);
    result.choices = project_config.parseChoices(
        alloc,
        workspace,
        &result.diagnostics,
    ) catch return error.InvalidSettingsFormat;
    return result;
}

pub fn loadMergedSettingsFromHome(alloc: Allocator, home_dir: []const u8, workspace_root: []const u8) !Settings {
    var paths = try discoverPathsFromHome(alloc, home_dir, workspace_root);
    defer paths.deinit(alloc);
    return loadMergedSettingsFromPaths(alloc, paths);
}

pub fn loadMergedSettingsDetailedFromHome(
    alloc: Allocator,
    home_dir: []const u8,
    workspace_root: []const u8,
) !DetailedSettings {
    return loadMergedSettingsDetailedWithOptionalHome(alloc, home_dir, workspace_root);
}

pub fn loadMergedSettingsDetailed(alloc: Allocator, workspace_root: []const u8) !DetailedSettings {
    return loadMergedSettingsDetailedWithOptionalHome(alloc, io_mod.homeDir(), workspace_root);
}

fn loadMergedSettingsDetailedWithOptionalHome(
    alloc: Allocator,
    home_dir: ?[]const u8,
    workspace_root: []const u8,
) !DetailedSettings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);
    var diagnostics: std.ArrayList(ConfigDiagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |*diagnostic| diagnostic.deinit(alloc);
        diagnostics.deinit(alloc);
    }
    var sources = ConfigSources{};
    var permission_sources = PermissionSourceViews{};
    errdefer permission_sources.deinit(alloc);
    var prompt_history_store_allowed = home_dir != null;
    var additional_directories: ?[][]u8 = null;
    errdefer if (additional_directories) |paths| freeStringSlice(alloc, paths);
    var additional_directory_sources: ?[][]u8 = null;
    errdefer if (additional_directory_sources) |paths| freeStringSlice(alloc, paths);
    const detailed_merge_state: DetailedSettingsMergeState = .{
        .settings = &settings,
        .sources = &sources,
        .permission_sources = &permission_sources,
        .diagnostics = &diagnostics,
        .prompt_history_store_allowed = &prompt_history_store_allowed,
    };

    var user_root: ?std.json.Parsed(std.json.Value) = null;
    defer if (user_root) |*parsed| parsed.deinit();

    if (home_dir) |home| {
        var store: ?settings_store.Store = settings_store.Store.initFromHomeTighteningReadOnly(alloc, home) catch |err| blk: {
            prompt_history_store_allowed = false;
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = diagnosticCauseForUserStoreError(err),
            });
            break :blk null;
        };
        if (store) |*usable_store| {
            defer usable_store.deinit(alloc);
            var primary = usable_store.loadPrimary(alloc) catch |err| blk: {
                prompt_history_store_allowed = false;
                try diagnostics.append(alloc, .{
                    .layer = .user,
                    .cause = diagnosticCauseForUserStoreError(err),
                });
                break :blk settings_store.PrimaryLoad.absent;
            };
            defer primary.deinit(alloc);
            switch (primary) {
                .absent => {},
                .invalid => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                    if (usable_store.newestValidBackupPath(alloc) catch null) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .oversized => {
                    prompt_history_store_allowed = false;
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .settings_too_large });
                    if (usable_store.newestValidBackupPath(alloc) catch null) |recovery_path| {
                        try diagnostics.append(alloc, .{
                            .layer = .user,
                            .cause = .manual_backup_available,
                            .recovery_path = recovery_path,
                        });
                    }
                },
                .valid => |bytes| {
                    user_root = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
                    if (user_root.?.value != .object) {
                        prompt_history_store_allowed = false;
                        try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                        user_root.?.deinit();
                        user_root = null;
                    }
                },
            }
            if (usable_store.tightened.any()) {
                try diagnostics.append(alloc, .{ .layer = .user, .cause = .private_state_permissions_tightened });
            }
        }
    }

    const project_path = try std.Io.Dir.path.join(alloc, &.{ workspace_root, ".fx.json" });
    defer alloc.free(project_path);
    const project_text = readOptionalFile(alloc, project_path) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = switch (err) {
                error.StreamTooLong => .settings_too_large,
                error.DurablePathUnsafe => .durable_path_unsafe,
                else => .malformed_settings,
            },
        });
        break :blk null;
    };
    defer if (project_text) |text| alloc.free(text);
    if (project_text) |text| {
        if (std.json.parseFromSlice(std.json.Value, alloc, text, .{})) |parsed_value| {
            var parsed = parsed_value;
            defer parsed.deinit();
            if (parsed.value != .object) {
                try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
            } else {
                try appendIgnoredProjectProfileSettingDiagnostics(alloc, &diagnostics, parsed.value);
                try mergeDetailedSettingsLayer(
                    alloc,
                    &detailed_merge_state,
                    parsed.value,
                    .project,
                    .project,
                    .project,
                    .none,
                );
            }
        } else |err| {
            if (err == error.OutOfMemory) return err;
            try diagnostics.append(alloc, .{ .layer = .project, .cause = .malformed_settings });
        }
    }

    if (user_root) |parsed| {
        if (parsed.value.object.contains("additional_directories")) {
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = .invalid_additional_directories,
                .setting_key = try alloc.dupe(u8, "additional_directories"),
            });
        }
        if (hasLegacyWorkspacePreferences(parsed.value)) {
            try diagnostics.append(alloc, .{
                .layer = .user,
                .cause = .legacy_workspace_preferences,
            });
        }
        try mergeDetailedSettingsLayer(
            alloc,
            &detailed_merge_state,
            parsed.value,
            .profile,
            .user,
            .user_global,
            .user,
        );
    }

    if (user_root) |parsed| {
        const workspaces = parsed.value.object.get("workspaces");
        if (workspaces) |workspaces_value| {
            if (workspaces_value != .object) {
                try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
            } else if (workspaces_value.object.get(workspace_root)) |workspace_value| {
                if (workspace_value != .object) {
                    try diagnostics.append(alloc, .{ .layer = .user, .cause = .malformed_settings });
                } else {
                    if (workspace_value.object.get("additional_directories")) |value| {
                        const parsed_directories = parseAdditionalDirectories(
                            alloc,
                            workspace_root,
                            value,
                        ) catch |err| blk: {
                            if (err == error.OutOfMemory) return err;
                            try diagnostics.append(alloc, .{
                                .layer = .user,
                                .cause = .invalid_additional_directories,
                                .setting_key = try alloc.dupe(u8, "additional_directories"),
                            });
                            break :blk null;
                        };
                        if (parsed_directories) |directories| {
                            additional_directories = directories.canonical;
                            additional_directory_sources = directories.sources;
                        }
                    }
                    try mergeDetailedSettingsLayer(
                        alloc,
                        &detailed_merge_state,
                        workspace_value,
                        .profile,
                        .user,
                        .user_workspace,
                        .local,
                    );
                }
            }
        }
    }

    if (comptime !build_options.libfx) {
        const mods_root = if (home_dir) |home| try profile_paths.modsDir(alloc, home) else null;
        defer if (mods_root) |path| alloc.free(path);
        settings.providers = try mergeProfileAndModProviders(alloc, settings.providers, mods_root, &diagnostics);
    }

    const profile_provider = if (settings.provider) |named| named.bind(settings.providers orelse .{}) catch null else null;
    try resolve_provider_selection(&settings);
    if (providerEnvOverride() != null) sources.provider = .process_override;
    if (modelEnvOverride() != null) {
        const override_provider = model_provider.NameKey.fromProvider(settings.provider orelse .gateway);
        sources.models.set(override_provider, .process_override) catch |err| switch (err) {
            error.TooManyModelPreferences => debug_trace.logf(
                "config",
                "dropping process model override provenance provider={s}: provenance table holds at most {d} provider names",
                .{ override_provider.label(), model_preferences.max_preferences },
            ),
        };
    }
    var refused = try applyEnvSettingOverrides(alloc, &settings);
    const ultrafast_mode_env_override = ultrafastModeEnvOverride() catch |err| blk: {
        refused.insert(.ultrafast_mode);
        debug_trace.logf("config", "invalid FX_ULTRAFAST value err={t}", .{err});
        break :blk null;
    };
    if (permissionModeEnvOverride() == .invalid) {
        debug_trace.logf("config", "refusing invalid FX_PERMISSION_MODE value", .{});
        refused.insert(.permission_mode);
    }
    var refused_overrides = refused.iterator();
    while (refused_overrides.next()) |override| {
        try diagnostics.append(alloc, .{ .layer = .user, .cause = refusedCause(override) });
    }
    if (comptime !build_options.libfx) {
        if (try net_proxy.ignoredProxyNote(alloc, io_mod.getenv)) |text| {
            errdefer alloc.free(text);
            try diagnostics.append(alloc, .{ .layer = .user, .cause = .unsupported_proxy, .message = text });
        }
        if (try refusedGatewayBaseUrlWarning(alloc)) |text| {
            errdefer alloc.free(text);
            try diagnostics.append(alloc, .{ .layer = .user, .cause = .refused_gateway_base_url, .message = text });
        }
    }

    return .{
        .settings = settings,
        .diagnostics = try diagnostics.toOwnedSlice(alloc),
        .model_source = sources.models.get(model_provider.NameKey.fromProvider(settings.provider orelse .gateway)),
        .sources = sources,
        .profile_provider = profile_provider,
        .ultrafast_mode_env_override = ultrafast_mode_env_override,
        .permission_sources = permission_sources,
        .prompt_history_store_allowed = prompt_history_store_allowed,
        .additional_directories = additional_directories,
        .additional_directory_sources = additional_directory_sources,
    };
}

/// The startup warning for a refused `FX_GATEWAY_BASE_URL`, or null when the variable is unset or accepted.
fn refusedGatewayBaseUrlWarning(alloc: Allocator) error{OutOfMemory}!?[]u8 {
    const value = io_mod.getenv(gateway_base_url.env_name);
    return switch (gateway_base_url.decide(value)) {
        .refused => |refusal| try gateway_base_url.warningText(alloc, value.?, refusal),
        .unset, .accepted => null,
    };
}

const ParsedAdditionalDirectories = struct {
    canonical: [][]u8,
    sources: [][]u8,
};

pub const UltrafastModeEnvError = error{InvalidUltrafastMode};

/// Reads the process-only paid lane override using the repository's standard
/// environment-boolean vocabulary. A malformed value cannot widen cost.
pub fn ultrafastModeEnvOverride() UltrafastModeEnvError!?bool {
    const raw = io_mod.getenv("FX_ULTRAFAST") orelse return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    return parseEnvBool(trimmed) orelse error.InvalidUltrafastMode;
}

/// The env-var booleans: `1`, `true`, `on`, or `yes`, and `0`, `false`, `off`,
/// or `no`, in any case.
pub fn parseEnvBool(raw: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(raw, "1") or std.ascii.eqlIgnoreCase(raw, "true") or
        std.ascii.eqlIgnoreCase(raw, "on") or std.ascii.eqlIgnoreCase(raw, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(raw, "0") or std.ascii.eqlIgnoreCase(raw, "false") or
        std.ascii.eqlIgnoreCase(raw, "off") or std.ascii.eqlIgnoreCase(raw, "no")) return false;
    return null;
}

fn parseAdditionalDirectories(
    alloc: Allocator,
    workspace_root: []const u8,
    value: std.json.Value,
) !ParsedAdditionalDirectories {
    if (value != .array) return error.InvalidAdditionalDirectories;

    var raw_paths: std.ArrayList([]const u8) = .empty;
    defer raw_paths.deinit(alloc);
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidAdditionalDirectories;
        if (raw_paths.items.len >= workspace_access.max_additional_directories) {
            return error.InvalidAdditionalDirectories;
        }
        for (raw_paths.items) |path| {
            if (std.mem.eql(u8, path, item.string)) return error.InvalidAdditionalDirectories;
        }
        try raw_paths.append(alloc, item.string);
    }

    var access = workspace_access.WorkspaceAccess.init(
        alloc,
        workspace_root,
        raw_paths.items,
        &.{},
        false,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidAdditionalDirectories,
    };
    defer access.deinit(alloc);
    const canonical = try access.savedDirectoriesAlloc(alloc);
    errdefer freeStringSlice(alloc, canonical);
    return .{
        .canonical = canonical,
        .sources = try access.savedSourcePathsAlloc(alloc),
    };
}

fn hasLegacyWorkspacePreferences(root: std.json.Value) bool {
    if (root != .object) return false;
    const workspaces = root.object.get("workspaces") orelse return false;
    if (workspaces != .object) return false;

    var iterator = workspaces.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const workspace = entry.value_ptr.object;
        inline for (&.{
            "model",
            "effort",
            "fast_mode",
            "ultrafast_mode",
            "fast_mode_model_bound",
            "slash_menu_categories",
            "collapse_tool_calls",
        }) |key| {
            if (workspace.contains(key)) return true;
        }
        if (workspace.get("prompt_history")) |value| {
            if (value == .object and value.object.contains("enabled")) return true;
        }
        if (workspace.get("status_line")) |value| {
            if (value == .object and
                (value.object.contains("context") or
                    value.object.contains("session")))
            {
                return true;
            }
        }
    }
    return false;
}

fn appendIgnoredProjectProfileSettingDiagnostics(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    root: std.json.Value,
) !void {
    if (root != .object) return;
    var iterator = root.object.iterator();
    while (iterator.next()) |entry| {
        if (!settings_keys.ignoredInProject(entry.key_ptr.*)) continue;
        try diagnostics.append(alloc, .{
            .layer = .project,
            .cause = .ignored_project_user_only_setting,
            .setting_key = try alloc.dupe(u8, entry.key_ptr.*),
        });
    }
}

/// The profile layer parse is atomic: one malformed field discards every
/// field, including provider routing. When that happens, re-parse only the
/// provider routing triple (connections, selection, per-provider models)
/// through the same layer-scoped parser so a broken sibling (for example a
/// mistyped effort) cannot silently drop the configured connection and fall
/// back to Gateway. The layer scope is identical to normal parsing, so
/// workspace override provider definitions stay ignored here too. Returns
/// true when the layer declared routing that is now installed; errors when
/// the routing fields themselves are broken.
fn salvageProviderRouting(alloc: Allocator, settings: *Settings, sources: *ConfigSources, value: std.json.Value, layer: SettingsLayer, source: ConfigSource) error{ OutOfMemory, InvalidProviderRouting }!bool {
    var routing_only: std.json.ObjectMap = .empty;
    defer routing_only.deinit(alloc);
    for ([_][]const u8{ "provider", "providers", "models" }) |key| {
        const field = value.object.get(key) orelse continue;
        routing_only.put(alloc, key, field) catch return error.OutOfMemory;
    }
    if (routing_only.count() == 0) return false;
    var salvaged = parseSettingsValueForLayer(alloc, .{ .object = routing_only }, layer, false) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderRouting,
    };
    defer salvaged.deinit(alloc);
    if (salvaged.provider == null and salvaged.providers == null and salvaged.models.isEmpty()) return false;
    updateConfigSources(sources, salvaged, source);
    if (salvaged.providers) |registry| {
        if (settings.providers) |*old| old.deinit(alloc);
        settings.providers = registry;
        salvaged.providers = null;
    }
    if (salvaged.provider) |provider| settings.provider = provider;
    settings.models.mergeOwnedFrom(alloc, &salvaged.models) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyModelPreferences => return error.InvalidProviderRouting,
    };
    return true;
}

fn updateConfigSources(sources: *ConfigSources, settings: Settings, source: ConfigSource) void {
    for (settings.models.entries.items) |entry| sources.models.set(entry.provider, source) catch |err| switch (err) {
        error.TooManyModelPreferences => debug_trace.logf(
            "config",
            "dropping model provenance provider={s} source={s}: provenance table holds at most {d} provider names",
            .{ entry.provider.label(), @tagName(source), model_preferences.max_preferences },
        ),
    };
    if (settings.provider != null) sources.provider = source;
    if (settings.permission_mode != null) sources.permission_mode = source;
    if (settings.effort != null) sources.effort = source;
    if (settings.fast_mode != null) sources.fast_mode = source;
    if (settings.ultrafast_mode != null) sources.ultrafast_mode = source;
    if (settings.fast_mode_model_bound != null) sources.fast_mode_model_bound = source;
    if (settings.slash_menu_categories != null) sources.slash_menu_categories = source;
    if (settings.collapse_tool_calls != null) sources.collapse_tool_calls = source;
    if (settings.session_titles != null) sources.session_titles = source;
    if (settings.cache_warming != null) sources.cache_warming = source;
    if (settings.rex_session_rename != null) sources.rex_session_rename = source;
    if (settings.message_background != null) sources.message_background = source;
    if (settings.prompt_history_enabled != null) sources.prompt_history_enabled = source;
    if (settings.experimental_hooks != null) sources.experimental_hooks = source;
    if (settings.statusline_context != null) sources.statusline_context = source;
    if (settings.statusline_session != null) sources.statusline_session = source;
    if (settings.notification_turn_end != null) sources.notification_turn_end = source;
    if (settings.notification_attention_required != null) sources.notification_attention_required = source;
    if (settings.notification_max != null) sources.notification_max = source;
}

const DetailedPermissionSource = enum {
    none,
    user,
    local,
};

const DetailedSettingsMergeState = struct {
    settings: *Settings,
    sources: *ConfigSources,
    permission_sources: *PermissionSourceViews,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    prompt_history_store_allowed: *bool,
};

fn mergeDetailedSettingsLayer(
    alloc: Allocator,
    state: *const DetailedSettingsMergeState,
    value: std.json.Value,
    settings_layer: SettingsLayer,
    diagnostic_layer: ConfigLayer,
    source: ConfigSource,
    permission_source: DetailedPermissionSource,
) !void {
    if (parseSettingsValueForLayer(
        alloc,
        value,
        if (source == .user_workspace) .profile_workspace else settings_layer,
        source != .user_workspace,
    )) |layer_settings| {
        var incoming = layer_settings;
        defer incoming.deinit(alloc);
        incoming.context_limits.retag(switch (source) {
            .user_global => .user_global,
            .user_workspace => .user_workspace,
            else => .compiled_default,
        });
        if (source == .user_workspace) {
            incoming.update_channel = null;
        }
        updateConfigSources(state.sources, incoming, source);
        if (incoming.has_permission_rules) {
            switch (permission_source) {
                .none => {},
                .user => {
                    state.permission_sources.user.deinit(alloc);
                    state.permission_sources.user = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                },
                .local => {
                    state.permission_sources.local.deinit(alloc);
                    state.permission_sources.local = try types.dupePermissionRuleSet(alloc, incoming.permission_rules);
                    state.permission_sources.user_shadowed_by_local = true;
                },
            }
        }
        if (incoming.providers) |providers| {
            try appendProviderWarnings(alloc, state.diagnostics, diagnostic_layer, providers);
        }
        if (incoming.takeShortcutProblem()) |key| {
            errdefer alloc.free(key);
            try state.diagnostics.append(alloc, .{
                .layer = diagnostic_layer,
                .cause = .invalid_shortcuts,
                .setting_key = key,
            });
        }
        try mergeSettings(state.settings, &incoming, alloc);
    } else |err| {
        if (err == error.OutOfMemory) return err;
        if (diagnostic_layer == .user and value == .object) {
            const salvaged = salvageProviderRouting(alloc, state.settings, state.sources, value, if (source == .user_workspace) .profile_workspace else settings_layer, source) catch |salvage_err| switch (salvage_err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidProviderRouting => return err,
            };
            if (salvaged) if (state.settings.providers) |providers| {
                try appendProviderWarnings(alloc, state.diagnostics, diagnostic_layer, providers);
            };
        }
        if (diagnostic_layer == .user and err == error.InvalidModelValue) state.prompt_history_store_allowed.* = false;
        try state.diagnostics.append(alloc, .{
            .layer = diagnostic_layer,
            .cause = diagnosticCauseForParseError(err),
        });
    }
}

fn appendProviderWarnings(
    alloc: Allocator,
    diagnostics: *std.ArrayList(ConfigDiagnostic),
    layer: ConfigLayer,
    providers: configured_provider.Registry,
) Allocator.Error!void {
    for (providers.warnings) |warning| {
        const owned = try alloc.dupe(u8, warning);
        errdefer alloc.free(owned);
        try diagnostics.append(alloc, .{
            .layer = layer,
            .cause = .reserved_provider_id,
            .setting_key = owned,
        });
    }
}

fn diagnosticCauseForParseError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.InvalidModelValue => .invalid_model_id,
        error.RetiredSkillMatchFuzzy => .retired_skill_match_fuzzy,
        error.InvalidContextLimitsType,
        error.UnknownContextLimit,
        error.InvalidContextLimitValue,
        => .invalid_context_limits,
        error.InvalidToolPlacementType,
        error.UnknownToolPlacementTool,
        error.InvalidToolPlacementValue,
        => .invalid_tool_placement,
        error.InvalidSkillSymlinkAuthorities => .invalid_skill_symlink_authorities,
        else => .malformed_settings,
    };
}

fn diagnosticCauseForUserStoreError(err: anyerror) ConfigDiagnosticCause {
    return switch (err) {
        error.DurablePathUnsafe => .durable_path_unsafe,
        error.PrivateStatePermissionsUnsupported => .private_state_permissions_unsupported,
        else => .malformed_settings,
    };
}

pub fn parsePermissionMode(raw: []const u8) ?types.PermissionMode {
    return types.PermissionMode.parse(raw);
}

pub const PermissionModeEnv = union(enum) {
    /// Absent or blank.
    unset,
    mode: types.PermissionMode,
    /// A value that names no mode, which startup refuses
    /// (`types.RefusedEnvOverride.permission_mode`).
    invalid,
};

/// `FX_PERMISSION_MODE`, trimmed. Every reader of the variable goes through
/// it, so the loader refuses exactly the values the session would not use.
pub fn permissionModeEnvOverride() PermissionModeEnv {
    const raw = io_mod.getenv("FX_PERMISSION_MODE") orelse return .unset;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .unset;
    const mode = parsePermissionMode(trimmed) orelse return .invalid;
    return .{ .mode = mode };
}

/// The permission mode a run uses: `FX_PERMISSION_MODE`, else `configured`,
/// the saved mode, else the default. Startup refuses an `FX_PERMISSION_MODE`
/// that names no mode, so only a diagnostic command, such as `fx status` or
/// `fx doctor`, goes past one to the saved mode.
pub fn resolvePermissionMode(configured: ?types.PermissionMode) types.PermissionMode {
    return switch (permissionModeEnvOverride()) {
        .mode => |mode| mode,
        .unset, .invalid => configured orelse default_permission_mode,
    };
}

pub fn parsePermissionAction(raw: []const u8) ?types.PermissionAction {
    if (std.ascii.eqlIgnoreCase(raw, "allow")) return .allow;
    if (std.ascii.eqlIgnoreCase(raw, "ask")) return .ask;
    if (std.ascii.eqlIgnoreCase(raw, "deny")) return .deny;
    return null;
}

pub fn makeAbsolutePath(path_abs: []const u8) !void {
    const zio = io_mod.getIo();
    var root = try std.Io.Dir.openDirAbsolute(zio, "/", .{});
    defer root.close(zio);

    const relative_to_root = std.mem.trimStart(u8, path_abs, "/");
    if (relative_to_root.len == 0) return;
    try root.createDirPath(zio, relative_to_root);
}

pub const AllowlistResetScope = settings_store.AllowlistResetScope;
pub const PermissionMutation = settings_store.PermissionMutation;
pub const PermissionScope = settings_store.PermissionScope;
pub const StatuslineItem = settings_store.StatuslineItem;
pub const UserSettingsPatch = settings_store.UserSettingsPatch;
pub const WorkspaceDirectoryMutation = settings_store.WorkspaceDirectoryMutation;
pub const CommitOutcome = settings_store.CommitOutcome;
pub const LegacyCleanup = settings_store.LegacyCleanup;

pub const CommitFailure = struct {
    err: anyerror,
    cleanup: LegacyCleanup = .{},

    pub fn deinit(self: *CommitFailure, alloc: Allocator) void {
        self.cleanup.deinit(alloc);
        self.* = undefined;
    }
};

pub const CommitAttempt = union(enum) {
    outcome: CommitOutcome,
    failure: CommitFailure,

    pub fn deinit(self: *CommitAttempt, alloc: Allocator) void {
        switch (self.*) {
            .outcome => |*outcome| outcome.deinit(alloc),
            .failure => |*failure| failure.deinit(alloc),
        }
        self.* = undefined;
    }
};

pub fn attemptUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) CommitAttempt {
    const home = io_mod.homeDir() orelse return .{ .failure = .{ .err = error.HomeNotSet } };
    return attemptUserPreferencesInHome(alloc, home, patch);
}

/// Like attemptUserPreferences, for hosts that run with their own home.
pub fn attemptUserPreferencesInHome(
    alloc: Allocator,
    home: []const u8,
    patch: UserSettingsPatch,
) CommitAttempt {
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = .{ .err = err } };
    };
    defer store.deinit(alloc);
    const outcome = store.applyUserPatch(alloc, patch) catch |err| {
        return .{ .failure = .{
            .err = err,
            .cleanup = store.takeFailureCleanup(),
        } };
    };
    return .{ .outcome = outcome };
}

pub fn attemptProjectMcpMutation(
    alloc: Allocator,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) CommitAttempt {
    const home = io_mod.homeDir() orelse return .{ .failure = .{ .err = error.HomeNotSet } };
    return attemptProjectMcpMutationInHome(alloc, home, workspace_root, action);
}

/// Like attemptProjectMcpMutation, for callers and tests with an explicit home.
fn attemptProjectMcpMutationInHome(
    alloc: Allocator,
    home: []const u8,
    workspace_root: []const u8,
    action: project_config.ProjectMcpAction,
) CommitAttempt {
    var store = settings_store.Store.initFromHome(alloc, home, .writable) catch |err| {
        return .{ .failure = .{ .err = err } };
    };
    defer store.deinit(alloc);
    const outcome = store.applyProjectMcpMutation(alloc, .{
        .workspace_root = workspace_root,
        .action = action,
    }) catch |err| return .{ .failure = .{
        .err = err,
        .cleanup = store.takeFailureCleanup(),
    } };
    return .{ .outcome = outcome };
}

pub fn setUserPreferences(
    alloc: Allocator,
    patch: UserSettingsPatch,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyUserPatch(alloc, patch);
}

pub fn mutateWorkspaceDirectory(
    alloc: Allocator,
    mutation: WorkspaceDirectoryMutation,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyWorkspaceDirectoryPatch(alloc, mutation);
}

pub fn mutatePermission(
    alloc: Allocator,
    mutation: PermissionMutation,
) !CommitOutcome {
    const home = io_mod.homeDir() orelse return error.HomeNotSet;
    var store = try settings_store.Store.initFromHome(alloc, home, .writable);
    defer store.deinit(alloc);
    return store.applyPermissionPatch(alloc, mutation);
}

pub fn addPermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
    action: types.PermissionAction,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .add = .{
            .category = category,
            .pattern = pattern,
            .action = action,
        } },
    });
}

pub fn removePermissionRule(
    alloc: Allocator,
    scope: PermissionScope,
    workspace_root: ?[]const u8,
    category: []const u8,
    pattern: []const u8,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = scope,
        .workspace_root = workspace_root,
        .patch = .{ .remove = .{
            .category = category,
            .pattern = pattern,
        } },
    });
}

pub fn removeAllowlistRules(
    alloc: Allocator,
    permission_scope: PermissionScope,
    workspace_root: ?[]const u8,
    reset_scope: AllowlistResetScope,
) !CommitOutcome {
    return mutatePermission(alloc, .{
        .scope = permission_scope,
        .workspace_root = workspace_root,
        .patch = .{ .reset = reset_scope },
    });
}

fn discoverPathsWithOptionalHome(alloc: Allocator, home_dir: ?[]const u8, workspace_root: []const u8) !Paths {
    const trimmed_workspace = normalizeWorkspaceRoot(workspace_root);
    if (trimmed_workspace.len == 0) return error.InvalidWorkspaceRoot;

    var paths: Paths = .{
        .workspace_settings = undefined,
        .workspace_root = try alloc.dupe(u8, trimmed_workspace),
    };
    errdefer alloc.free(paths.workspace_root);

    if (home_dir) |home| {
        paths.home_dir = try alloc.dupe(u8, home);
        errdefer alloc.free(paths.home_dir.?);

        paths.home_fx_dir = try profile_paths.rootDir(alloc, home);
        errdefer alloc.free(paths.home_fx_dir.?);

        paths.user_settings = try profile_paths.settingsPath(alloc, home);
        errdefer alloc.free(paths.user_settings.?);

        paths.sessions_dir = try profile_paths.sessionsDir(alloc, home);
        errdefer alloc.free(paths.sessions_dir.?);
    }

    paths.workspace_settings = try std.Io.Dir.path.join(alloc, &.{ trimmed_workspace, ".fx.json" });
    errdefer alloc.free(paths.workspace_settings);

    return paths;
}

pub fn loadMergedSettingsFromPaths(alloc: Allocator, paths: Paths) !Settings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (user_text) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;

        try mergeSettingsFile(&settings, alloc, paths.workspace_settings);
        try mergeProfileSettingsFromValue(&settings, alloc, parsed.value, paths.workspace_root);
    } else {
        try mergeSettingsFile(&settings, alloc, paths.workspace_settings);
    }

    if (comptime !build_options.libfx) {
        const mods_root = try modsDirFromPaths(alloc, paths);
        defer if (mods_root) |path| alloc.free(path);
        settings.providers = try mergeProfileAndModProviders(alloc, settings.providers, mods_root, null);
    }
    try resolve_provider_selection(&settings);
    return settings;
}

fn loadProfileSettingsFromPaths(alloc: Allocator, paths: Paths) !Settings {
    var settings = Settings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (user_text) |text| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidSettingsShape;

        try mergeProfileSettingsFromValue(&settings, alloc, parsed.value, paths.workspace_root);
    }
    // Callers read only the sandbox keys, so the provider is left unbound: binding
    // it needs the mods' connections, and a failed bind must not refuse remote runs.
    return settings;
}

fn mergeProfileSettingsFromValue(
    settings: *Settings,
    alloc: Allocator,
    value: std.json.Value,
    workspace_root: []const u8,
) !void {
    var user_settings = try parseSettingsValueForLayer(alloc, value, .profile, true);
    defer user_settings.deinit(alloc);
    user_settings.context_limits.retag(.user_global);
    try mergeSettings(settings, &user_settings, alloc);
    try mergeWorkspaceOverridesFromValue(settings, alloc, value, workspace_root);
}

pub fn loadStartupStatusSettingsFromPaths(alloc: Allocator, paths: Paths) !StartupStatusSettings {
    return loadStartupStatusSettingsFromPathsFast(alloc, paths) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var settings = try loadMergedSettingsFromPaths(alloc, paths);
            defer settings.deinit(alloc);
            return startupStatusSettingsFromSettings(alloc, settings);
        },
    };
}

fn loadStartupStatusSettingsFromPathsFast(alloc: Allocator, paths: Paths) !StartupStatusSettings {
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    const user_text = try readOptionalUserSettingsFile(alloc, paths);
    defer if (user_text) |owned| alloc.free(owned);

    if (try readOptionalFile(alloc, paths.workspace_settings)) |workspace_text| {
        defer alloc.free(workspace_text);
        var workspace_settings = try parseStartupStatusSettingsJson(alloc, workspace_text, null, .project);
        defer workspace_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
    }

    if (user_text) |text| {
        var user_settings = try parseStartupStatusSettingsJson(alloc, text, null, .profile);
        defer user_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &user_settings, alloc);
    }

    if (user_text) |text| {
        var override_settings = try parseStartupStatusSettingsJson(alloc, text, paths.workspace_root, .profile);
        defer override_settings.deinit(alloc);
        mergeStartupStatusSettings(&settings, &override_settings, alloc);
    }

    return settings;
}

fn readOptionalUserSettingsFile(alloc: Allocator, paths: Paths) !?[]u8 {
    if (paths.home_dir) |home| {
        var store = try settings_store.Store.initFromHome(alloc, home, .read_only);
        defer store.deinit(alloc);
        var primary = try store.loadPrimary(alloc);
        errdefer primary.deinit(alloc);
        return switch (primary) {
            .absent => null,
            .valid => |bytes| blk: {
                primary = .absent;
                break :blk bytes;
            },
            .invalid => error.InvalidSettingsFormat,
            .oversized => error.StreamTooLong,
        };
    }
    if (paths.user_settings) |path| return try readOptionalFile(alloc, path);
    return null;
}

fn startupStatusSettingsFromSettings(alloc: Allocator, settings: Settings) !StartupStatusSettings {
    return .{
        .model = if (settings.models.get(.gateway)) |model| try alloc.dupe(u8, model) else null,
        .permission_mode = settings.permission_mode,
        .max_agent_steps = settings.max_agent_steps,
    };
}

fn mergeStartupStatusSettings(target: *StartupStatusSettings, incoming: *StartupStatusSettings, alloc: Allocator) void {
    if (incoming.model) |value| {
        if (target.model) |current| alloc.free(current);
        target.model = value;
        incoming.model = null;
    }
    if (incoming.permission_mode) |value| target.permission_mode = value;
    if (incoming.max_agent_steps) |value| target.max_agent_steps = value;
}

fn mergeWorkspaceOverridesFromValue(target: *Settings, alloc: Allocator, root_value: std.json.Value, workspace_root: []const u8) !void {
    if (root_value != .object) return error.InvalidSettingsShape;

    const workspaces_val = root_value.object.get("workspaces") orelse return;
    if (workspaces_val != .object) return;

    const override_val = workspaces_val.object.get(workspace_root) orelse return;
    if (override_val != .object) return;

    var override_settings = try parseSettingsValueForLayer(alloc, override_val, .profile_workspace, false);
    defer override_settings.deinit(alloc);
    override_settings.update_channel = null;
    override_settings.context_limits.retag(.user_workspace);
    try mergeSettings(target, &override_settings, alloc);
}

fn mergeSettingsFile(target: *Settings, alloc: Allocator, path: []const u8) !void {
    const bytes = (try readOptionalFile(alloc, path)) orelse return;
    defer alloc.free(bytes);

    var parsed = try parseSettingsJsonForLayer(alloc, bytes, .project);
    defer parsed.deinit(alloc);
    try mergeSettings(target, &parsed, alloc);
}

fn readOptionalFile(alloc: Allocator, path: []const u8) !?[]u8 {
    var file = io_mod.openExistingRegularFile(
        std.Io.Dir.cwd(),
        path,
        .read_only,
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer file.close(io_mod.getIo());

    const stat = try file.stat(io_mod.getIo());
    if (stat.kind != .file or stat.size > max_settings_bytes) return error.StreamTooLong;
    return try io_mod.readFileToEnd(alloc, &file, max_settings_bytes + 1);
}

/// One `--config key=value` for a single run, with the value already checked
/// and in settings-file form. The key is dotted, such as `status_line.context`.
pub const SettingOverride = struct {
    key: []const u8,
    value: std.json.Value,
};

/// The `FX_*` overrides the loader applies to merged settings:
/// `FX_PROVIDER_ORDER`, `FX_PROVIDER_STRICT`, and `FX_REVIEW_MODEL`. They beat
/// every settings layer, including `fx ask --config`, so
/// `applySettingOverrides` runs them again after its merge. A value fx cannot
/// use never applies; the set it returns names each one, and the loader
/// records it for startup to refuse.
fn applyEnvSettingOverrides(alloc: Allocator, settings: *Settings) !std.EnumSet(types.RefusedEnvOverride) {
    var refused: std.EnumSet(types.RefusedEnvOverride) = .empty;
    if (io_mod.getenv("FX_PROVIDER_ORDER")) |order_override| {
        switch (try provider_order.parse(alloc, order_override)) {
            .unset => {},
            .list => |order| {
                if (settings.provider_order) |old| provider_order.free(alloc, old);
                settings.provider_order = order;
            },
            .invalid => {
                debug_trace.logf("config", "refusing invalid FX_PROVIDER_ORDER value", .{});
                refused.insert(.provider_order);
            },
        }
    }
    if (io_mod.getenv("FX_PROVIDER_STRICT")) |strict_override| {
        const trimmed = std.mem.trim(u8, strict_override, " \t\r\n");
        if (parseEnvBool(trimmed)) |strict| {
            settings.provider_strict = strict;
        } else if (trimmed.len > 0) {
            debug_trace.logf("config", "refusing invalid FX_PROVIDER_STRICT value", .{});
            refused.insert(.provider_strict);
        }
    }
    if (io_mod.getenv("FX_REVIEW_MODEL")) |review_override| {
        const trimmed = std.mem.trim(u8, review_override, " \t\r\n");
        if (trimmed.len > 0) {
            if (settings_store.validateModel(trimmed)) |_| {
                if (settings.review_model) |old| alloc.free(old);
                settings.review_model = try alloc.dupe(u8, trimmed);
            } else |_| {
                debug_trace.logf("config", "refusing invalid FX_REVIEW_MODEL value", .{});
                refused.insert(.review_model);
            }
        }
    }
    return refused;
}

/// Applies one run's `--config` values as the top settings layer, above every
/// settings file. Flags and FX_* variables are resolved later, so they still
/// win, as they do over the files. A later override for a key replaces an
/// earlier one. Nothing is saved.
pub fn applySettingOverrides(alloc: Allocator, settings: *Settings, overrides: []const SettingOverride) !void {
    if (overrides.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    const scratch = arena.allocator();

    var root: std.json.ObjectMap = .empty;
    for (overrides) |override| {
        const dot = std.mem.findScalar(u8, override.key, '.') orelse {
            try root.put(scratch, override.key, override.value);
            continue;
        };
        const parent = try root.getOrPut(scratch, override.key[0..dot]);
        if (!parent.found_existing or parent.value_ptr.* != .object) parent.value_ptr.* = .{ .object = .empty };
        try parent.value_ptr.object.put(scratch, override.key[dot + 1 ..], override.value);
    }

    var incoming = try parseSettingsValueForLayer(alloc, .{ .object = root }, .profile, true);
    defer incoming.deinit(alloc);
    try mergeSettings(settings, &incoming, alloc);
    // Like git's GIT_* variables over -c, an FX_* override still wins. The
    // loader recorded any value it refused, which never applies.
    _ = try applyEnvSettingOverrides(alloc, settings);
}

/// Reads and parses one settings file for inspection, such as `fx doctor`'s
/// unknown-key check, with the same size limit as loading. Null when the file
/// is absent. Caller deinits the result, which owns all of its strings.
pub fn readSettingsFileJson(alloc: Allocator, path: []const u8) !?std.json.Parsed(std.json.Value) {
    const bytes = try readOptionalFile(alloc, path) orelse return null;
    defer alloc.free(bytes);
    return try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .allocate = .alloc_always });
}

fn parseSettingsJsonForLayer(alloc: Allocator, json_text: []const u8, layer: SettingsLayer) !Settings {
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
    defer parsed.deinit();
    return parseSettingsValueForLayer(alloc, parsed.value, layer, true);
}

const JsonStringToken = struct {
    text: []const u8,
    owned: ?[]u8 = null,

    fn deinit(self: JsonStringToken, alloc: Allocator) void {
        if (self.owned) |value| alloc.free(value);
    }
};

const SettingsLayer = enum {
    profile,
    profile_workspace,
    project,
};

fn parseStartupStatusSettingsJson(
    alloc: Allocator,
    json_text: []const u8,
    target_workspace: ?[]const u8,
    layer: SettingsLayer,
) !StartupStatusSettings {
    var scanner = std.json.Scanner.initCompleteInput(alloc, json_text);
    defer scanner.deinit();

    var settings = try parseStartupStatusObject(&scanner, alloc, target_workspace, layer);
    errdefer settings.deinit(alloc);
    try expectConfigJsonToken(try scanner.next(), .end_of_document);
    return settings;
}

fn parseStartupStatusObject(
    scanner: *std.json.Scanner,
    alloc: Allocator,
    target_workspace: ?[]const u8,
    layer: SettingsLayer,
) anyerror!StartupStatusSettings {
    try expectConfigJsonToken(try scanner.next(), .object_begin);
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        switch (token) {
            .object_end => return settings,
            .string, .allocated_string => {
                const key = try configJsonStringFromToken(token);
                defer key.deinit(alloc);

                if (target_workspace) |workspace| {
                    if (std.mem.eql(u8, key.text, "workspaces")) {
                        var workspace_settings = try parseStartupStatusWorkspaceOverrides(scanner, alloc, workspace);
                        defer workspace_settings.deinit(alloc);
                        mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
                    } else {
                        try scanner.skipValue();
                    }
                } else if (layer == .profile and std.mem.eql(u8, key.text, "model")) {
                    try readStartupStatusModel(scanner, alloc, &settings);
                } else if (layer == .profile and std.mem.eql(u8, key.text, "permission_mode")) {
                    settings.permission_mode = try readStartupStatusPermissionMode(scanner);
                } else if (std.mem.eql(u8, key.text, "max_agent_steps")) {
                    settings.max_agent_steps = try readStartupStatusUsize(scanner);
                } else {
                    try scanner.skipValue();
                }
            },
            else => {
                freeConfigJsonToken(alloc, token);
                return error.InvalidSettingsShape;
            },
        }
    }
}

fn parseStartupStatusWorkspaceOverrides(scanner: *std.json.Scanner, alloc: Allocator, target_workspace: []const u8) anyerror!StartupStatusSettings {
    try expectConfigJsonToken(try scanner.next(), .object_begin);
    var settings = StartupStatusSettings{};
    errdefer settings.deinit(alloc);

    while (true) {
        const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
        switch (token) {
            .object_end => return settings,
            .string, .allocated_string => {
                const key = try configJsonStringFromToken(token);
                defer key.deinit(alloc);

                if (std.mem.eql(u8, key.text, target_workspace)) {
                    var workspace_settings = try parseStartupStatusObject(scanner, alloc, null, .profile);
                    defer workspace_settings.deinit(alloc);
                    mergeStartupStatusSettings(&settings, &workspace_settings, alloc);
                } else {
                    try scanner.skipValue();
                }
            },
            else => {
                freeConfigJsonToken(alloc, token);
                return error.InvalidSettingsShape;
            },
        }
    }
}

fn readStartupStatusModel(scanner: *std.json.Scanner, alloc: Allocator, settings: *StartupStatusSettings) !void {
    const token = try scanner.nextAlloc(alloc, .alloc_if_needed);
    switch (token) {
        .string, .allocated_string => {
            const value = try configJsonStringFromToken(token);
            defer value.deinit(alloc);
            const trimmed = std.mem.trim(u8, value.text, " \t\r\n");
            if (trimmed.len == 0) return;
            const owned = try alloc.dupe(u8, trimmed);
            if (settings.model) |current| alloc.free(current);
            settings.model = owned;
        },
        else => {
            freeConfigJsonToken(alloc, token);
            return error.InvalidModelType;
        },
    }
}

fn readStartupStatusPermissionMode(scanner: *std.json.Scanner) !types.PermissionMode {
    const token = try scanner.next();
    switch (token) {
        .string => |value| return parsePermissionMode(value) orelse error.InvalidPermissionMode,
        else => return error.InvalidPermissionModeType,
    }
}

fn readStartupStatusUsize(scanner: *std.json.Scanner) !usize {
    const token = try scanner.next();
    switch (token) {
        .number => |raw| return std.fmt.parseUnsigned(usize, raw, 10) catch error.InvalidMaxAgentStepsValue,
        else => return error.InvalidMaxAgentStepsType,
    }
}

fn configJsonStringFromToken(token: std.json.Token) !JsonStringToken {
    return switch (token) {
        .string => |text| .{ .text = text },
        .allocated_string => |text| .{ .text = text, .owned = text },
        else => error.InvalidSettingsShape,
    };
}

fn freeConfigJsonToken(alloc: Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_string => |text| alloc.free(text),
        .allocated_number => |text| alloc.free(text),
        else => {},
    }
}

fn expectConfigJsonToken(token: std.json.Token, comptime expected: std.json.TokenType) !void {
    const actual: std.json.TokenType = switch (token) {
        .object_begin => .object_begin,
        .object_end => .object_end,
        .array_begin => .array_begin,
        .array_end => .array_end,
        .true => .true,
        .false => .false,
        .null => .null,
        .number, .partial_number, .allocated_number => .number,
        .string, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4, .allocated_string => .string,
        .end_of_document => .end_of_document,
    };
    if (actual != expected) return error.InvalidSettingsShape;
}

fn parseSettingsValueForLayer(
    alloc: Allocator,
    root: std.json.Value,
    layer: SettingsLayer,
    parse_workspace_statusline: bool,
) !Settings {
    if (root != .object) return error.InvalidSettingsShape;

    var settings = Settings{};
    errdefer settings.deinit(alloc);

    if (layer == .profile) {
        if (root.object.get("providers")) |value| settings.providers = try configured_provider.Registry.parse(alloc, value);
        if (root.object.get("shortcuts")) |value| try parseShortcutsSetting(alloc, &settings, value);
    }
    if (layer != .project) try parseProfileOnlyFields(
        &settings,
        alloc,
        root,
        parse_workspace_statusline,
    );
    try parseProjectSafeFields(&settings, alloc, root);

    return settings;
}

fn parseProfileOnlyFields(
    settings: *Settings,
    alloc: Allocator,
    root: std.json.Value,
    parse_workspace_statusline: bool,
) !void {
    if (root.object.contains("skill_match_fuzzy")) return error.RetiredSkillMatchFuzzy;
    if (root.object.get("auto_compact_percent")) |value| {
        if (value != .integer) return error.InvalidAutoCompactPercentType;
        if (value.integer < 0 or !compactor.isValidPercent(@intCast(value.integer))) return error.InvalidAutoCompactPercentValue;
        settings.auto_compact_percent = @intCast(value.integer);
    }
    if (root.object.get("model")) |model_value| {
        const value = model_value;
        if (value != .string) return error.InvalidModelType;
        settings_store.validateModel(value.string) catch return error.InvalidModelValue;
        try settings.models.putCopy(alloc, .gateway, value.string);
    }

    if (root.object.get("provider")) |provider_value| {
        if (provider_value != .string) return error.InvalidProviderType;
        settings.provider = model_provider.parse(provider_value.string) orelse
            return error.InvalidProviderValue;
    }

    if (root.object.get("codex_model")) |model_value| {
        if (model_value != .string) return error.InvalidCodexModelType;
        settings_store.validateModel(model_value.string) catch return error.InvalidCodexModelValue;
        try settings.models.putCopy(alloc, .codex, model_value.string);
    }

    if (root.object.get("grok_model")) |model_value| {
        if (model_value != .string) return error.InvalidGrokModelType;
        settings_store.validateModel(model_value.string) catch return error.InvalidGrokModelValue;
        try settings.models.putCopy(alloc, .grok, model_value.string);
    }

    if (root.object.get("models")) |models_value| {
        if (models_value != .object) return error.InvalidModelType;
        var iterator = models_value.object.iterator();
        while (iterator.next()) |entry| {
            const provider = model_provider.parse(entry.key_ptr.*) orelse return error.InvalidProviderValue;
            const model_value = entry.value_ptr.*;
            if (model_value != .string) return error.InvalidModelType;
            settings_store.validateModel(model_value.string) catch return error.InvalidModelValue;
            try settings.models.putCopy(alloc, provider, model_value.string);
        }
    }

    if (root.object.get("permission_mode")) |permission_mode_value| {
        const value = permission_mode_value;
        if (value != .string) return error.InvalidPermissionModeType;
        settings.permission_mode = parsePermissionMode(value.string) orelse return error.InvalidPermissionMode;
    }

    if (root.object.get("credential_source")) |credential_source_value| {
        if (credential_source_value != .string) return error.InvalidCredentialSourceType;
        settings.credential_source = types.parseCredentialSource(credential_source_value.string) orelse
            return error.InvalidCredentialSource;
    }

    if (root.object.get("yolo_acknowledged")) |acknowledged_value| {
        if (acknowledged_value != .bool) return error.InvalidYoloAcknowledgedType;
        settings.yolo_acknowledged = acknowledged_value.bool;
    }

    if (root.object.get("context_limits")) |context_limits_value| {
        settings.context_limits = try context_limits.parseJsonObject(context_limits_value);
    }

    if (root.object.get("tool_placement")) |tool_placement_value| {
        settings.tool_placement = try tool_placement.parseJsonObject(tool_placement_value);
    }

    if (root.object.get("first_call_tool_choice")) |first_call_tool_choice_value| {
        const value = first_call_tool_choice_value;
        if (value != .string) return error.InvalidFirstCallToolChoiceType;
        const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
        if (types.ToolChoice.parse(trimmed)) |choice| {
            settings.first_call_tool_choice = choice;
        } else if (trimmed.len > 0) {
            debug_trace.logf("core", "ignoring invalid first_call_tool_choice value={s}", .{trimmed});
        }
    }

    if (root.object.get("review_model")) |review_model_value| {
        const value = review_model_value;
        if (value != .string) return error.InvalidReviewModelType;
        const trimmed = std.mem.trim(u8, value.string, " \t\r\n");
        if (trimmed.len > 0) {
            settings_store.validateModel(trimmed) catch {
                debug_trace.logf("core", "ignoring invalid review_model value", .{});
                return error.InvalidReviewModelValue;
            };
            settings.review_model = try alloc.dupe(u8, trimmed);
        }
    }

    if (root.object.get("sandbox_team")) |value| {
        if (value != .string) return error.InvalidSandboxTeamType;
        if (!settings_keys.fitsText(.resource_name, value.string)) return error.InvalidSandboxTeamValue;
        settings.sandbox_team = try alloc.dupe(u8, value.string);
    }

    if (root.object.get("sandbox_project")) |value| {
        if (value != .string) return error.InvalidSandboxProjectType;
        if (!settings_keys.fitsText(.resource_name, value.string)) return error.InvalidSandboxProjectValue;
        settings.sandbox_project = try alloc.dupe(u8, value.string);
    }

    if (root.object.get("fast_mode")) |fast_mode_value| {
        const value = fast_mode_value;
        if (value != .bool) return error.InvalidFastModeType;
        settings.fast_mode = value.bool;
    }

    if (root.object.get("ultrafast_mode")) |ultrafast_mode_value| {
        const value = ultrafast_mode_value;
        if (value != .bool) return error.InvalidUltrafastModeType;
        settings.ultrafast_mode = value.bool;
    }

    if (root.object.get("fast_mode_model_bound")) |bound_value| {
        if (bound_value != .bool) return error.InvalidFastModeBindingType;
        settings.fast_mode_model_bound = bound_value.bool;
    }

    if (root.object.get("slash_menu_categories")) |slash_menu_categories_value| {
        const value = slash_menu_categories_value;
        if (value != .bool) return error.InvalidSlashMenuCategoriesType;
        settings.slash_menu_categories = value.bool;
    }

    if (root.object.get("collapse_tool_calls")) |collapse_tool_calls_value| {
        const value = collapse_tool_calls_value;
        if (value != .bool) return error.InvalidCollapseToolCallsType;
        settings.collapse_tool_calls = value.bool;
    }

    if (root.object.get("session_titles")) |session_titles_value| {
        const value = session_titles_value;
        if (value != .bool) return error.InvalidSessionTitlesType;
        settings.session_titles = value.bool;
    }

    if (root.object.get("cache_warming")) |value| {
        if (value != .bool) return error.InvalidCacheWarmingType;
        settings.cache_warming = value.bool;
    }

    if (root.object.get("rex_session_rename")) |value| {
        if (value != .bool) return error.InvalidRexSessionRenameType;
        settings.rex_session_rename = value.bool;
    }

    if (root.object.get("message_background")) |value| {
        if (value != .bool) return error.InvalidMessageBackgroundType;
        settings.message_background = value.bool;
    }

    if (root.object.get("auto_upgrade")) |auto_upgrade_value| {
        const value = auto_upgrade_value;
        if (value != .bool) return error.InvalidAutoUpgradeType;
        settings.auto_upgrade = value.bool;
    }

    if (root.object.get("rex_resume_rule")) |value| {
        if (value != .bool) return error.InvalidRexResumeRuleType;
        settings.rex_resume_rule = value.bool;
    }

    if (root.object.get("update_channel")) |update_channel_value| {
        const value = update_channel_value;
        if (value != .string) return error.InvalidUpdateChannelType;
        settings.update_channel = update_target.Channel.parse(value.string) orelse
            return error.InvalidUpdateChannelValue;
    }

    if (root.object.get("theme")) |theme_value| {
        const value = theme_value;
        if (value != .string) return error.InvalidThemeType;
        if (value.string.len > 0) settings.theme = try alloc.dupe(u8, value.string);
    }

    if (root.object.get("skill_symlink_authorities")) |value| {
        const paths = try parseSkillSymlinkAuthorities(alloc, value);
        if (settings.skill_symlink_authorities) |old| freeStringSlice(alloc, old);
        settings.skill_symlink_authorities = paths;
    }

    if (root.object.get("prompt_history")) |prompt_history_value| {
        if (prompt_history_value != .object) return error.InvalidPromptHistoryType;
        if (prompt_history_value.object.get("enabled")) |enabled| {
            if (enabled != .bool) return error.InvalidPromptHistoryEnabledType;
            settings.prompt_history_enabled = enabled.bool;
        }
    }

    if (root.object.get("experimental")) |experimental_value| {
        if (experimental_value != .object) return error.InvalidExperimentalType;
        if (experimental_value.object.get("hooks")) |hooks_value| {
            if (hooks_value != .bool) return error.InvalidExperimentalHooksType;
            settings.experimental_hooks = hooks_value.bool;
        }
    }

    if (root.object.get("effort")) |effort_value| {
        const value = effort_value;
        switch (value) {
            .string => |raw| settings.effort = types.ReasoningEffort.parse(raw) orelse return error.InvalidEffortValue,
            .null => settings.effort = .auto,
            else => return error.InvalidEffortType,
        }
    }

    // `status_line` and `sound` are read as they are saved. A value that isn't
    // an object is ignored, as fx ignores any key it doesn't use.
    if (root.object.get("status_line")) |value| {
        if (value != .object) {
            debug_trace.logf("config", "ignoring status_line: not an object", .{});
        } else {
            if (value.object.get("context")) |v| {
                if (v != .bool) return error.InvalidStatusLineContextType;
                settings.statusline_context = v.bool;
            }
            if (value.object.get("session")) |v| {
                if (v != .bool) return error.InvalidStatusLineSessionType;
                settings.statusline_session = v.bool;
            }
            if (parse_workspace_statusline) {
                if (value.object.get("workspace")) |v| {
                    if (v != .bool) return error.InvalidStatusLineWorkspaceType;
                    settings.statusline_workspace = v.bool;
                }
            }
        }
    }

    if (root.object.get("sound")) |sound_value| {
        if (sound_value != .object) {
            debug_trace.logf("config", "ignoring sound: not an object", .{});
        } else {
            if (sound_value.object.get("turn_end")) |value| {
                if (value != .bool) return error.InvalidNotificationTurnEndType;
                settings.notification_turn_end = value.bool;
            }
            if (sound_value.object.get("attention_required")) |value| {
                if (value != .bool) return error.InvalidNotificationAttentionRequiredType;
                settings.notification_attention_required = value.bool;
            }
            if (sound_value.object.get("max")) |value| {
                if (value != .bool) return error.InvalidNotificationMaxType;
                settings.notification_max = value.bool;
            }
        }
    }

    if (root.object.get("experimental")) |experimental_value| {
        if (experimental_value != .object) {
            debug_trace.logf("config", "ignoring experimental: not an object", .{});
        } else {
            if (experimental_value.object.get("workspace_capture")) |value| {
                if (value != .bool) return error.InvalidExperimentalWorkspaceCaptureType;
                settings.experimental_workspace_capture = value.bool;
            }
            if (experimental_value.object.get("sandbox_execution")) |value| {
                if (value != .bool) return error.InvalidExperimentalSandboxExecutionType;
                settings.experimental_sandbox_execution = value.bool;
            }
            // The browser build has no monitor tool, so it reads no such setting.
            if (comptime !host_target.is_wasm) {
                if (experimental_value.object.get("monitor")) |value| {
                    if (value != .bool) return error.InvalidExperimentalMonitorType;
                    settings.experimental_monitor = value.bool;
                }
            }
        }
    }

    if (root.object.get("permission")) |permission_value| {
        const value = permission_value;
        settings.permission_rules.deinit(alloc);
        settings.permission_rules = try parsePermissionConfig(alloc, value);
        settings.has_permission_rules = true;
    }
}

/// Parses `skill_symlink_authorities` into caller-owned path copies. Every
/// entry must be an absolute path without `..` components so a typo cannot
/// silently widen or narrow the directories skills may resolve into.
fn parseSkillSymlinkAuthorities(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.InvalidSkillSymlinkAuthorities;
    const items = value.array.items;
    if (items.len > max_skill_symlink_authorities) return error.InvalidSkillSymlinkAuthorities;
    for (items) |item| {
        if (item != .string or
            !std.Io.Dir.path.isAbsolute(item.string) or
            pathHasDotDotComponent(item.string))
        {
            return error.InvalidSkillSymlinkAuthorities;
        }
    }
    const paths = try alloc.alloc([]u8, items.len);
    var filled: usize = 0;
    errdefer {
        for (paths[0..filled]) |path| alloc.free(path);
        alloc.free(paths);
    }
    for (items) |item| {
        paths[filled] = try alloc.dupe(u8, item.string);
        filled += 1;
    }
    return paths;
}

fn pathHasDotDotComponent(path: []const u8) bool {
    var it = std.Io.Dir.path.componentIterator(path);
    while (it.next()) |component| {
        if (std.mem.eql(u8, component.name, "..")) return true;
    }
    return false;
}

const max_shortcut_problem_bytes = 48;

/// Parses the profile's `shortcuts`. A bad entry leaves the map unset and
/// records the field that failed; the rest of the profile still loads.
fn parseShortcutsSetting(alloc: Allocator, settings: *Settings, value: std.json.Value) !void {
    var problem: shortcut_rules.Problem = .{};
    shortcut_rules.validateJsonObjectChecked(value, &problem, builtin_commands.shortcutMayBind) catch {
        settings.shortcut_problem = try shortcutProblemKey(alloc, problem);
        return;
    };
    const stored = try alloc.create(shortcut_rules.Map);
    errdefer alloc.destroy(stored);
    try shortcut_rules.parseJsonObjectInto(value, builtin_commands.shortcutMayBind, stored);
    settings.shortcuts = stored;
}

/// `shortcuts`, `shortcuts.<chord>`, or `shortcuts.<chord>.<field>`, with the
/// user's text bounded and made printable so it can't write control bytes. A
/// reserved chord or a refused command adds its reason after `; `.
fn shortcutProblemKey(alloc: Allocator, problem: shortcut_rules.Problem) ![]u8 {
    var chord_buffer: [max_shortcut_problem_bytes]u8 = undefined;
    var field_buffer: [max_shortcut_problem_bytes]u8 = undefined;
    const chord = printableInto(&chord_buffer, problem.chord);
    const field = printableInto(&field_buffer, problem.field);
    if (chord.len == 0) return alloc.dupe(u8, "shortcuts");
    var reason_buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    if (shortcut_rules.problemReason(problem, &reason_buffer)) |reason| {
        return alloc.print("shortcuts.{s}; {s}", .{ chord, reason });
    }
    if (field.len == 0) return alloc.print("shortcuts.{s}", .{chord});
    return alloc.print("shortcuts.{s}.{s}", .{ chord, field });
}

fn printableInto(buffer: []u8, text: []const u8) []u8 {
    const len = @min(buffer.len, text.len);
    for (text[0..len], buffer[0..len]) |byte, *out| out.* = if (std.ascii.isPrint(byte)) byte else '?';
    return buffer[0..len];
}

fn parseProjectSafeFields(settings: *Settings, alloc: Allocator, root: std.json.Value) !void {
    if (root.object.get("provider_order")) |order_value| {
        // An empty array explicitly clears an inherited routing list.
        if (!provider_order.checkJson(order_value)) return error.InvalidProviderOrderValue;
        const items = order_value.array.items;
        var order = try alloc.alloc([]const u8, items.len);
        errdefer alloc.free(order);
        var filled: usize = 0;
        errdefer for (order[0..filled]) |slug| alloc.free(@constCast(slug));
        for (items, 0..) |item, index| {
            order[index] = try alloc.dupe(u8, item.string);
            filled += 1;
        }
        if (settings.provider_order) |old| {
            for (old) |slug| alloc.free(@constCast(slug));
            alloc.free(old);
        }
        settings.provider_order = order;
    }

    if (root.object.get("provider_strict")) |strict_value| {
        if (strict_value != .bool) return error.InvalidProviderStrictType;
        settings.provider_strict = strict_value.bool;
    }

    if (root.object.get("max_agent_steps")) |max_agent_steps_value| {
        const value = max_agent_steps_value;
        if (value != .integer) return error.InvalidMaxAgentStepsType;
        if (value.integer < 0) return error.InvalidMaxAgentStepsValue;
        settings.max_agent_steps = std.math.cast(usize, value.integer) orelse return error.InvalidMaxAgentStepsValue;
    }

    if (root.object.get("max_tool_result_bytes")) |max_tool_result_bytes_value| {
        const value = max_tool_result_bytes_value;
        if (value != .integer) return error.InvalidMaxToolResultBytesType;
        if (value.integer < @as(i64, @intCast(tool_result_limits.min_configured_tool_result_bytes))) return error.InvalidMaxToolResultBytesValue;
        settings.max_tool_result_bytes = std.math.cast(usize, value.integer) orelse return error.InvalidMaxToolResultBytesValue;
    }

    if (root.object.get("context")) |context_value| {
        const value = context_value;
        if (value != .bool) return error.InvalidContextType;
        settings.context = value.bool;
    }
}

fn mergeSettings(target: *Settings, incoming: *Settings, alloc: Allocator) !void {
    try target.models.mergeOwnedFrom(alloc, &incoming.models);
    if (incoming.providers) |providers| {
        if (target.providers) |*old| old.deinit(alloc);
        target.providers = providers;
        incoming.providers = null;
    }
    if (incoming.provider) |value| target.provider = value;
    if (incoming.permission_mode) |value| target.permission_mode = value;
    if (incoming.credential_source) |value| target.credential_source = value;
    if (incoming.yolo_acknowledged) |value| target.yolo_acknowledged = value;
    if (incoming.max_agent_steps) |value| target.max_agent_steps = value;
    if (incoming.max_tool_result_bytes) |value| target.max_tool_result_bytes = value;
    if (incoming.auto_compact_percent) |value| target.auto_compact_percent = value;
    target.context_limits.merge(incoming.context_limits);
    target.tool_placement.merge(incoming.tool_placement);
    if (incoming.shortcuts) |value| {
        if (target.shortcuts) |old| alloc.destroy(old);
        target.shortcuts = value;
        incoming.shortcuts = null;
    }
    if (incoming.first_call_tool_choice) |value| target.first_call_tool_choice = value;
    if (incoming.context) |value| target.context = value;
    if (incoming.fast_mode) |value| target.fast_mode = value;
    if (incoming.ultrafast_mode) |value| target.ultrafast_mode = value;
    if (incoming.fast_mode_model_bound) |value| target.fast_mode_model_bound = value;
    if (incoming.provider_order) |value| {
        if (target.provider_order) |old| {
            for (old) |slug| alloc.free(@constCast(slug));
            alloc.free(old);
        }
        target.provider_order = value;
        incoming.provider_order = null;
    }
    if (incoming.provider_strict) |value| target.provider_strict = value;
    if (incoming.slash_menu_categories) |value| target.slash_menu_categories = value;
    if (incoming.collapse_tool_calls) |value| target.collapse_tool_calls = value;
    if (incoming.session_titles) |value| target.session_titles = value;
    if (incoming.cache_warming) |value| target.cache_warming = value;
    if (incoming.rex_session_rename) |value| target.rex_session_rename = value;
    if (incoming.message_background) |value| target.message_background = value;
    if (incoming.auto_upgrade) |value| target.auto_upgrade = value;
    if (incoming.rex_resume_rule) |value| target.rex_resume_rule = value;
    if (incoming.update_channel) |value| target.update_channel = value;
    if (incoming.theme) |value| {
        if (target.theme) |old| alloc.free(old);
        target.theme = value;
        incoming.theme = null;
    }
    if (incoming.skill_symlink_authorities) |value| {
        if (target.skill_symlink_authorities) |old| freeStringSlice(alloc, old);
        target.skill_symlink_authorities = value;
        incoming.skill_symlink_authorities = null;
    }
    if (incoming.prompt_history_enabled) |value| target.prompt_history_enabled = value;
    if (incoming.experimental_hooks) |value| target.experimental_hooks = value;
    if (incoming.effort) |value| target.effort = value;
    if (incoming.review_model) |value| {
        if (target.review_model) |old| alloc.free(old);
        target.review_model = value;
        incoming.review_model = null;
    }
    if (incoming.sandbox_team) |value| {
        if (target.sandbox_team) |old| alloc.free(old);
        target.sandbox_team = value;
        incoming.sandbox_team = null;
    }
    if (incoming.sandbox_project) |value| {
        if (target.sandbox_project) |old| alloc.free(old);
        target.sandbox_project = value;
        incoming.sandbox_project = null;
    }

    if (incoming.statusline_context) |value| target.statusline_context = value;
    if (incoming.statusline_session) |value| target.statusline_session = value;
    if (incoming.statusline_workspace) |value| target.statusline_workspace = value;
    if (incoming.notification_turn_end) |value| target.notification_turn_end = value;
    if (incoming.notification_attention_required) |value| target.notification_attention_required = value;
    if (incoming.notification_max) |value| target.notification_max = value;
    if (incoming.experimental_workspace_capture) |value| target.experimental_workspace_capture = value;
    if (incoming.experimental_sandbox_execution) |value| target.experimental_sandbox_execution = value;
    if (incoming.experimental_monitor) |value| target.experimental_monitor = value;

    if (incoming.has_permission_rules) {
        target.permission_rules.deinit(alloc);
        target.permission_rules = incoming.permission_rules;
        incoming.permission_rules = .{};
        target.has_permission_rules = true;
        incoming.has_permission_rules = false;
    }
}

fn parsePermissionConfig(alloc: Allocator, value: std.json.Value) !types.PermissionRuleSet {
    var rules: std.ArrayList(types.PermissionRule) = .empty;
    errdefer {
        for (rules.items) |rule| {
            alloc.free(rule.permission);
            alloc.free(rule.pattern);
        }
        rules.deinit(alloc);
    }

    switch (value) {
        .string => |action| {
            try rules.append(alloc, try parsePermissionRuleFromParts(alloc, "*", "*", parsePermissionAction(action) orelse return error.InvalidPermissionAction));
        },
        .object => |permission_map| {
            var it = permission_map.iterator();
            while (it.next()) |entry| {
                const permission = std.mem.trim(u8, entry.key_ptr.*, " \t\r\n");
                if (permission.len == 0) return error.InvalidPermissionRuleTool;

                switch (entry.value_ptr.*) {
                    .string => |action| {
                        try rules.append(alloc, try parsePermissionRuleFromParts(alloc, permission, "*", parsePermissionAction(action) orelse return error.InvalidPermissionAction));
                    },
                    .object => |pattern_map| {
                        var pattern_it = pattern_map.iterator();
                        while (pattern_it.next()) |pattern_entry| {
                            if (pattern_entry.value_ptr.* != .string) return error.InvalidPermissionAction;
                            const pattern = std.mem.trim(u8, pattern_entry.key_ptr.*, " \t\r\n");
                            try rules.append(alloc, try parsePermissionRuleFromParts(alloc, permission, pattern, parsePermissionAction(pattern_entry.value_ptr.*.string) orelse return error.InvalidPermissionAction));
                        }
                    },
                    else => return error.InvalidPermissionRulesType,
                }
            }
        },
        else => return error.InvalidPermissionRulesType,
    }

    return .{ .rules = try rules.toOwnedSlice(alloc) };
}

fn freeStringSlice(alloc: Allocator, values: [][]u8) void {
    for (values) |value| alloc.free(value);
    if (values.len > 0) alloc.free(values);
}

fn parsePermissionRuleFromParts(alloc: Allocator, permission: []const u8, pattern: []const u8, action: types.PermissionAction) !types.PermissionRule {
    const owned_permission = try alloc.dupe(u8, permission);
    errdefer alloc.free(owned_permission);

    return .{
        .permission = owned_permission,
        .pattern = try alloc.dupe(u8, pattern),
        .action = action,
    };
}

fn normalizeWorkspaceRoot(workspace_root: []const u8) []const u8 {
    var end = workspace_root.len;
    while (end > 1 and workspace_root[end - 1] == '/') {
        end -= 1;
    }
    return workspace_root[0..end];
}

const TestHome = struct {
    alloc: Allocator,
    map: std.process.Environ.Map,

    fn deinit(self: *TestHome) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        const alloc = self.alloc;
        alloc.destroy(self);
    }
};
