//! `fx config`: show the values set in fx's settings files in git's
//! `key=value` format, and set or unset the plain preferences in the profile.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const builtin_commands = @import("../../builtins/commands.zig");
const cli_flags = @import("cli_flags.zig");
const startup_state = @import("../config/startup_state.zig");
const config_runtime = @import("../config/config_runtime.zig");
const env_settings = @import("../config/env_settings.zig");
const experiments = @import("../config/experiments.zig");
const model_provider = @import("../config/model_provider.zig");
const output_contracts = @import("../output/output_contracts.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const settings_entries = @import("../config/settings_entries.zig");
const settings_keys = @import("../config/settings_keys.zig");
const settings_messages = @import("settings_messages.zig");
const settings_store = @import("../config/settings_store.zig");
const shortcut_rules = @import("../shortcuts/shortcuts.zig");
const text_utils = @import("../shared/text_utils.zig");
const theme = @import("../shared/theme.zig");
const themes = @import("../themes/themes.zig");
const types = @import("../shared/types.zig");
const update_target = @import("../upgrade/update_target.zig");
const compactor = @import("../compactor/compactor.zig");
const tool_result_limits = @import("../tooling/tool_result_limits.zig");

const Allocator = std.mem.Allocator;

fn profileDisplay() []const u8 {
    return profile_paths.displayText("~/.fx/settings.json");
}
pub const project_display = ".fx.json";

pub const Action = enum { list, get, set, unset, schema };

pub const Options = struct {
    action: Action = .list,
    /// The key `get`, `set`, or `unset` names; null for `list`.
    key: ?[]const u8 = null,
    /// The value `set` writes, as typed.
    value: ?[]const u8 = null,
    scope: settings_entries.Scope = .all,
    show_origin: bool = false,
    format: output_contracts.OutputFormat = .text,
    /// `schema --project`: describe `.fx.json` instead of `settings.json`.
    project: bool = false,
};

const ConfigFlag = enum { global, workspace, show_origin, json, project };
const config_flag_ids = cli_flags.idTable(ConfigFlag, builtin_commands.config_parse_options);

/// Parses `fx config [list|get <key>|set <key> <value>|unset <key>]` and its
/// flags. On a key that names no setting, sets `unknown_key` to the part that
/// isn't known; on other mistakes in the words, sets `problem` to what is
/// wrong. A value may start with a dash, as `-5` does. Slices borrow from
/// `args`.
pub fn parseArgs(
    args: []const [:0]const u8,
    unknown_key: *?settings_keys.UnknownPart,
    problem: *?[]const u8,
) error{ InvalidConfigArgs, UnknownConfigSetting, WorkspaceConfigWrite }!Options {
    var options: Options = .{};
    var words: [3][]const u8 = undefined;
    var word_count: usize = 0;
    var parser: cli_flags.Parser = .initDashOperands(builtin_commands.config_parse_options, args);
    while (parser.next() catch return error.InvalidConfigArgs) |item| switch (item) {
        .positional => |word| {
            if (word_count == words.len) return wordsProblem(problem, "takes at most a command, a key, and a value; quote a value with spaces");
            words[word_count] = word;
            word_count += 1;
        },
        .option => |match| switch (config_flag_ids[match.index].?) {
            .global => options.scope = .global,
            .workspace => options.scope = .workspace,
            .show_origin => options.show_origin = true,
            .json => options.format = .json,
            .project => options.project = true,
        },
    };

    if (word_count == 0) {
        if (options.project) return wordsProblem(problem, "--project goes with fx config schema");
        return options;
    }
    options.action = std.meta.stringToEnum(Action, words[0]) orelse
        return wordsProblem(problem, "the first word is list, get, set, unset, or schema");
    if (options.project and options.action != .schema) return wordsProblem(problem, "--project goes with fx config schema");
    switch (options.action) {
        .list, .schema => if (word_count > 1) return wordsProblem(problem, "list and schema take no key"),
        .get, .unset => {
            if (word_count < 2) return wordsProblem(problem, "get and unset need a key, as in fx config get fast_mode");
            if (word_count > 2) return wordsProblem(problem, "get and unset take one key");
        },
        .set => if (word_count < 3) return wordsProblem(problem, if (std.mem.findScalar(u8, words[word_count - 1], '=') != null)
            "set takes the key and the value as two words, as in fx config set fast_mode true"
        else
            "set needs a key and a value, as in fx config set fast_mode true"),
    }
    if (options.action == .list) return options;
    // The schema is already JSON and describes files, not one scope's values.
    if (options.action == .schema) {
        if (options.scope != .all or options.show_origin or options.format == .json) return wordsProblem(problem, "schema takes only --project");
        return options;
    }

    const key = words[1];
    if (key.len == 0) return wordsProblem(problem, "the key is empty");
    if (settings_keys.unknownPart(key)) |part| {
        unknown_key.* = part;
        return error.UnknownConfigSetting;
    }
    options.key = key;
    if (options.action == .get) return options;

    // Writes go to the profile's top level only: fx treats preferences in a
    // workspace override as legacy and removes them when it saves.
    if (options.show_origin) return wordsProblem(problem, "--show-origin goes with list and get");
    if (options.scope == .workspace) return error.WorkspaceConfigWrite;
    if (options.action == .set) options.value = words[2];
    return options;
}

/// The plain preferences `set` and `unset` change, named by their dotted keys.
/// Security and account keys aren't here on purpose: an agent can run
/// `fx config` through its shell tool, so it must not be able to raise its own
/// permissions or swap the model behind permission reviews.
const Writable = enum {
    auto_compact_percent,
    auto_upgrade,
    cache_warming,
    collapse_tool_calls,
    context,
    effort,
    @"experimental.hooks",
    @"experimental.monitor",
    @"experimental.sandbox_execution",
    fast_mode,
    max_agent_steps,
    max_tool_result_bytes,
    message_background,
    @"prompt_history.enabled",
    provider_strict,
    rex_resume_rule,
    rex_session_rename,
    sandbox_project,
    sandbox_team,
    session_titles,
    slash_menu_categories,
    @"sound.attention_required",
    @"sound.max",
    @"sound.turn_end",
    @"status_line.context",
    @"status_line.session",
    @"status_line.workspace",
    theme,
    ultrafast_mode,
    update_channel,
};

pub const Change = struct {
    patch: settings_store.UserSettingsPatch,
    /// The value as it will be saved, or null for `unset`. Strings borrow from
    /// the arguments.
    value: ?std.json.Value,
};

pub const WriteProblem = union(enum) {
    none,
    /// The key isn't changed with `fx config`; what to use instead.
    refused: []const u8,
    /// The value doesn't fit the key; what the key takes.
    invalid_value: []const u8,
    /// The chord is one fx keeps for itself; the chord module says why.
    reserved: shortcut_rules.Reserved,
};

/// The profile change `set` or `unset` makes for `options`. Sets `problem` and
/// fails for a key `fx config` doesn't change or a value the key can't take.
pub fn change(options: Options, problem: *WriteProblem) error{ RefusedConfigSetting, InvalidConfigValue }!Change {
    const key = options.key.?;
    if (shortcutKeyOf(key)) |chord_key| return shortcutChange(options, chord_key, problem);
    if (config_runtime.tool_placement.toolOfKey(key)) |tool| {
        if (options.action == .unset) return .{ .patch = .{ .remove = key }, .value = null };
        const placement = config_runtime.tool_placement.Placement.parse(options.value.?) orelse return invalid(problem, "toolbox or direct");
        return .{
            .patch = .{ .tool_placement = .{ .tool = @tagName(tool), .placement = @tagName(placement) } },
            .value = .{ .string = @tagName(placement) },
        };
    }
    if (secretExperiment(key)) |experiment| return secretChange(options, experiment, problem);
    const writable = std.meta.stringToEnum(Writable, key) orelse {
        problem.* = .{ .refused = ownerHint(key) };
        return error.RefusedConfigSetting;
    };
    if (options.action == .unset) return .{ .patch = .{ .remove = key }, .value = null };

    const raw = options.value.?;
    var patch: settings_store.UserSettingsPatch = .{};
    switch (writable) {
        .effort => {
            patch.effort = types.ReasoningEffort.parse(raw) orelse
                return invalid(problem, "auto or an effort name such as high");
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .update_channel => {
            patch.update_channel = update_target.Channel.parse(raw) orelse return invalid(problem, "stable or dev");
            return .{ .patch = patch, .value = .{ .string = patch.update_channel.?.label() } };
        },
        .sandbox_team => {
            if (!settings_keys.fitsText(.resource_name, raw)) return invalid(problem, resource_name_values);
            patch.sandbox_team = raw;
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .sandbox_project => {
            if (!settings_keys.fitsText(.resource_name, raw)) return invalid(problem, resource_name_values);
            patch.sandbox_project = raw;
            return .{ .patch = patch, .value = .{ .string = raw } };
        },
        .theme => {
            const value = themes.parseValue(raw) orelse return invalid(problem, profile_paths.displayText(theme_values));
            if (value == .named and !themes.validThemeName(value.named)) return invalid(problem, profile_paths.displayText(theme_values));
            const saved = value.text();
            patch.theme = saved;
            return .{ .patch = patch, .value = .{ .string = saved } };
        },
        .max_agent_steps => {
            const steps = std.fmt.parseUnsigned(u32, raw, 10) catch
                return invalid(problem, "a whole number of steps; 0 means no limit");
            patch.max_agent_steps = steps;
            return .{ .patch = patch, .value = .{ .integer = steps } };
        },
        .max_tool_result_bytes => {
            const bytes = std.fmt.parseUnsigned(u32, raw, 10) catch 0;
            if (bytes < tool_result_limits.min_configured_tool_result_bytes) {
                return invalid(problem, "a whole number of bytes, at least 1024");
            }
            patch.max_tool_result_bytes = bytes;
            return .{ .patch = patch, .value = .{ .integer = bytes } };
        },
        .auto_compact_percent => {
            const percent = std.fmt.parseUnsigned(u8, raw, 10) catch 0;
            if (!compactor.isValidPercent(percent)) return invalid(problem, "a whole number from 10 to 80");
            patch.auto_compact_percent = percent;
            return .{ .patch = patch, .value = .{ .integer = percent } };
        },
        else => {},
    }

    const enabled = parseSwitch(raw) orelse return invalid(problem, "true or false");
    switch (writable) {
        .auto_upgrade => patch.auto_upgrade = enabled,
        .cache_warming => patch.cache_warming = enabled,
        .collapse_tool_calls => patch.collapse_tool_calls = enabled,
        .context => patch.context = enabled,
        .@"experimental.hooks" => patch.experimental_hooks = enabled,
        .@"experimental.monitor" => patch.experimental_monitor = enabled,
        .@"experimental.sandbox_execution" => patch.experimental_sandbox_execution = enabled,
        .fast_mode => patch.fast_mode = enabled,
        .message_background => patch.message_background = enabled,
        .@"prompt_history.enabled" => patch.prompt_history_enabled = enabled,
        .provider_strict => patch.provider_strict = enabled,
        .rex_resume_rule => patch.rex_resume_rule = enabled,
        .rex_session_rename => patch.rex_session_rename = enabled,
        .session_titles => patch.session_titles = enabled,
        .slash_menu_categories => patch.slash_menu_categories = enabled,
        .@"sound.attention_required" => patch.notification_attention_required = enabled,
        .@"sound.max" => patch.notification_max = enabled,
        .@"sound.turn_end" => patch.notification_turn_end = enabled,
        .@"status_line.context" => patch.statusline_item = .{ .item = .context, .enabled = enabled },
        .@"status_line.session" => patch.statusline_item = .{ .item = .session, .enabled = enabled },
        .@"status_line.workspace" => patch.statusline_item = .{ .item = .workspace, .enabled = enabled },
        .ultrafast_mode => patch.ultrafast_mode = enabled,
        .effort, .update_channel, .theme, .max_agent_steps, .max_tool_result_bytes, .auto_compact_percent, .sandbox_team, .sandbox_project => unreachable,
    }
    return .{ .patch = patch, .value = .{ .bool = enabled } };
}

const theme_values = settings_keys.find("theme").?.description;
const resource_name_values = "1 to 100 letters, digits, -, _, or .; the names . and .. are not allowed";

const secret_prefix = "experimental.";

/// The experiment a secret `experimental.<name>` key names, or null. These keys
/// stay out of `Writable`, which completion, hints, and `settable` read.
fn secretExperiment(key: []const u8) ?experiments.Experiment {
    if (!std.mem.startsWith(u8, key, secret_prefix)) return null;
    return std.meta.stringToEnum(experiments.Experiment, key[secret_prefix.len..]);
}

fn secretChange(options: Options, experiment: experiments.Experiment, problem: *WriteProblem) error{InvalidConfigValue}!Change {
    if (options.action == .unset) return .{ .patch = .{ .remove = options.key.? }, .value = null };
    const enabled = parseSwitch(options.value.?) orelse return invalid(problem, "true or false");
    var patch: settings_store.UserSettingsPatch = .{};
    switch (experiment) {
        .mods => patch.experimental_mods = enabled,
        .google => patch.experimental_google = enabled,
    }
    return .{ .patch = patch, .value = .{ .bool = enabled } };
}

fn invalid(problem: *WriteProblem, expected: []const u8) error{InvalidConfigValue} {
    problem.* = .{ .invalid_value = expected };
    return error.InvalidConfigValue;
}

fn parseSwitch(raw: []const u8) ?bool {
    if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "on")) return true;
    if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "off")) return false;
    return null;
}

