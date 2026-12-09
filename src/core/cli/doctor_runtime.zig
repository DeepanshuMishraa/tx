const std = @import("std");
const experiments = @import("../config/experiments.zig");
const build_options = @import("build_options");
const profile_paths = @import("../shared/profile_paths.zig");
const profiles = @import("../profiles/profiles.zig");
const themes = @import("../themes/themes.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const agent_steps = @import("../config/agent_steps.zig");
const config_runtime = @import("../config/config_runtime.zig");
const settings_keys = @import("../config/settings_keys.zig");
const text_utils = @import("../shared/text_utils.zig");
const fmt_rt = @import("../shared/fmt_rt.zig");
const settings_messages = @import("settings_messages.zig");
const host = @import("../hosts/host.zig");
const mcp_contract = @import("../mcp/mcp_contract.zig");
const mcp_health = @import("../mcp/health.zig");
const config_file = @import("../mcp_host/config_file.zig");
const project_config = @import("../mcp/project_config.zig");
const mods_mod = if (build_options.libtx) struct {} else @import("../mods/mods.zig");
const session_adapter = @import("../session/session_adapter.zig");
const types = @import("../shared/types.zig");
const configured_provider = @import("../config/configured_provider.zig");
const model_provider = @import("../config/model_provider.zig");
const safe_git = @import("../shell_command/safe_git.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const skill_loading = @import("../skills/skill_loading.zig");
const hook_verbs = @import("hook_verbs.zig");
const output_contracts = @import("../output/output_contracts.zig");

const Allocator = std.mem.Allocator;
const default_session_diagnostics_limit: usize = 64;

pub const CheckStatus = enum {
    ok,
    warn,
    fail,
};

pub const Check = struct {
    name: []const u8,
    status: CheckStatus,
    detail: []const u8,
    owned_detail: ?[]u8 = null,
    /// What to run or change, for a check that found a problem.
    fix: ?[]const u8 = null,
    owned_fix: ?[]u8 = null,

    pub fn deinit(self: *Check, alloc: Allocator) void {
        if (self.owned_detail) |detail| alloc.free(detail);
        if (self.owned_fix) |fix| alloc.free(fix);
        self.* = undefined;
    }
};

pub const Snapshot = struct {
    workspace_root: []u8,
    model: []const u8,
    provider: model_provider.ProviderId = .gateway,
    owned_model: ?[]u8 = null,
    auth: auth_runtime.StatusSnapshot = .{},
    permission_mode: types.PermissionMode,
    agent_step_limit: usize,
    checks: []Check,
    /// The workspace is in a git repository, where tx pr and tx issue work.
    in_git_repository: bool = false,

    pub fn deinit(self: *Snapshot, alloc: Allocator) void {
        alloc.free(self.workspace_root);
        if (self.owned_model) |model| alloc.free(model);
        self.auth.deinit(alloc);
        for (self.checks) |*entry| entry.deinit(alloc);
        alloc.free(self.checks);
        self.* = undefined;
    }
};

/// Reads the hooks of a workspace for doctor's hooks check. Tests stand in for it, so they never read a real profile.
pub const HookSummaryFn = *const fn (Allocator, bool, []const u8, []const u8) anyerror!output_contracts.HooksSummary;

const CollectOptions = struct {
    version: []const u8 = "",
    channel: []const u8 = "",
    skill_root_policy: skill_contract.RootPolicy = .{ .managed_root_source = null },
    summarize_hooks: HookSummaryFn = hook_verbs.loadSummary,
};

/// The checks that read only this machine, except the saved sessions, which
/// `appendStateChecks` checks. The network and process checks live in
/// `doctor_probes.zig`.
pub fn collect(
    alloc: Allocator,
    secret_store: host.SecretStore,
    default_model: []const u8,
    default_agent_step_limit: usize,
    mcp_config_diagnostic: mcp_contract.ProfileConfigDiagnostic,
    mcp_issues: []const mcp_health.ConfigurationIssue,
    options: CollectOptions,
) !Snapshot {
    const workspace_root = try io_mod.realpathAlloc(alloc, ".");
    debug_trace.configureFromEnv(alloc, workspace_root);

    var checks: std.ArrayList(Check) = .empty;
    errdefer {
        for (checks.items) |*entry| entry.deinit(alloc);
        checks.deinit(alloc);
    }

    var snapshot = Snapshot{
        .workspace_root = workspace_root,
        .model = default_model,
        .permission_mode = config_runtime.default_permission_mode,
        .agent_step_limit = default_agent_step_limit,
        .checks = &.{},
    };
    errdefer {
        alloc.free(snapshot.workspace_root);
        if (snapshot.owned_model) |model| alloc.free(model);
        snapshot.auth.deinit(alloc);
    }

    const workspace_detail = try fmt_rt.allocPrint(alloc, "using workspace {s}", .{snapshot.workspace_root});
    try appendCheckOwned(&checks, alloc, "workspace", .ok, workspace_detail);
    try appendInstallCheck(&checks, alloc, options.version, options.channel);

    const paths = try config_runtime.discoverPaths(alloc, snapshot.workspace_root);
    defer {
        var mutable_paths = paths;
        mutable_paths.deinit(alloc);
    }

    var detailed = config_runtime.loadMergedSettingsDetailed(alloc, snapshot.workspace_root) catch |err| {
        // Settings are unreadable, so no remembered choice is available to honour.
        snapshot.auth = try auth_runtime.loadStatusSnapshot(alloc, secret_store, null);
        try appendConfigLoadFailureCheck(&checks, alloc, "config", "failed to load config", err);
        try appendMcpConfigCheck(&checks, alloc, mcp_config_diagnostic);
        try appendMcpIssueChecks(&checks, alloc, mcp_issues);
        try appendAuthCheck(&checks, alloc, snapshot.auth, snapshot.provider, null);
        try appendCheckOwnedStaticFix(
            &checks,
            alloc,
            "hooks",
            .warn,
            try alloc.dupe(u8, "not checked: the settings could not be read, so whether hooks run is unknown"),
            profile_paths.displayText("fix ~/.tx/settings.json, then run tx doctor again"),
        );
        try appendConfigLoadFailureCheck(&checks, alloc, "startup", "failed to resolve startup settings", err);
        snapshot.in_git_repository = try appendGitCheck(&checks, alloc, snapshot.workspace_root);
        try appendSkillChecks(&checks, alloc, snapshot.workspace_root, options.skill_root_policy);
        try appendModAssetChecks(&checks, alloc, paths.home_tx_dir);

        snapshot.checks = try checks.toOwnedSlice(alloc);
        return snapshot;
    };
    defer detailed.deinit(alloc);
    snapshot.provider = detailed.settings.provider orelse .gateway;

    snapshot.auth = try auth_runtime.loadStatusSnapshotForProvider(
        alloc,
        secret_store,
        snapshot.provider,
        detailed.settings.credential_source,
    );

    try appendConfigCheck(&checks, alloc, paths, detailed.diagnostics);
    try appendConfigDiagnosticChecks(&checks, alloc, detailed.diagnostics);
    try appendUnknownSettingChecks(&checks, alloc, paths);
    try appendEnvChecks(&checks, alloc, detailed.settings.max_agent_steps, default_agent_step_limit);
    try appendMcpConfigCheck(&checks, alloc, mcp_config_diagnostic);
    try appendMcpIssueChecks(&checks, alloc, mcp_issues);
    try appendAuthCheck(&checks, alloc, snapshot.auth, snapshot.provider, if (detailed.settings.providers) |*providers| providers else null);
    try appendHooksCheck(&checks, alloc, detailed.settings.experimental_hooks orelse false, snapshot.workspace_root, options.summarize_hooks);
    const selection = config_runtime.selectProviderModel(
        default_model,
        &detailed.settings,
        null,
        config_runtime.modelEnvOverride(),
    );
    try appendResolvedStartupCheck(&snapshot, &checks, alloc, selection, .{
        .permission_mode = detailed.settings.permission_mode,
        .max_agent_steps = detailed.settings.max_agent_steps,
    }, default_agent_step_limit);
    snapshot.in_git_repository = try appendGitCheck(&checks, alloc, snapshot.workspace_root);
    try appendSkillChecks(&checks, alloc, snapshot.workspace_root, options.skill_root_policy);
    try appendModAssetChecks(&checks, alloc, paths.home_tx_dir);

    snapshot.checks = try checks.toOwnedSlice(alloc);
    return snapshot;
}

fn appendConfigDiagnosticChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    for (diagnostics) |diagnostic| {
        if (diagnostic.cause == .mod_provider_problem) {
            const detail = try alloc.dupe(u8, diagnostic.message orelse "mod provider problem");
            try appendCheckOwnedStaticFix(checks, alloc, "config", .warn, detail, "fix, disable, or remove that mod, then run tx doctor again");
            continue;
        }
        // The cause is an environment variable, not a settings file.
        if (diagnostic.cause == .unsupported_proxy) {
            const detail = try alloc.dupe(u8, diagnostic.message orelse "a proxy variable is not used");
            try appendCheckOwnedStaticFix(checks, alloc, "env", .warn, detail, "set the proxy variable to an http:// URL, or unset it");
            continue;
        }
        if (diagnostic.cause == .refused_gateway_base_url) {
            const detail = try alloc.dupe(u8, diagnostic.message orelse "TX_GATEWAY_BASE_URL is ignored");
            try appendCheckOwnedStaticFix(checks, alloc, "env", .warn, detail, "set TX_GATEWAY_BASE_URL to a loopback http:// address with a port, or unset it");
            continue;
        }
        // tx refuses to start with such a value, so it fails the check.
        if (diagnostic.refusedEnvOverride()) |override| {
            const detail = try alloc.dupe(u8, override.rule());
            try appendCheckPrintedFix(checks, alloc, "env", .fail, detail, "fix or unset {s}, then run tx doctor again", .{override.variable()});
            continue;
        }
        const file = switch (diagnostic.layer) {
            .user => profile_paths.displayText("~/.tx/settings.json"),
            .project => ".tx.json",
        };
        const rejected = causeRejectsLayer(diagnostic.cause);
        var detail_writer: std.Io.Writer.Allocating = .init(alloc);
        defer detail_writer.deinit();
        try fmt_rt.print(
            &detail_writer.writer,
            "{s}{s}: {s}",
            .{ file, if (rejected) " is ignored" else "", @tagName(diagnostic.cause) },
        );
        try config_runtime.writeDiagnosticMetadata(&detail_writer.writer, diagnostic);
        const detail = try detail_writer.toOwnedSlice();
        if (rejected) {
            try appendCheckPrintedFix(checks, alloc, "config", .fail, detail, "fix or remove {s}, then run tx doctor again", .{file});
        } else {
            const fix = blk: {
                errdefer alloc.free(detail);
                break :blk try configWarningFix(alloc, diagnostic, file);
            };
            try appendCheckOwnedFix(checks, alloc, "config", .warn, detail, fix);
        }
    }
}

/// What to change for a diagnostic that leaves its settings file in use.
fn configWarningFix(alloc: Allocator, diagnostic: config_runtime.ConfigDiagnostic, file: []const u8) ![]u8 {
    return switch (diagnostic.cause) {
        .invalid_additional_directories => fmt_rt.allocPrint(alloc, "fix additional_directories in {s}", .{file}),
        .ignored_project_user_only_setting => fmt_rt.allocPrint(alloc, "move {s} from .tx.json to {s}", .{ diagnostic.setting_key orelse "that setting", profile_paths.displayText("~/.tx/settings.json") }),
        .legacy_workspace_preferences => fmt_rt.allocPrint(alloc, "move these preferences out of workspaces in {s}", .{file}),
        .manual_backup_available => if (diagnostic.recovery_path) |path| blk: {
            const quoted = try command_lex.quoteWord(alloc, path);
            defer alloc.free(quoted);
            break :blk fmt_rt.allocPrint(alloc, "to go back to the last good settings, copy {s} to {s}", .{ quoted, file });
        } else fmt_rt.allocPrint(alloc, "fix or remove {s}, then run tx doctor again", .{file}),
        .private_state_permissions_tightened => fmt_rt.allocPrint(alloc, "check {s} if you did not write it yourself", .{file}),
        .reserved_provider_id => fmt_rt.allocPrint(alloc, "rename or remove the reserved connection in {s}", .{file}),
        else => fmt_rt.allocPrint(alloc, "fix or remove {s}, then run tx doctor again", .{file}),
    };
}

/// Warns about each key tx doesn't know in the profile and project settings
/// files, with the closest known key. Startup ignores these keys silently.
fn appendUnknownSettingChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    paths: config_runtime.Paths,
) !void {
    if (paths.user_settings) |path| try appendUnknownSettingChecksFor(checks, alloc, path, profile_paths.displayText("~/.tx/settings.json"), .profile);
    try appendUnknownSettingChecksFor(checks, alloc, paths.workspace_settings, ".tx.json", .project);
}

fn appendUnknownSettingChecksFor(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    path: []const u8,
    display_path: []const u8,
    file: settings_keys.File,
) !void {
    // An unreadable or malformed file is already reported by the config check.
    const loaded = config_runtime.readSettingsFileJson(alloc, path) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    var parsed = loaded orelse return;
    defer parsed.deinit();
    const unknown = try settings_keys.findUnknown(alloc, parsed.value, file);
    defer alloc.free(unknown);
    for (unknown) |key| {
        try appendCheckPrintedFix(checks, alloc, "config", .warn, try settings_messages.formatUnknownSetting(alloc, key, display_path), "rename or remove that key in {s}", .{display_path});
    }
    if (parsed.value != .object) return;
    try appendOldYolo(checks, alloc, parsed.value.object, null, display_path);
    if (file != .profile) return;
    const workspaces = parsed.value.object.get("workspaces") orelse return;
    if (workspaces != .object) return;
    var iterator = workspaces.object.iterator();
    while (iterator.next()) |entry| {
        if (entry.value_ptr.* == .object) try appendOldYolo(checks, alloc, entry.value_ptr.object, entry.key_ptr.*, display_path);
    }
}

/// Warns about a saved `permission_mode: "yolo"`, the older name for
/// `full-access`.
fn appendOldYolo(checks: *std.ArrayList(Check), alloc: Allocator, object: std.json.ObjectMap, workspace: ?[]const u8, display_path: []const u8) !void {
    const mode = object.get("permission_mode") orelse return;
    if (mode != .string or !std.mem.eql(u8, mode.string, "yolo")) return;
    try appendCheckPrintedFix(checks, alloc, "config", .warn, try settings_messages.formatOldYolo(alloc, workspace, display_path), "set permission_mode to full-access in {s}", .{display_path});
}