fn wordsProblem(problem: *?[]const u8, text: []const u8) error{InvalidConfigArgs} {
    problem.* = text;
    return error.InvalidConfigArgs;
}

/// Whether `fx config set` and `unset` change `key`.
pub fn settable(key: []const u8) bool {
    return std.meta.stringToEnum(Writable, key) != null or
        config_runtime.tool_placement.toolOfKey(key) != null or
        shortcutKeyOf(key) != null;
}

const shortcut_prefix = "shortcuts.";
const shortcut_json_buffer_bytes = 16 * 1024;
const shortcut_value_expected = "an fx command line such as \"/fast\", or a model preset {\"provider\",\"model\",\"effort\",\"fast_mode\"}";

/// The entry key a `shortcuts.<key>` setting names, or null for any other key.
/// `shortcuts` alone is not an entry, so the whole object can't be replaced.
fn shortcutKeyOf(key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, key, shortcut_prefix)) return null;
    const rest = key[shortcut_prefix.len..];
    return if (rest.len == 0) null else rest;
}

/// A chord travels in the patch as a value, and the store spells it when it
/// writes, so no slice points at a buffer that this function is about to lose.
/// A key that is no chord, such as a malformed entry, is removed as written.
/// The value is either one command line, such as `/fast`, or a preset's JSON.
fn shortcutChange(options: Options, entry: []const u8, problem: *WriteProblem) error{ RefusedConfigSetting, InvalidConfigValue }!Change {
    if (options.action == .unset) {
        const patch: settings_store.ShortcutPatch = if (unsetChord(entry)) |chord|
            .{ .chord = chord, .action_json = null, .check = checkShortcutMap }
        else
            .{ .key = entry, .action_json = null, .check = checkShortcutMap };
        return .{ .patch = .{ .shortcut = patch }, .value = null };
    }
    const chord = shortcut_rules.Chord.parseChecked(entry) catch |err| switch (err) {
        error.Malformed => return invalid(problem, "a key chord such as ctrl+1 or alt+m"),
        error.Reserved => return refuseReserved(problem, entry),
    };
    const raw = options.value.?;
    if (startsPreset(raw)) {
        try validatePresetText(raw, problem);
        const patch: settings_store.ShortcutPatch = .{ .chord = chord, .action_json = raw, .check = checkShortcutMap };
        return .{ .patch = .{ .shortcut = patch }, .value = .{ .string = raw } };
    }
    shortcut_rules.validateAction(.{ .string = raw }, builtin_commands.shortcutMayBind) catch |err| switch (err) {
        error.RefusedCommand => {
            problem.* = .{ .refused = "this command is not available from shortcuts; type it yourself if you intend to run it" };
            return error.RefusedConfigSetting;
        },
        else => return invalid(problem, shortcut_value_expected),
    };
    const patch: settings_store.ShortcutPatch = .{ .chord = chord, .action_json = null, .command = raw, .check = checkShortcutMap };
    return .{ .patch = .{ .shortcut = patch }, .value = .{ .string = raw } };
}