fn appendConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    paths: config_runtime.Paths,
    diagnostics: []const config_runtime.ConfigDiagnostic,
) !void {
    const user_present = if (paths.user_settings) |path| try fileExists(path) else false;
    const repo_present = try fileExists(paths.workspace_settings);
    if (!user_present and !repo_present) {
        try appendCheck(checks, alloc, "config", .ok, "no config files; tx uses its defaults and env overrides");
        return;
    }
    const user_exists = user_present and !configLayerRejected(diagnostics, .user);
    const repo_exists = repo_present and !configLayerRejected(diagnostics, .project);
    // A file that exists but is ignored gets its own fail line.
    if (!user_exists and !repo_exists) return;

    const detail = try formatConfigPresence(alloc, user_exists, repo_exists);
    try appendCheckOwned(checks, alloc, "config", .ok, detail);
}

fn configLayerRejected(
    diagnostics: []const config_runtime.ConfigDiagnostic,
    layer: config_runtime.ConfigLayer,
) bool {
    for (diagnostics) |diagnostic| {
        if (diagnostic.layer == layer and causeRejectsLayer(diagnostic.cause)) return true;
    }
    return false;
}

/// Whether startup ignores the whole file for this cause.
fn causeRejectsLayer(cause: @FieldType(config_runtime.ConfigDiagnostic, "cause")) bool {
    {
        switch (cause) {
            .malformed_settings,
            .settings_too_large,
            .durable_path_unsafe,
            .private_state_permissions_unsupported,
            .invalid_model_id,
            .retired_skill_match_fuzzy,
            .invalid_context_limits,
            .invalid_tool_placement,
            .invalid_skill_symlink_authorities,
            => return true,
            .invalid_additional_directories,
            .invalid_shortcuts,
            .ignored_project_user_only_setting,
            .legacy_workspace_preferences,
            .manual_backup_available,
            .private_state_permissions_tightened,
            .reserved_provider_id,
            .mod_provider_problem,
            .unsupported_proxy,
            .refused_gateway_base_url,
            .invalid_ultrafast_mode_override,
            .invalid_provider_order_override,
            .invalid_provider_strict_override,
            .invalid_review_model_override,
            .invalid_permission_mode_override,
            => return false,
        }
    }
}

/// The command that signs in to `provider`.
pub fn loginCommand(provider: model_provider.ProviderId) []const u8 {
    return switch (provider) {
        .gateway => "tx login",
        .codex => "tx login codex",
        .grok => "tx login grok",
        .google => "set GEMINI_API_KEY",
        .configured => profile_paths.displayText("check the connection's auth in ~/.tx/settings.json or its mod"),
    };
}

/// The fix for a connection whose definition is known: its mod when a mod
/// provides it, else settings.json. Caller owns the text.
fn connectionAuthFix(alloc: Allocator, definition: *const configured_provider.Definition) ![]u8 {
    if (definition.mod_name) |mod| return fmt_rt.allocPrint(alloc, "check the connection's auth in mod {s}", .{mod});
    return alloc.dupe(u8, profile_paths.displayText("check the connection's auth in ~/.tx/settings.json"));
}

fn appendAuthCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    auth: auth_runtime.StatusSnapshot,
    provider: model_provider.ProviderId,
    providers: ?*const configured_provider.Registry,
) !void {
    if (provider == .configured) {
        if (providers) |registry| {
            if (registry.get(provider.label())) |definition| {
                try appendConfiguredAuthCheck(checks, alloc, auth, definition);
                return;
            }
        }
    }
    if (auth.missingHelp(.cli)) |help| {
        try checks.append(alloc, .{ .name = "auth", .status = .fail, .detail = help, .fix = loginCommand(provider) });
        return;
    }

    const detail = try auth.formatDoctorDetail(alloc);
    if (auth.expired) {
        errdefer alloc.free(detail);
        try checks.append(alloc, .{ .name = "auth", .status = .warn, .detail = detail, .owned_detail = detail, .fix = loginCommand(provider) });
        return;
    }
    try appendCheckOwned(checks, alloc, "auth", .ok, detail);
}

fn appendConfiguredAuthCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    auth: auth_runtime.StatusSnapshot,
    definition: *const configured_provider.Definition,
) !void {
    switch (definition.auth) {
        .none => {
            const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type none", .{definition.id});
            try appendCheckOwned(checks, alloc, "auth", .ok, detail);
        },
        .bearer => |env| {
            if (auth.missingHelp(.cli)) |help| {
                const fix = try connectionAuthFix(alloc, definition);
                errdefer alloc.free(fix);
                try checks.append(alloc, .{ .name = "auth", .status = .fail, .detail = help, .fix = fix, .owned_fix = fix });
                return;
            }
            const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type bearer ({s})", .{ definition.id, env });
            try appendCheckOwned(checks, alloc, "auth", .ok, detail);
        },
        .command => |argv| {
            const max_program_display_bytes: usize = 128;
            const max_resolved_display_bytes: usize = 256;
            const program = argv[0];
            const safe_program = text_utils.utf8PrefixByBytes(program, max_program_display_bytes);
            const shown_program = (try text_utils.encodeTerminalSafe(alloc, safe_program, std.math.maxInt(usize))).bytes;
            defer alloc.free(shown_program);
            if (try resolveCommandProgram(alloc, program)) |resolved| {
                defer alloc.free(resolved);
                const safe_resolved = text_utils.utf8PrefixByBytes(resolved, max_resolved_display_bytes);
                const detail = if (std.Io.Dir.path.isAbsolute(program))
                    try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, executable)", .{ definition.id, shown_program })
                else blk: {
                    const shown_resolved = (try text_utils.encodeTerminalSafe(alloc, safe_resolved, std.math.maxInt(usize))).bytes;
                    defer alloc.free(shown_resolved);
                    break :blk try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, resolved to {s})", .{ definition.id, shown_program, shown_resolved });
                };
                try appendCheckOwned(checks, alloc, "auth", .ok, detail);
            } else {
                const detail = try fmt_rt.allocPrint(alloc, "connection {s} uses auth type command ({s}, not found or not executable)", .{ definition.id, shown_program });
                if (definition.mod_name) |mod| {
                    try appendCheckPrintedFix(checks, alloc, "auth", .fail, detail, "check providers.{s}.auth.command in mod {s} or PATH", .{ definition.id, mod });
                } else {
                    try appendCheckPrintedFix(checks, alloc, "auth", .fail, detail, "check providers.{s}.auth.command in {s} or PATH", .{
                        definition.id,
                        profile_paths.displayText("~/.tx/settings.json"),
                    });
                }
            }
        },
    }
}

fn resolveCommandProgram(alloc: Allocator, program: []const u8) !?[]u8 {
    if (program.len == 0) return null;
    if (std.Io.Dir.path.isAbsolute(program)) {
        if (executableFile(program)) return try alloc.dupe(u8, program);
        return null;
    }
    const path_env = io_mod.getenv("PATH") orelse return null;
    var it = std.mem.splitScalar(u8, path_env, std.Io.Dir.path.delimiter);
    while (it.next()) |dir| {
        if (dir.len == 0 or !std.Io.Dir.path.isAbsolute(dir)) continue;
        const candidate = try std.Io.Dir.path.join(alloc, &.{ dir, program });
        if (executableFile(candidate)) return candidate;
        alloc.free(candidate);
    }
    return null;
}

fn executableFile(path: []const u8) bool {
    if (!std.Io.Dir.path.isAbsolute(path)) return false;
    const stat = std.Io.Dir.cwd().statFile(io_mod.getIo(), path, .{}) catch return false;
    if (stat.kind != .file) return false;
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{ .execute = true }) catch return false;
    return true;
}

fn appendResolvedStartupCheck(
    snapshot: *Snapshot,
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    selection: config_runtime.ModelSelectionError!model_provider.ProviderSelection,
    settings: config_runtime.StartupStatusSettings,
    default_agent_step_limit: usize,
) !void {
    snapshot.permission_mode = config_runtime.resolvePermissionMode(settings.permission_mode);
    snapshot.agent_step_limit = try resolveAgentStepLimit(default_agent_step_limit, settings.max_agent_steps);
    if (snapshot.owned_model) |model| alloc.free(model);
    snapshot.owned_model = null;
    const selected = selection catch |err| {
        // Startup refuses this provider, so no model would run.
        snapshot.model = "";
        const fix: []const u8 = switch (err) {
            error.CodexModelNotSelected => "tx provider codex",
            error.GrokModelNotSelected => "tx provider grok",
            error.ConfiguredModelNotSelected => profile_paths.displayText("save a model under \"models\" in ~/.tx/settings.json"),
        };
        try checks.append(alloc, .{ .name = "startup", .status = .fail, .detail = config_runtime.modelNotSelectedMessage(err) orelse @errorName(err), .fix = fix });
        return;
    };
    const model = try alloc.dupe(u8, config_runtime.modelEnvOverride() orelse selected.model);
    snapshot.model = model;
    snapshot.owned_model = model;

    const detail = try fmt_rt.allocPrint(
        alloc,
        "resolved model={s}, permission_mode={s}, agent_step_limit={d}",
        .{ snapshot.model, permissionModeLabel(snapshot.permission_mode), snapshot.agent_step_limit },
    );
    try appendCheckOwned(checks, alloc, "startup", .ok, detail);
}

fn appendConfigLoadFailureCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, prefix: []const u8, err: anyerror) !void {
    const detail = try formatConfigLoadFailure(alloc, prefix, err);
    try appendCheckOwnedStaticFix(checks, alloc, name, .fail, detail, profile_paths.displayText("check that ~/.tx/settings.json and .tx.json can be read, then run tx doctor again"));
}

fn formatConfigLoadFailure(alloc: Allocator, prefix: []const u8, err: anyerror) ![]u8 {
    if (try config_runtime.configuredProviderMessage(alloc, err)) |message| {
        defer alloc.free(message);
        return fmt_rt.allocPrint(alloc, "{s}: {s}", .{ prefix, message });
    }
    return fmt_rt.allocPrint(alloc, "{s}: {s}", .{ prefix, @errorName(err) });
}

/// How `appendStateChecks` checks the saved sessions.
pub const StateOptions = struct {
    orphans: session_adapter.OrphanSweep = .count,
    /// Plain `tx doctor` uses `exists`; `tx doctor --deep` reads and hashes
    /// every blob.
    blobs: @FieldType(session_adapter.DoctorOptions, "blobs") = .hash,
    stop: @FieldType(session_adapter.DoctorOptions, "stop") = null,
    halt: @FieldType(session_adapter.DoctorOptions, "halt") = null,
    progress: @FieldType(session_adapter.DoctorOptions, "progress") = null,
    /// The limit `stop` enforces, in milliseconds, for the report; null when
    /// there is none.
    limit_ms: ?i64 = null,
};

/// Reports damaged sessions, and counts side folders whose session is gone
/// or removes them, as `options.orphans` says (D36). Rebuilds nothing.
/// `collect` leaves these checks out, so `tx doctor` can run them while it
/// waits on the network checks.
pub fn appendStateChecks(checks: *std.ArrayList(Check), alloc: Allocator, options: StateOptions) !void {
    var store = session_adapter.Store.openFromEnv(alloc) catch |err| {
        const status: CheckStatus = if (err == error.HomeNotSet) .warn else .fail;
        try appendStateFailure(checks, alloc, status, err);
        return;
    };
    defer store.deinit(alloc);
    var report = session_adapter.doctorWith(&store, alloc, .{
        .limit = default_session_diagnostics_limit,
        .now_ms = io_mod.milliTimestamp(),
        .orphans = options.orphans,
        .blobs = options.blobs,
        .stop = options.stop,
        .halt = options.halt,
        .progress = options.progress,
    }) catch |err| {
        try appendStateFailure(checks, alloc, .fail, err);
        return;
    };
    defer report.deinit(alloc);
    try appendCheck(checks, alloc, "state", .ok, "sessions ready");
    for (report.damaged.items) |id| try appendDamagedSessionCheck(checks, alloc, id);
    for (report.stuck.items) |stuck| try appendStuckCheck(checks, alloc, stuck);
    for (report.kept_children) |kept| {
        const detail = try fmt_rt.allocPrint(alloc, "session {s}, a subagent an older tx saved, is kept as it is: {s}", .{ kept.id, kept.reason });
        try appendCheckOwned(checks, alloc, "session", .ok, detail);
    }
    if (report.unfinished > 0) {
        const detail = if (options.limit_ms) |limit_ms|
            try fmt_rt.allocPrint(alloc, "{d} of {d} session(s) were not checked to the end in doctor's {d} s limit; tx doctor --deep checks them all", .{ report.unfinished, report.checked + report.unfinished, @divCeil(limit_ms, 1000) })
        else
            try fmt_rt.allocPrint(alloc, "{d} session(s) were not checked to the end", .{report.unfinished});
        try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
    }
    if (report.v1_incomplete) {
        const detail = if (options.limit_ms) |limit_ms|
            try fmt_rt.allocPrint(alloc, "sessions saved by an older tx were not all read in doctor's {d} s limit; tx doctor --deep reads them all", .{@divCeil(limit_ms, 1000)})
        else
            try alloc.dupe(u8, "sessions saved by an older tx were not all read");
        try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
    }
    // The limit covers v1's unconverted sessions too (D73).
    if (report.checked + report.unfinished < report.sessions + report.unconverted) try appendSessionDiagnosticsTruncatedCheck(checks, alloc, report.checked + report.unfinished);
    if (report.removable > 0) try appendRemovableFoldersCheck(checks, alloc, report.removable);
    if (report.removed > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "removed {d} terminal or side folder(s) whose session is gone", .{report.removed});
        try appendCheckOwned(checks, alloc, "session", .ok, detail);
    }
    if (report.kept > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "{d} terminal or side folder(s) whose session is gone could not be removed", .{report.kept});
        try appendCheckOwnedStaticFix(checks, alloc, "session", .warn, detail, profile_paths.displayText("check that you own the folders in ~/.tx/session-files and ~/.tx/terminal, then run tx doctor --fix again"));
    }
    if (report.keeps_left_out > 0) {
        const detail = try keptFoldersDetail(alloc, report.keeps_left_out);
        try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
    }
    const convertible = report.unconverted - report.stuck.items.len;
    if (convertible > 0) {
        const detail = try fmt_rt.allocPrint(alloc, "{d} session(s) saved by an older tx will be converted when first opened", .{convertible});
        try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
    }
    try appendSessionsCountCheck(checks, alloc, report.sessions, report.latest orelse "", report.unconverted > 0);
}