/// The chord an unset removes by identity. A reserved chord is found in the
/// table, so an entry spelled in another case is still removed; a key that is no
/// chord at all is removed by its raw name.
fn unsetChord(entry: []const u8) ?shortcut_rules.Chord {
    return shortcut_rules.Chord.parseChecked(entry) catch |err| switch (err) {
        error.Malformed => null,
        error.Reserved => if (shortcut_rules.reservedEntry(entry)) |reserved| reserved.chord else null,
    };
}

/// Refuses a chord fx keeps for itself, with the reason from the chord module.
fn refuseReserved(problem: *WriteProblem, entry: []const u8) error{RefusedConfigSetting} {
    problem.* = if (shortcut_rules.reservedEntry(entry)) |reserved|
        WriteProblem{ .reserved = reserved }
    else
        WriteProblem{ .refused = "that key is reserved for fx" };
    return error.RefusedConfigSetting;
}

/// Whether a set value is a preset object rather than a command line.
fn startsPreset(raw: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trim(u8, raw, " \t\r\n"), "{");
}

fn validatePresetText(raw: []const u8, problem: *WriteProblem) error{InvalidConfigValue}!void {
    var buffer: [shortcut_json_buffer_bytes]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const value = std.json.parseFromSliceLeaky(std.json.Value, fixed.allocator(), raw, .{}) catch
        return invalid(problem, shortcut_value_expected);
    shortcut_rules.validateAction(value, builtin_commands.shortcutMayBind) catch return invalid(problem, shortcut_value_expected);
}