fn keptFoldersDetail(alloc: Allocator, kept: usize) ![]u8 {
    return fmt_rt.allocPrint(alloc, "{d} earlier session folder(s) under {s}/sessions keep files their conversion left out", .{ kept, profile_paths.displayRoot() });
}

fn appendDamagedSessionCheck(checks: *std.ArrayList(Check), alloc: Allocator, id: []const u8) !void {
    const detail = try fmt_rt.allocPrint(alloc, "session {s} has a damaged log; `tx session recover {s}` copies its good turns", .{ id, id });
    try appendCheckPrintedFix(checks, alloc, "session", .warn, detail, "tx session recover {s}", .{id});
}

fn appendRemovableFoldersCheck(checks: *std.ArrayList(Check), alloc: Allocator, removable: usize) !void {
    const detail = try fmt_rt.allocPrint(alloc, "{d} old terminal or side folder(s) whose session is gone can be removed", .{removable});
    try appendCheckOwnedStaticFix(checks, alloc, "session", .warn, detail, "tx doctor --fix");
}

/// The sessions could not be inspected at all.
fn appendStateFailure(checks: *std.ArrayList(Check), alloc: Allocator, status: CheckStatus, err: anyerror) !void {
    const fix = switch (err) {
        error.HomeNotSet => "set HOME, then run tx doctor again",
        error.PrivateStatePermissionsUnsupported => profile_paths.displayText("make ~/.tx private with chmod -R go-rwx ~/.tx, then run tx doctor again"),
        else => profile_paths.displayText("check that you own ~/.tx and can read it, then run tx doctor again"),
    };
    try appendCheckOwnedStaticFix(checks, alloc, "state", status, try fmt_rt.allocPrint(alloc, "failed to inspect sessions: {s}", .{@errorName(err)}), fix);
}

/// A session an older tx saved that can't be converted, with what
/// `tx session recover` copies of it (D73). Its v1 folder is kept.
fn appendStuckCheck(checks: *std.ArrayList(Check), alloc: Allocator, stuck: session_adapter.Doctor.Stuck) !void {
    if (stuck.recover == .nothing) {
        // The one problem with no fix: tx can copy nothing out of it.
        const detail = try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older tx can't be converted: {s}; nothing in it can be copied, so it is kept as it is",
            .{ stuck.id, stuck.reason },
        );
        return appendCheckOwned(checks, alloc, "session", .warn, detail);
    }
    const detail = switch (stuck.recover) {
        .without_rules => try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older tx can't be converted: {s}; `tx session recover {s}` copies its conversation without its saved permission rules",
            .{ stuck.id, stuck.reason, stuck.id },
        ),
        .good_turns => try fmt_rt.allocPrint(
            alloc,
            "session {s} saved by an older tx can't be converted: {s}; `tx session recover {s}` copies its good turns",
            .{ stuck.id, stuck.reason, stuck.id },
        ),
        .nothing => unreachable,
    };
    try appendCheckPrintedFix(checks, alloc, "session", .warn, detail, "tx session recover {s}", .{stuck.id});
}

fn appendSessionDiagnosticsTruncatedCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    inspected_count: usize,
) !void {
    const detail = try fmt_rt.allocPrint(
        alloc,
        "session diagnostics truncated after {d} session director{s} to keep doctor bounded",
        .{ inspected_count, if (inspected_count == 1) "y" else "ies" },
    );
    try appendCheckOwnedStaticFix(checks, alloc, "session", .warn, detail, "run tx session ID to check a session doctor did not reach");
}

fn appendSessionsCountCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    count: usize,
    latest_id: []const u8,
    older_saved: bool,
) !void {
    if (count == 0) {
        // Sessions only an older tx saved are not "no sessions" (D73).
        if (!older_saved) try appendCheck(checks, alloc, "sessions", .ok, "no saved sessions yet");
        return;
    }

    const detail = try fmt_rt.allocPrint(alloc, "{d} saved session(s); latest={s}", .{ count, latest_id });
    try appendCheckOwned(checks, alloc, "sessions", .ok, detail);
}

/// Returns whether the workspace is in a git repository.
fn appendGitCheck(checks: *std.ArrayList(Check), alloc: Allocator, workspace_root: []const u8) !bool {
    if (!try inGitRepository(alloc, workspace_root)) {
        try checks.append(alloc, .{ .name = "git", .status = .warn, .detail = "this folder is not in a git repository; tx pr and tx issue need one", .fix = "run git init here, or run tx in a repository" });
        return false;
    }
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    switch (try safe_git.prepare(arena_state.allocator(), workspace_root)) {
        .ready => try appendCheck(checks, alloc, "git", .ok, "git is installed and this folder is in a repository"),
        .refused => |reason| {
            const text: struct { []const u8, []const u8 } = switch (reason) {
                .git_missing => .{ "git was not found where tx looks for it, such as /usr/bin/git; tx pr and tx issue need it", "install git" },
                .git_version_unknown => .{ "tx could not read the version of git", "git --version" },
                .git_too_old => .{ "git is too old for tx", "update git" },
                .repo_config_unavailable => .{ "tx could not read this repository's git config", "git config --list --show-origin" },
                .unsupported_filter_name => .{ "this repository's git config names a filter tx cannot turn off, so tx does not run git here", "rename that filter in the repository's git config so its name has no =" },
                .repository_mismatch => .{ "git would use a different repository than the one tx read here", "check GIT_DIR and GIT_WORK_TREE" },
                .hook_config_unavailable => .{ "tx could not list the hooks your git config defines", "git config --get-regexp '^hook\\..*\\.command$'" },
                .unsupported_hook_name => .{ "your git config names a hook with = in its name, which tx cannot turn off", "rename that hook so its name has no =" },
                .timed_out => .{ "git did not answer tx's checks in time", "run tx doctor again" },
                .cancelled => .{ "tx's git checks were cancelled", "run tx doctor again" },
            };
            try checks.append(alloc, .{ .name = "git", .status = .warn, .detail = text[0], .fix = text[1] });
        },
    }
    return true;
}