/// The check the settings store runs on the whole `shortcuts` object after a
/// write: the same grammar `parseJsonObjectInto` applies at load time.
fn checkShortcutMap(shortcuts: std.json.Value) bool {
    shortcut_rules.validateJsonObject(shortcuts, builtin_commands.shortcutMayBind) catch return false;
    return true;
}

/// "set a, b, or c" for every key in `Writable` under `group`, such as
/// `sound`, so a switch added to `Writable` shows in its group's hint without
/// a second list.
fn groupHint(comptime group: []const u8) []const u8 {
    return comptime blk: {
        var names: []const []const u8 = &.{};
        for (@typeInfo(Writable).@"enum".field_names) |name| {
            if (std.mem.startsWith(u8, name, group ++ ".")) names = names ++ .{name};
        }
        if (names.len == 0) @compileError("fx config sets no key under " ++ group);
        var text: []const u8 = "set ";
        for (names, 0..) |name, index| {
            if (index > 0) text = text ++ if (index + 1 < names.len) ", " else if (names.len > 2) ", or " else " or ";
            text = text ++ name;
        }
        const hint = text;
        break :blk hint;
    };
}

/// What to use instead of `fx config` for a setting it doesn't change.
fn ownerHint(key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "experimental")) return groupHint("experimental");
    const head = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    const hints = [_]struct { keys: []const []const u8, hint: []const u8 }{
        .{ .keys = &.{ "model", "models", "codex_model", "grok_model" }, .hint = "use /model in a session" },
        .{ .keys = &.{"provider"}, .hint = "use fx provider <name>" },
        .{ .keys = &.{"permission_mode"}, .hint = "use /permissions in a session, or --permission-mode for one run" },
        .{ .keys = &.{"permission"}, .hint = "use /permissions in a session" },
        .{ .keys = &.{"credential_source"}, .hint = "use fx login" },
        .{ .keys = &.{"review_model"}, .hint = profile_paths.displayText("edit ~/.fx/settings.json, or set FX_REVIEW_MODEL for one run") },
        .{ .keys = &.{ "workspaces", "additional_directories" }, .hint = "use fx workspace" },
        .{ .keys = &.{ "enabledMcpjsonServers", "disabledMcpjsonServers" }, .hint = "use fx mcp approve or reject" },
        .{ .keys = &.{"enableAllProjectMcpServers"}, .hint = "use /trust in a session" },
        .{ .keys = &.{"context_limits"}, .hint = profile_paths.displayText("use --context-limit for one run, or edit ~/.fx/settings.json") },
        .{ .keys = &.{"provider_order"}, .hint = profile_paths.displayText("use --provider-order for one run, or edit ~/.fx/settings.json") },
        .{ .keys = &.{ "yolo_acknowledged", "fast_mode_model_bound", "skill_match_fuzzy" }, .hint = "fx manages it" },
        .{ .keys = &.{"status_line"}, .hint = groupHint("status_line") },
        .{ .keys = &.{"sound"}, .hint = groupHint("sound") },
        .{ .keys = &.{"prompt_history"}, .hint = groupHint("prompt_history") },
        .{ .keys = &.{"tool_placement"}, .hint = "set tool_placement.<tool> to toolbox or direct, for one of " ++ config_runtime.tool_placement.movable_list },
        .{ .keys = &.{"shortcuts"}, .hint = "set shortcuts.<chord> to a command such as /fast or a model preset, or unset it" },
    };
    for (hints) |entry| {
        for (entry.keys) |name| {
            if (std.mem.eql(u8, name, head)) return entry.hint;
        }
    }
    return profile_paths.displayText("edit ~/.fx/settings.json");
}

/// `can't change permission_mode with fx config; use /permissions ...` or
/// `invalid value for fast_mode: maybe (use true or false)`, where `via` names
/// the surface, such as `fx config` or `--config`. Caller owns the result.
/// Why `fx config set theme` must not save `patch`'s theme, or null when it
/// can: a name no theme source has, or a theme file that does not load. It
/// reads the theme folders, which `change` leaves alone. The caller owns the
/// message.
pub fn checkThemeValue(alloc: Allocator, patch: settings_store.UserSettingsPatch) !?[]u8 {
    const raw = patch.theme orelse return null;
    const value = themes.parseValue(raw) orelse return null;
    if (value != .named) return null;
    // No terminal to ask: the setting is checked as a dark terminal reads it.
    const result = try themes.check(alloc, value.named, false);
    if (result == .loads) return null;
    var message: std.Io.Writer.Allocating = .init(alloc);
    errdefer message.deinit();
    try message.writer.print("invalid value for theme: {f} (", .{text_utils.terminalSafe(value.named)});
    switch (result) {
        .broken => |*broken| {
            try themes.writeBroken(&message.writer, broken);
            try message.writer.writeAll("; fix the file, or use another theme)");
        },
        else => {
            var list = try themes.scanProfile(alloc);
            defer list.deinit();
            try message.writer.writeAll("use ");
            try themes.writeChoices(&message.writer, &list);
            try message.writer.writeAll(")");
        },
    }
    return try message.toOwnedSlice();
}

pub fn formatWriteProblem(alloc: Allocator, key: []const u8, value: ?[]const u8, problem: WriteProblem, via: []const u8) ![]u8 {
    return switch (problem) {
        .none => alloc.dupe(u8, key),
        .refused => |hint| alloc.print("can't change {f} with {s}; {s}", .{ text_utils.terminalSafe(key), via, hint }),
        .invalid_value => |expected| alloc.print("invalid value for {f}: {f} (use {s})", .{ text_utils.terminalSafe(key), text_utils.terminalSafe(value orelse ""), expected }),
        .reserved => |entry| formatReserved(alloc, key, via, entry),
    };
}

fn formatReserved(alloc: Allocator, key: []const u8, via: []const u8, entry: shortcut_rules.Reserved) ![]u8 {
    var buffer: [shortcut_rules.max_reason_bytes]u8 = undefined;
    const why = entry.chord.reservedMessage(&buffer) orelse "that key is reserved for fx";
    return alloc.print("can't change {f} with {s}; {s}", .{ text_utils.terminalSafe(key), via, why });
}

pub const OverrideProblem = union(enum) {
    none,
    /// The argument isn't `key=value`.
    malformed,
    unknown: settings_keys.UnknownPart,
    write: struct { key: []const u8, value: []const u8, problem: WriteProblem },
};

const one_run_sandbox_keys = [_][]const u8{
    settings_keys.sandbox_team_key,
    settings_keys.sandbox_project_key,
};
const one_run_sandbox_reason = "the sandbox destination is saved with fx config set, never for one run";

fn oneRunOverrideRefusal(key: []const u8) ?[]const u8 {
    if (shortcutKeyOf(key) != null) return "shortcuts are saved with fx config set, never for one run";
    // fx reads these once from the profile file, so a one-run value would do nothing.
    if (secretExperiment(key) != null) return "this setting is saved with fx config set, never for one run";
    for (one_run_sandbox_keys) |name| {
        if (std.mem.eql(u8, key, name)) return one_run_sandbox_reason;
    }
    return null;
}

/// Parses one `--config key=value` for `fx ask`, with the keys, values, and
/// checks of `fx config set`. On failure, `problem` says why. Slices borrow
/// from `text`.
pub fn parseOverride(text: []const u8, problem: *OverrideProblem) error{InvalidConfigOverride}!config_runtime.SettingOverride {
    const at = std.mem.findScalar(u8, text, '=') orelse return overrideProblem(problem, .malformed);
    const key = text[0..at];
    const value = text[at + 1 ..];
    if (key.len == 0) return overrideProblem(problem, .malformed);
    if (settings_keys.unknownPart(key)) |part| return overrideProblem(problem, .{ .unknown = part });
    if (oneRunOverrideRefusal(key)) |reason| {
        return overrideProblem(problem, .{ .write = .{
            .key = key,
            .value = value,
            .problem = .{ .refused = reason },
        } });
    }
    var write_problem: WriteProblem = .none;
    const planned = change(.{ .action = .set, .key = key, .value = value }, &write_problem) catch
        return overrideProblem(problem, .{ .write = .{ .key = key, .value = value, .problem = write_problem } });
    return .{ .key = key, .value = planned.value.? };
}

fn overrideProblem(problem: *OverrideProblem, why: OverrideProblem) error{InvalidConfigOverride} {
    problem.* = why;
    return error.InvalidConfigOverride;
}

/// The message for a rejected `--config` value, such as `--config needs
/// key=value` or `unknown setting fast_mdoe (did you mean fast_mode?)`.
/// Caller owns the result.
pub fn formatOverrideProblem(alloc: Allocator, problem: OverrideProblem) ![]u8 {
    return switch (problem) {
        .none, .malformed => alloc.dupe(u8, "--config needs key=value, such as --config fast_mode=on"),
        .unknown => |part| settings_messages.formatUnknownPath(alloc, part),
        .write => |bad| formatWriteProblem(alloc, bad.key, bad.value, bad.problem, "--config"),
    };
}

pub const Loaded = struct {
    profile: ?std.json.Parsed(std.json.Value) = null,
    project: ?std.json.Parsed(std.json.Value) = null,
    entries: settings_entries.Entries,
    unknown: []output_contracts.ConfigUnknownSetting,
    /// Holds the values of the `FX_*` entries.
    env: std.heap.ArenaAllocator,

    pub fn deinit(self: *Loaded, alloc: Allocator) void {
        alloc.free(self.unknown);
        self.entries.deinit(alloc);
        self.env.deinit();
        if (self.project) |*parsed| parsed.deinit();
        if (self.profile) |*parsed| parsed.deinit();
        self.* = undefined;
    }
};