/// Whether `workspace_root` or a folder above it has a `.git` file or folder.
fn inGitRepository(alloc: Allocator, workspace_root: []const u8) !bool {
    var dir: ?[]const u8 = workspace_root;
    while (dir) |current| : (dir = std.Io.Dir.path.dirname(current)) {
        if (try hasGitMetadata(alloc, current)) return true;
    }
    return false;
}

/// The running tx, and any other `tx` on PATH that a shell could run instead.
fn appendInstallCheck(checks: *std.ArrayList(Check), alloc: Allocator, version: []const u8, channel: []const u8) !void {
    const self_path = std.process.executablePathAlloc(io_mod.getIo(), alloc) catch {
        try appendCheckOwnedStaticFix(checks, alloc, "install", .warn, try fmt_rt.allocPrint(alloc, "tx {s}; tx could not find its own binary", .{version}), "rebuild tx from https://github.com/DeepanshuMishraa/tx, then run tx doctor again");
        return;
    };
    defer alloc.free(self_path);
    try appendCheckOwned(checks, alloc, "install", .ok, try fmt_rt.allocPrint(alloc, "tx {s} at {s} ({s} channel)", .{ version, self_path, channel }));
    const self_real = io_mod.realpathAlloc(alloc, self_path) catch try alloc.dupe(u8, self_path);
    defer alloc.free(self_real);
    const path_env = io_mod.getenv("PATH") orelse return;
    var seen: std.ArrayList([]u8) = .empty;
    defer {
        for (seen.items) |item| alloc.free(item);
        seen.deinit(alloc);
    }
    var it = std.mem.splitScalar(u8, path_env, std.Io.Dir.path.delimiter);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const candidate = try std.Io.Dir.path.join(alloc, &.{ entry, "tx" });
        defer alloc.free(candidate);
        if (!pathExists(candidate)) continue;
        const real = io_mod.realpathAlloc(alloc, candidate) catch continue;
        try noteOtherTx(checks, alloc, &seen, self_real, candidate, real);
    }
}

/// Notes the tx at `candidate`, which resolves to `real`, unless that is the running tx (`self_real`) or one already
/// noted. Takes `real`: it is freed, or kept in `seen`, which the caller frees.
fn noteOtherTx(checks: *std.ArrayList(Check), alloc: Allocator, seen: *std.ArrayList([]u8), self_real: []const u8, candidate: []const u8, real: []u8) !void {
    var known = std.mem.eql(u8, real, self_real);
    for (seen.items) |item| known = known or std.mem.eql(u8, item, real);
    if (known) {
        alloc.free(real);
        return;
    }
    seen.append(alloc, real) catch |err| {
        alloc.free(real);
        return err;
    };
    try appendOtherTxCheck(checks, alloc, candidate);
}

fn appendOtherTxCheck(checks: *std.ArrayList(Check), alloc: Allocator, candidate: []const u8) !void {
    try appendCheckOwnedStaticFix(
        checks,
        alloc,
        "install",
        .warn,
        try fmt_rt.allocPrint(alloc, "another tx at {s} is on PATH; a shell may run it instead of this one", .{candidate}),
        "remove the copy you do not use, so one tx is on PATH",
    );
}

/// TX_ values that startup cannot read and replaces silently. A value that
/// startup refuses, such as an `TX_PERMISSION_MODE` that names no mode, fails
/// its own check (`appendConfigDiagnosticChecks`).
fn appendEnvChecks(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    configured_steps: ?usize,
    default_steps: usize,
) !void {
    if (io_mod.getenv("TX_MAX_AGENT_STEPS")) |raw| if (agent_steps.parseMaxAgentSteps(raw) == null) {
        const used = agent_steps.resolveMaxAgentSteps(configured_steps, default_steps);
        const detail = if (used == 0)
            try fmt_rt.allocPrint(alloc, "TX_MAX_AGENT_STEPS={s} is not a whole number; tx uses no step limit", .{raw})
        else
            try fmt_rt.allocPrint(alloc, "TX_MAX_AGENT_STEPS={s} is not a whole number; tx uses {d}", .{ raw, used });
        try appendCheckOwnedStaticFix(checks, alloc, "env", .warn, detail, "set it to a whole number, or unset it");
    };
}

/// Skill files that skill discovery skips, with their paths.
fn appendSkillChecks(checks: *std.ArrayList(Check), alloc: Allocator, workspace_root: []const u8, root_policy: skill_contract.RootPolicy) !void {
    var loaded = try skill_loading.loadSkills(alloc, workspace_root, root_policy);
    defer loaded.deinit(alloc);
    for (loaded.diagnostics) |diagnostic| try appendSkillDiagnosticCheck(checks, alloc, diagnostic);
}

/// The warning for one skill file that discovery skips. Its fix is fixed text, so only the detail is allocated.
fn appendSkillDiagnosticCheck(checks: *std.ArrayList(Check), alloc: Allocator, diagnostic: skill_runtime.SkillDiagnostic) !void {
    const why: struct { []const u8, []const u8 } = switch (diagnostic.scope) {
        .root => .{ "could not be read, so some skills may be missing", "fix access to that folder" },
        .candidate => switch (diagnostic.cause) {
            .invalid_metadata => .{ "was skipped: its SKILL.md frontmatter is invalid", "use one safe name and a short description in its frontmatter" },
            .linked_candidate_unavailable => .{ "was skipped: its link does not lead to a readable folder", "repair or remove the link" },
            .unreadable => .{ "was skipped: SKILL.md cannot be read", "fix the file type or permissions of SKILL.md" },
            .oversized => .{ "was skipped: its frontmatter is too large", "shorten its name and description" },
        },
    };
    const place = try skillDiagnosticPlace(alloc, diagnostic);
    defer alloc.free(place);
    try appendCheckOwnedStaticFix(checks, alloc, "skills", .warn, try fmt_rt.allocPrint(alloc, "{s} {s}", .{ place, why[0] }), why[1]);
}

/// The place a skill diagnostic names. A mod's skill names its mod, so the
/// person knows which install to fix. The caller owns the result.
fn skillDiagnosticPlace(alloc: Allocator, diagnostic: skill_runtime.SkillDiagnostic) ![]u8 {
    if (diagnostic.source == .mod) {
        if (skill_runtime.modNameOfVersionPath(diagnostic.path)) |name| {
            return fmt_rt.allocPrint(alloc, "mod {s}: {s}", .{ name, diagnostic.path });
        }
    }
    return alloc.dupe(u8, diagnostic.path);
}

/// Profile and theme names defined by two or more enabled mods.
fn appendModAssetChecks(checks: *std.ArrayList(Check), alloc: Allocator, home_tx_dir: ?[]const u8) !void {
    if (comptime build_options.libtx) return;
    // While mods are off, only the user's own theme files are checked.
    const mods_on = experiments.on(.mods);
    const tx_dir = home_tx_dir orelse return;
    const mods_dir = try std.Io.Dir.path.join(alloc, &.{ tx_dir, "mods" });
    defer alloc.free(mods_dir);
    const home_agents = if (io_mod.homeDir()) |h| try profile_paths.agentsDir(alloc, h) else null;
    defer if (home_agents) |dir| alloc.free(dir);
    const user_themes = try std.Io.Dir.path.join(alloc, &.{ tx_dir, "themes" });
    defer alloc.free(user_themes);

    if (mods_on) {
        const profile_clashes = try profiles.findModClashesIn(alloc, home_agents, mods_dir);
        defer {
            for (profile_clashes) |*c| c.deinit(alloc);
            alloc.free(profile_clashes);
        }
        for (profile_clashes) |clash| {
            try appendModClashCheck(checks, alloc, "profiles", "profile", clash.name, clash.mods, "disable or remove one of those mods, or define the profile in ~/.tx/agents");
        }
    }

    // The list /theme reads, so doctor names the same broken files.
    var theme_list = try themes.scanIn(alloc, .{ .user = user_themes, .mods = if (mods_on) mods_dir else null });
    defer theme_list.deinit();
    for (theme_list.clashes) |clash| {
        try appendModClashCheck(checks, alloc, "themes", "theme", clash.name, clash.mods, "disable or remove one of those mods, or place the theme in ~/.tx/themes");
    }
    for (theme_list.entries) |*entry| {
        var broken = themes.brokenOf(entry) orelse continue;
        if (broken.problem == .in_two_mods) continue;
        var detail: std.Io.Writer.Allocating = .init(alloc);
        errdefer detail.deinit();
        try themes.writeBroken(&detail.writer, &broken);
        try detail.writer.writeAll(", so /theme can't use it");
        try appendCheckOwnedStaticFix(checks, alloc, "themes", .warn, try detail.toOwnedSlice(), "fix the file, or remove it");
    }

    if (!mods_on) return;
    var profile_mcp: std.ArrayList(mcp_contract.McpServerConfig) = .empty;
    defer project_config.deinitConfigs(alloc, &profile_mcp);
    const mcp_path = try std.Io.Dir.path.join(alloc, &.{ tx_dir, "mcp.json" });
    defer alloc.free(mcp_path);
    if (config_file.read(alloc, mcp_path) catch null) |json_text| {
        defer alloc.free(json_text);
        var skipped: std.ArrayList(project_config.WorkspaceDiagnostic) = .empty;
        defer {
            for (skipped.items) |*d| d.deinit(alloc);
            skipped.deinit(alloc);
        }
        profile_mcp = project_config.parseProfileServers(alloc, json_text, &skipped) catch .empty;
    }

    const mcp_clashes = try mods_mod.findModMcpClashes(alloc, mods_dir, profile_mcp.items);
    defer {
        for (mcp_clashes) |*c| c.deinit(alloc);
        alloc.free(mcp_clashes);
    }
    for (mcp_clashes) |clash| {
        try appendModClashCheck(checks, alloc, "mcp", "MCP server", clash.server, clash.mods, "disable or remove one of those mods, or define the server in ~/.tx/mcp.json");
    }
}

/// One warning for a name that two or more mods define. `kind` starts its sentence and `fix` is not allocated.
noinline fn appendModClashCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, kind: []const u8, subject: []const u8, mods: []const []const u8, fix: []const u8) !void {
    const mod_list = try joinNames(alloc, mods);
    defer alloc.free(mod_list);
    try appendCheckOwnedStaticFix(checks, alloc, name, .warn, try fmt_rt.allocPrint(alloc, "{s} '{s}' is defined by multiple mods ({s}), so neither loads", .{ kind, subject, mod_list }), fix);
}

fn joinNames(alloc: Allocator, items: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    for (items, 0..) |item, idx| {
        if (idx > 0) try out.writer.writeAll(", ");
        try out.writer.writeAll(item);
    }
    return try out.toOwnedSlice();
}

fn resolveAgentStepLimit(fallback: usize, configured: ?usize) !usize {
    return agent_steps.resolveMaxAgentStepsWithOverride(
        configured,
        fallback,
        io_mod.getenv("TX_MAX_AGENT_STEPS"),
    );
}

fn appendCheck(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: []const u8) !void {
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
    });
}

/// Appends a check that owns its detail and its fix, if it has one. Both are
/// freed when the append fails.
pub fn appendCheckOwnedFix(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: []u8, fix: ?[]u8) !void {
    errdefer alloc.free(detail);
    errdefer if (fix) |owned| alloc.free(owned);
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
        .owned_detail = detail,
        .fix = fix,
        .owned_fix = fix,
    });
}

/// Like `appendCheckOwnedFix`, for a fix that is not allocated.
pub fn appendCheckOwnedStaticFix(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: []u8, fix: []const u8) !void {
    errdefer alloc.free(detail);
    try checks.append(alloc, .{ .name = name, .status = status, .detail = detail, .owned_detail = detail, .fix = fix });
}

/// Like `appendCheckOwnedFix`, for a fix written from `fmt`. `detail` is freed when the fix can't be allocated either.
inline fn appendCheckPrintedFix(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: []u8, comptime fmt: []const u8, args: anytype) !void {
    const fix = fmt_rt.allocPrint(alloc, fmt, args) catch |err| {
        alloc.free(detail);
        return err;
    };
    try appendCheckOwnedFix(checks, alloc, name, status, detail, fix);
}

fn appendCheckOwned(checks: *std.ArrayList(Check), alloc: Allocator, name: []const u8, status: CheckStatus, detail: []u8) !void {
    errdefer alloc.free(detail);
    try checks.append(alloc, .{
        .name = name,
        .status = status,
        .detail = detail,
        .owned_detail = detail,
    });
}

const hook_list_hint = "Run tx hook list for details.";