/// Reads the settings files in `paths` and collects the entries and unknown
/// keys for `scope`. Without a scope, the `FX_*` setting overrides set in this
/// process come last, as fx applies them. When a file can't be read or parsed,
/// sets `failed_file` to its display name and returns the error. Caller deinits
/// the result.
pub fn load(
    alloc: Allocator,
    paths: config_runtime.Paths,
    workspace_root: []const u8,
    scope: settings_entries.Scope,
    failed_file: *?[]const u8,
) !Loaded {
    var profile: ?std.json.Parsed(std.json.Value) = null;
    errdefer if (profile) |*parsed| parsed.deinit();
    if (paths.user_settings) |path| {
        failed_file.* = profileDisplay();
        profile = try config_runtime.readSettingsFileJson(alloc, path);
    }
    var project: ?std.json.Parsed(std.json.Value) = null;
    errdefer if (project) |*parsed| parsed.deinit();
    if (scope == .all) {
        failed_file.* = project_display;
        project = try config_runtime.readSettingsFileJson(alloc, paths.workspace_settings);
    }
    failed_file.* = null;

    var entries = try settings_entries.collect(alloc, .{
        .profile = if (profile) |parsed| parsed.value else null,
        .project = if (project) |parsed| parsed.value else null,
        .workspace_root = workspace_root,
    }, scope);
    errdefer entries.deinit(alloc);

    var env: std.heap.ArenaAllocator = .init(alloc);
    errdefer env.deinit();
    if (scope == .all) {
        const overrides = try env_settings.collect(env.allocator(), savedProvider(entries.items));
        try settings_entries.appendEnv(alloc, &entries, overrides);
    }

    var unknown: std.ArrayList(output_contracts.ConfigUnknownSetting) = .empty;
    errdefer unknown.deinit(alloc);
    if (profile) |parsed| {
        const found = try settings_keys.findUnknown(alloc, parsed.value, .profile);
        defer alloc.free(found);
        for (found) |key| {
            const shown = if (key.workspace) |workspace|
                scope != .global and std.mem.eql(u8, workspace, workspace_root)
            else
                scope != .workspace;
            if (shown) try unknown.append(alloc, unknownSetting(key, profileDisplay()));
        }
    }
    if (project) |parsed| {
        const found = try settings_keys.findUnknown(alloc, parsed.value, .project);
        defer alloc.free(found);
        for (found) |key| try unknown.append(alloc, unknownSetting(key, project_display));
    }

    return .{
        .profile = profile,
        .project = project,
        .entries = entries,
        .unknown = try unknown.toOwnedSlice(alloc),
        .env = env,
    };
}

/// A key's value in a run, as `fx config` reports it.
pub const Effective = union(enum) {
    /// fx resolves the key where `fx config` doesn't look, so it reports the
    /// value the files set.
    unresolved,
    /// fx uses no value, such as an unset theme.
    none,
    value: std.json.Value,
};

/// The keys `fx config` reads from the resolved state instead of the files.
/// A test checks that each plain key is here or in `files_only_keys`.
pub const resolved_keys = [_][]const u8{
    "auto_compact_percent",           "auto_upgrade",           "cache_warming",
    "collapse_tool_calls",            "context",                "effort",
    "experimental.hooks",             "experimental.monitor",   "experimental.sandbox_execution",
    "experimental.workspace_capture", "fast_mode",              "first_call_tool_choice",
    "max_agent_steps",                "max_tool_result_bytes",  "message_background",
    "permission_mode",                "prompt_history.enabled", "provider",
    "provider_order",                 "provider_strict",        "review_model",
    "rex_resume_rule",                "rex_session_rename",     "sandbox_project",
    "sandbox_team",                   "session_titles",         "slash_menu_categories",
    "sound.attention_required",       "sound.max",              "sound.turn_end",
    "status_line.context",            "status_line.session",    "status_line.workspace",
    "theme",                          "ultrafast_mode",         "update_channel",
};

/// The value a run uses for `key`, read from a state that
/// `startup_state.resolveSettings` filled; `provider` is the provider the run
/// selects. Strings borrow from `state`, and `arena` holds anything built here.
pub fn effectiveValue(
    arena: Allocator,
    state: *const startup_state.StartupState,
    provider: model_provider.ProviderId,
    key: []const u8,
) Allocator.Error!Effective {
    const eql = std.mem.eql;
    if (eql(u8, key, "auto_compact_percent")) return integer(arena, state.auto_compact_percent);
    if (eql(u8, key, "auto_upgrade")) return boolean(state.auto_upgrade);
    if (eql(u8, key, "collapse_tool_calls")) return boolean(state.collapse_tool_calls);
    if (eql(u8, key, "context")) return boolean(state.context_enabled);
    if (eql(u8, key, "effort")) return string(state.effort.label());
    if (eql(u8, key, "experimental.monitor")) return boolean(state.monitor);
    if (eql(u8, key, "experimental.sandbox_execution")) return boolean(state.sandbox_execution);
    if (eql(u8, key, "experimental.workspace_capture")) return boolean(state.workspace_capture);
    if (eql(u8, key, "fast_mode")) return boolean(state.fast_mode);
    if (eql(u8, key, "first_call_tool_choice")) return string(state.first_call_tool_choice.label());
    if (eql(u8, key, "max_agent_steps")) return integer(arena, state.agent_step_limit);
    if (eql(u8, key, "max_tool_result_bytes")) return integer(arena, state.max_tool_result_bytes);
    if (eql(u8, key, "permission_mode")) return string(state.permission_mode.label());
    if (eql(u8, key, "experimental.hooks")) return boolean(state.experimental_hooks);
    if (eql(u8, key, "prompt_history.enabled")) return boolean(state.prompt_history_enabled);
    if (eql(u8, key, "provider")) return string(try arena.dupe(u8, provider.label()));
    if (eql(u8, key, "provider_order")) {
        if (state.provider_order.len == 0) return .none;
        var array: std.json.Array = .init(arena);
        for (state.provider_order) |slug| try array.append(.{ .string = slug });
        return .{ .value = .{ .array = array } };
    }
    if (eql(u8, key, "provider_strict")) return boolean(state.provider_strict);
    if (eql(u8, key, "review_model")) return if (state.review_model.len == 0) .none else string(state.review_model);
    if (eql(u8, key, "rex_resume_rule")) return boolean(state.rex_resume_rule);
    if (eql(u8, key, settings_keys.sandbox_project_key)) return if (state.sandbox_project.len == 0) .none else string(state.sandbox_project);
    if (eql(u8, key, settings_keys.sandbox_team_key)) return if (state.sandbox_team.len == 0) .none else string(state.sandbox_team);
    if (eql(u8, key, "session_titles")) return boolean(state.session_title_generation);
    if (eql(u8, key, "cache_warming")) return boolean(state.cache_warming);
    if (eql(u8, key, "rex_session_rename")) return boolean(state.rex_session_rename);
    if (eql(u8, key, "message_background")) return boolean(state.message_background);
    if (eql(u8, key, "slash_menu_categories")) return boolean(state.slash_menu_categories);
    const sound_default = @import("../notifications/sound.zig").default_enabled;
    if (eql(u8, key, "sound.attention_required")) return boolean(state.notification_attention_required orelse sound_default);
    if (eql(u8, key, "sound.max")) return boolean(state.notification_max);
    if (eql(u8, key, "sound.turn_end")) return boolean(state.notification_turn_end orelse sound_default);
    if (eql(u8, key, "status_line.context")) return boolean(state.statusline_context);
    if (eql(u8, key, "status_line.session")) return boolean(state.statusline_session);
    if (eql(u8, key, "status_line.workspace")) return boolean(state.statusline_workspace);
    if (eql(u8, key, "theme")) {
        if (startup_state.themeEnvOverride()) |value| return string(value);
        return if (state.theme) |value| string(value) else .none;
    }
    if (eql(u8, key, "ultrafast_mode")) return boolean(state.ultrafast_mode);
    if (eql(u8, key, "update_channel")) return string(state.update_channel.label());
    if (config_runtime.tool_placement.toolOfKey(key)) |tool| {
        return string(@tagName(config_runtime.tool_placement.placementOf(state.tool_placement, tool)));
    }
    if (shortcutKeyOf(key)) |entry| {
        // The file's lines show only for a chord a run uses; an entry fx ignores
        // shows nothing, and `fx doctor` names it.
        const split = splitShortcutEntry(entry) orelse return .none;
        return if (state.personal_shortcuts) |map| (if (map.find(split.chord) != null) .unresolved else .none) else .none;
    }
    return .unresolved;
}

/// A `shortcuts.` entry split into its chord and the field after it. A chord
/// may end in a dot, so the whole text is tried as a chord first; otherwise the
/// field starts at the last dot, as in `ctrl+..action`. `suffix` is "" or
/// ".field", borrowed from the text.
const ShortcutEntry = struct {
    chord: shortcut_rules.Chord,
    suffix: []const u8,
};

fn splitShortcutEntry(entry: []const u8) ?ShortcutEntry {
    if (shortcut_rules.Chord.parse(entry)) |chord| return .{ .chord = chord, .suffix = "" };
    const dot = std.mem.findScalarLast(u8, entry, '.') orelse return null;
    const chord = shortcut_rules.Chord.parse(entry[0..dot]) orelse return null;
    return .{ .chord = chord, .suffix = entry[dot..] };
}

/// The text after `shortcuts.` in `key`, or null when `key` isn't under it.
fn shortcutRest(key: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, key, shortcut_prefix)) return null;
    return key[shortcut_prefix.len..];
}

pub fn sameEntryKey(entry_key: []const u8, requested_key: []const u8) bool {
    if (std.mem.eql(u8, entry_key, requested_key)) return true;
    const entry = splitShortcutEntry(shortcutRest(entry_key) orelse return false) orelse return false;
    const query = splitShortcutEntry(shortcutRest(requested_key) orelse return false) orelse return false;
    return entry.chord.eql(query.chord) and std.mem.eql(u8, entry.suffix, query.suffix);
}

/// The entries `fx config get <key>` shows. A shortcut key matches by its chord
/// in any spelling, such as `ALT+ctrl+k`, and by its field; the file's own
/// keys are shown as written. Any other key uses the plain dotted lookup.
pub fn lookupEntries(alloc: Allocator, entries: []const settings_entries.Entry, key: []const u8) ![]settings_entries.Entry {
    const rest = shortcutRest(key) orelse return settings_entries.lookup(alloc, entries, key);
    const query = splitShortcutEntry(rest) orelse return settings_entries.lookup(alloc, entries, key);
    var found: std.ArrayList(settings_entries.Entry) = .empty;
    errdefer found.deinit(alloc);
    for (entries, 0..) |entry, index| {
        if (!shortcutEntryMatches(entry.key, query)) continue;
        if (overriddenByLater(entries[index + 1 ..], entry.key)) continue;
        try found.append(alloc, entry);
    }
    return found.toOwnedSlice(alloc);
}

fn shortcutEntryMatches(entry_key: []const u8, query: ShortcutEntry) bool {
    const rest = shortcutRest(entry_key) orelse return false;
    const split = splitShortcutEntry(rest) orelse return false;
    if (!split.chord.eql(query.chord)) return false;
    if (query.suffix.len == 0) return true;
    if (!std.mem.startsWith(u8, split.suffix, query.suffix)) return false;
    return split.suffix.len == query.suffix.len or split.suffix[query.suffix.len] == '.';
}

fn overriddenByLater(later: []const settings_entries.Entry, key: []const u8) bool {
    for (later) |entry| {
        if (sameEntryKey(entry.key, key)) return true;
    }
    return false;
}

fn boolean(value: bool) Effective {
    return .{ .value = .{ .bool = value } };
}

fn string(value: []const u8) Effective {
    return .{ .value = .{ .string = value } };
}

fn integer(arena: Allocator, value: usize) Allocator.Error!Effective {
    if (std.math.cast(i64, value)) |fits| return .{ .value = .{ .integer = fits } };
    return .{ .value = .{ .number_string = try arena.print("{d}", .{value}) } };
}