/// The `hooks` check: ok when hooks are off, or when the hook files load with no problem and the
/// trust file is not refused. Otherwise it warns and names each problem. It never fails doctor.
fn appendHooksCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    enabled: bool,
    workspace_root: []const u8,
    summarize: HookSummaryFn,
) !void {
    if (!enabled) return appendCheck(checks, alloc, "hooks", .ok, "experimental.hooks is off, so no hook runs");
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = io_mod.homeDir() orelse {
        return appendCheckOwnedStaticFix(checks, alloc, "hooks", .warn, try alloc.dupe(u8, "could not read the hook files: no home folder"), hook_list_hint);
    };
    const summary = summarize(arena, enabled, home, workspace_root) catch |err| {
        debug_trace.logf("hooks", "doctor did not read the hooks: {s}", .{@errorName(err)});
        const detail = try fmt_rt.allocPrint(alloc, "could not read the hook files: {s}", .{@errorName(err)});
        return appendCheckOwnedStaticFix(checks, alloc, "hooks", .warn, detail, hook_list_hint);
    };
    if (!summary.trust_refused and summary.problems.len == 0) {
        const detail = if (summary.count == 0)
            try alloc.dupe(u8, "no hooks for this workspace")
        else if (summary.changed == 0)
            try fmt_rt.allocPrint(alloc, "{d} hook{s}: {d} trusted, {d} waiting for trust", .{
                summary.count,
                if (summary.count == 1) "" else "s",
                summary.trusted,
                summary.waiting,
            })
        else
            try fmt_rt.allocPrint(alloc, "{d} hook{s}: {d} trusted, {d} waiting for trust, {d} changed since trusted", .{
                summary.count,
                if (summary.count == 1) "" else "s",
                summary.trusted,
                summary.waiting,
                summary.changed,
            });
        return appendCheckOwned(checks, alloc, "hooks", .ok, detail);
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    if (summary.trust_refused) try out.writer.writeAll("the trust file was refused, so no hook runs");
    for (summary.problems) |problem| {
        if (out.written().len > 0) try out.writer.writeAll("; ");
        if (problem.where.len == 0) {
            try fmt_rt.print(&out.writer, "{s}: {s}", .{ problem.file, problem.message });
        } else {
            try fmt_rt.print(&out.writer, "{s} ({s}): {s}", .{ problem.file, problem.where, problem.message });
        }
    }
    return appendCheckOwnedStaticFix(checks, alloc, "hooks", .warn, try out.toOwnedSlice(), hook_list_hint);
}

fn appendMcpConfigCheck(
    checks: *std.ArrayList(Check),
    alloc: Allocator,
    diagnostic: mcp_contract.ProfileConfigDiagnostic,
) !void {
    switch (diagnostic) {
        .clear => return,
        .warning => |warning| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try fmt_rt.print(
                &out.writer,
                "{s}/mcp.json warning: {s}",
                .{ profile_paths.displayRoot(), @tagName(warning.cause) },
            );
            if (warning.key()) |key| try fmt_rt.print(&out.writer, " key={s}", .{key});
            try fmt_rt.print(
                &out.writer,
                " additional_matches={d}",
                .{warning.additional_matches},
            );
            const fix = switch (warning.cause) {
                .ignored_mcp_servers_alias, .suspicious_server_key => profile_paths.displayText("put each server under \"mcp\" in ~/.tx/mcp.json"),
                .suspicious_key_scan_indeterminate => profile_paths.displayText("check the keys in ~/.tx/mcp.json"),
            };
            try appendCheckOwnedStaticFix(checks, alloc, "mcp_config", .warn, try out.toOwnedSlice(), fix);
            return;
        },
        .failed => |err| {
            const detail = try fmt_rt.allocPrint(
                alloc,
                "failed to load {s}/mcp.json: {s}",
                .{ profile_paths.displayRoot(), @errorName(err) },
            );
            try appendCheckOwnedStaticFix(checks, alloc, "mcp_config", .fail, detail, profile_paths.displayText("fix or remove ~/.tx/mcp.json, then run tx doctor again"));
            return;
        },
    }
}

/// One failure for each issue the MCP config inspection found: a server of
/// `~/.tx/mcp.json` or of the project's `.mcp.json` that does not load
/// (`builtin_mcp.inspectLocalConfig`), which reads the profile as the runtime
/// does, so one bad entry never fails the file (`appendMcpConfigCheck`).
fn appendMcpIssueChecks(checks: *std.ArrayList(Check), alloc: Allocator, issues: []const mcp_health.ConfigurationIssue) !void {
    for (issues) |issue| {
        if (issue.mod_name) |mod_name| {
            try appendCheckPrintedFix(checks, alloc, "mcp_config", .fail, try alloc.dupe(u8, issue.message), "fix {s}/mods/{s}/mod.json, then run tx doctor again", .{ profile_paths.displayRoot(), mod_name });
        } else {
            const fix = if (issue.profile) profile_paths.displayText("fix ~/.tx/mcp.json, then run tx doctor again") else "fix .mcp.json, then run tx doctor again";
            try appendCheckOwnedStaticFix(checks, alloc, "mcp_config", .fail, try alloc.dupe(u8, issue.message), fix);
        }
    }
}

fn formatConfigPresence(alloc: Allocator, user_exists: bool, repo_exists: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("loaded config from ");
    var first = true;
    if (user_exists) {
        if (!first) try out.writer.writeAll(", ");
        first = false;
        try out.writer.writeAll(profile_paths.displayText("~/.tx/settings.json"));
    }
    if (repo_exists) {
        if (!first) try out.writer.writeAll(", ");
        try out.writer.writeAll(".tx.json");
    }
    return try out.toOwnedSlice();
}

fn fileExists(path: []const u8) !bool {
    if (comptime @import("builtin").target.os.tag != .windows) {
        return accessPath(path);
    }
    std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn hasGitMetadata(alloc: Allocator, workspace_root: []const u8) !bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const git_path = fmt_rt.bufPrint(&path_buf, "{s}" ++ std.Io.Dir.path.sep_str ++ ".git", .{workspace_root}) catch {
        const owned = try std.Io.Dir.path.join(alloc, &.{ workspace_root, ".git" });
        defer alloc.free(owned);
        return try fileExists(owned);
    };
    return try fileExists(git_path);
}

fn pathExists(path: []const u8) bool {
    if (comptime @import("builtin").target.os.tag != .windows) {
        return accessPath(path) catch false;
    }

    if (std.Io.Dir.path.isAbsolute(path)) {
        std.Io.Dir.accessAbsolute(io_mod.getIo(), path, .{}) catch return false;
        return true;
    }

    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{}) catch return false;
    return true;
}

fn accessPath(path: []const u8) !bool {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_z = std.mem.printSentinel(&path_buf, "{s}", .{path}, 0) catch return false;
    const rc = std.c.access(path_z.ptr, std.c.F_OK);
    if (rc == 0) return true;
    return switch (std.posix.errno(rc)) {
        .NOENT, .NOTDIR => false,
        .ACCES => false,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn permissionModeLabel(mode: types.PermissionMode) []const u8 {
    return switch (mode) {
        .ask => "ask",
        .auto => "auto",
        .yolo => "full access",
    };
}