/// The entries `fx config get` looks a key up in when no scope is chosen.
/// `set` holds the values the files and `FX_*` variables set, lowest
/// precedence first. Every resolved key gets the value a run uses, labeled
/// with the highest layer that sets that value, or `default` when none does,
/// as when nothing sets it or fx rejects or ignores what a file says. A key
/// fx doesn't resolve keeps its last entry in `set`. Everything is in `arena`.
pub fn effectiveEntries(
    arena: Allocator,
    state: *const startup_state.StartupState,
    provider: model_provider.ProviderId,
    set: []const settings_entries.Entry,
) ![]settings_entries.Entry {
    var out: std.ArrayList(settings_entries.Entry) = .empty;
    var seen: collections.StringArrayMap(void) = .empty;
    for (set) |entry| {
        if (seen.contains(entry.key)) continue;
        try seen.put(arena, entry.key, {});
        switch (try effectiveValue(arena, state, provider, entry.key)) {
            .unresolved => try out.append(arena, lastEntry(set, entry.key)),
            .none => {},
            .value => |value| try out.append(arena, labeled(set, entry.key, value)),
        }
    }
    for (resolved_keys ++ config_runtime.tool_placement.setting_keys) |key| {
        if (seen.contains(key)) continue;
        switch (try effectiveValue(arena, state, provider, key)) {
            .value => |value| try out.append(arena, .{ .key = key, .value = value, .origin = .default }),
            .none, .unresolved => {},
        }
    }
    return out.toOwnedSlice(arena);
}

fn lastEntry(set: []const settings_entries.Entry, key: []const u8) settings_entries.Entry {
    var index = set.len;
    while (index > 0) {
        index -= 1;
        if (std.mem.eql(u8, set[index].key, key)) return set[index];
    }
    unreachable;
}

/// `value` labeled with the highest layer in `set` that sets it.
fn labeled(set: []const settings_entries.Entry, key: []const u8, value: std.json.Value) settings_entries.Entry {
    var index = set.len;
    while (index > 0) {
        index -= 1;
        const entry = set[index];
        if (!std.mem.eql(u8, entry.key, key)) continue;
        if (sameValue(key, entry.value, value)) return .{ .key = key, .value = value, .origin = entry.origin, .variable = entry.variable };
    }
    return .{ .key = key, .value = value, .origin = .default };
}

/// Whether a file's `raw` value is the resolved `value`. Words are compared
/// after the runtime's own parse, so an older spelling such as `yolo` matches
/// `full-access`.
fn sameValue(key: []const u8, raw: std.json.Value, value: std.json.Value) bool {
    switch (raw) {
        .string => |text| if (value == .string) {
            const eql = std.mem.eql;
            if (eql(u8, key, "permission_mode")) {
                const mode = types.PermissionMode.parse(text) orelse return false;
                return eql(u8, mode.label(), value.string);
            }
            if (eql(u8, key, "effort")) {
                const effort = types.ReasoningEffort.parse(text) orelse return false;
                return eql(u8, effort.label(), value.string);
            }
            return eql(u8, text, value.string);
        },
        else => {},
    }
    return jsonEqual(raw, value);
}

fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .integer => |x| b == .integer and b.integer == x,
        .float => |x| b == .float and b.float == x,
        .number_string => |x| b == .number_string and std.mem.eql(u8, x, b.number_string),
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| blk: {
            if (b != .array or b.array.items.len != x.items.len) break :blk false;
            for (x.items, b.array.items) |left, right| if (!jsonEqual(left, right)) break :blk false;
            break :blk true;
        },
        .object => false,
    };
}

/// The provider the settings files choose, which `FX_MODEL` applies to unless
/// `FX_PROVIDER` picks another.
fn savedProvider(entries: []const settings_entries.Entry) model_provider.ProviderId {
    var index = entries.len;
    while (index > 0) {
        index -= 1;
        if (!std.mem.eql(u8, entries[index].key, "provider")) continue;
        return model_provider.parse_saved(entries[index].value) catch .gateway;
    }
    return .gateway;
}

fn unknownSetting(key: settings_keys.UnknownKey, file: []const u8) output_contracts.ConfigUnknownSetting {
    return .{ .key = key, .file = file, .suggestion = settings_messages.closest(key.name, key.known) };
}

/// Why a settings file couldn't be loaded, in words, as in
/// `~/.fx/settings.json can't be read: permission denied`.
pub fn loadFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.StreamTooLong => "is larger than 64 KiB",
        error.SyntaxError, error.UnexpectedEndOfInput, error.InvalidNumber => "isn't valid JSON",
        error.DurablePathUnsafe => "can't be read: " ++ unsafe_settings_path,
        error.AccessDenied, error.PermissionDenied => "can't be read: permission denied",
        error.NotDir => "can't be read: a folder in its path is a file",
        else => "can't be read",
    };
}

/// Why saving the profile's settings file failed, in words, with what to do
/// where there is something, as in `failed to save ~/.fx/settings.json:
/// another fx is saving settings; try again`.
pub fn saveFailureReason(err: anyerror) []const u8 {
    return switch (err) {
        error.DurablePathUnsafe => unsafe_settings_path,
        error.SettingsPrimaryTooLarge, error.FileTooBig => "it is larger than 64 KiB; remove settings you no longer use",
        error.SettingsLockBusy => "another fx is saving settings; try again",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.ReadOnlyFileSystem => "the disk is read-only",
        error.NoSpaceLeft => "the disk is full",
        error.NotDir => "a folder in its path is a file",
        error.PrivateStatePermissionsUnsupported => "the file system can't keep the file private",
        error.InvalidSettingsFormat => "it isn't valid JSON; fix it or move it aside",
        error.ShortcutOccupied => "that key already has a shortcut; unset it first",
        error.ShortcutsMalformed => "shortcuts isn't an object; edit ~/.fx/settings.json",
        error.ShortcutInvalid => "the shortcuts would not load; fix or unset the invalid entry first",
        else => @errorName(err),
    };
}

const unsafe_settings_path = "fx keeps settings only in a regular file in a folder it owns, not through a symlink or a hard link";
