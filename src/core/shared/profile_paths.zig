const std = @import("std");

const Allocator = std.mem.Allocator;

pub const root_dir_name = ".tx";
pub const auth_file_name = "auth.json";
pub const chatgpt_auth_file_name = "chatgpt-auth.json";
pub const grok_auth_file_name = "grok-auth.json";
pub const google_auth_file_name = "google-auth.json";
pub const api_key_file_name = "api-key";
pub const gemini_api_key_file_name = "gemini-api-key";
pub const sessions_dir_name = "sessions";
const hosts_dir_name = "hosts";
/// Side folders older v2 sessions kept (D27): v1's per-session layout, one
/// folder per session id. A session moves out on its first open (D47).
pub const session_files_dir_name = "session-files";
/// Hosted terminal state of v2 sessions, one folder per session id (D45).
pub const terminal_dir_name = "terminal";
pub const prompt_history_file_name = "history.jsonl";
pub const backups_dir_name = "backups";
/// Workspace file index snapshots, one `<sha256>.idx` per listing.
pub const file_index_dir_name = "file-index";
pub const mcp_credentials_dir_name = "mcp-credentials";

const settings_file_name = "settings.json";
const mcp_config_file_name = "mcp.json";
const managed_skills_dir_name = "skills";
const mods_dir_name = "mods";
const logs_dir_name = "logs";
const trace_log_file_name = "trace.log";
const recordings_dir_name = "recordings";
const review_records_dir_name = "review-records";

/// The folder `TX_HOME` names, set once at startup by `useTxHome` before any
/// other thread runs. Null means tx keeps its files in `~/.tx`.
var tx_home: ?[]const u8 = null;

pub const TxHomeError = error{ TxHomeNotAbsolute, TxHomeIsRoot, TxHomeIsHome };

/// Points every profile path at `value`, which must be an absolute path
/// other than `/` and other than `home`: tx keeps its folder private, which
/// would close the home folder to everyone else. Trailing slashes are
/// ignored, and an empty value leaves the default. `value` must outlive the
/// process, as an environment string does.
pub fn useTxHome(value: []const u8, home: ?[]const u8) TxHomeError!void {
    const trimmed = std.mem.trimEnd(u8, value, "/");
    if (value.len == 0) return;
    if (!std.Io.Dir.path.isAbsolute(value)) return error.TxHomeNotAbsolute;
    if (trimmed.len == 0) return error.TxHomeIsRoot;
    if (home) |path| if (std.mem.eql(u8, trimmed, std.mem.trimEnd(u8, path, "/"))) return error.TxHomeIsHome;
    tx_home = trimmed;
}

/// The folder that holds `$TX_HOME`, or null when it isn't set. tx uses it
/// as the home folder when `HOME` is unset, since profile paths then come
/// from `TX_HOME` alone.
pub fn txHomeParent() ?[]const u8 {
    const root = tx_home orelse return null;
    return std.Io.Dir.path.dirname(root) orelse "/";
}

/// Whether `TX_HOME` moved tx's folder for this process.
pub fn txHomeActive() bool {
    return tx_home != null;
}

const display_default = "~/" ++ root_dir_name;
const display_moved = "$TX_HOME";

/// How messages name tx's folder: `~/.tx`, or `$TX_HOME` when it is set.
pub fn displayRoot() []const u8 {
    return if (tx_home != null) display_moved else display_default;
}

/// `text` as written, with each `~/.tx` read as `$TX_HOME` when it is set.
/// Both versions are built at compile time.
pub fn displayText(comptime text: []const u8) []const u8 {
    const moved = comptime movedText(text);
    return if (tx_home != null) moved else text;
}

fn movedText(comptime text: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(20_000);
        var out: []const u8 = "";
        var rest: []const u8 = text;
        while (std.mem.find(u8, rest, display_default)) |at| {
            out = out ++ rest[0..at] ++ display_moved;
            rest = rest[at + display_default.len ..];
        }
        return out ++ rest;
    }
}

/// Writes runtime `text` the way `displayText` reads it.
pub fn writeDisplayText(writer: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    if (tx_home == null) return writer.writeAll(text);
    var rest = text;
    while (std.mem.find(u8, rest, display_default)) |at| {
        try writer.writeAll(rest[0..at]);
        try writer.writeAll(display_moved);
        rest = rest[at + display_default.len ..];
    }
    try writer.writeAll(rest);
}

/// The folder that holds tx's folder: `home`, or the parent of `$TX_HOME`.
/// Code that opens tx's folder without following symlinks opens this, then
/// `rootName()` inside it.
pub fn rootParent(home: []const u8) []const u8 {
    const root = tx_home orelse return home;
    return std.Io.Dir.path.dirname(root) orelse "/";
}

/// The name of tx's folder inside `rootParent`: `.tx`, or the last part of
/// `$TX_HOME`.
pub fn rootName() []const u8 {
    const root = tx_home orelse return root_dir_name;
    return std.Io.Dir.path.basename(root);
}

/// Joins `parts` under tx's folder. The caller owns the result.
pub fn rootPath(alloc: Allocator, home: []const u8, parts: []const []const u8) ![]u8 {
    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(alloc);
    try all.appendSlice(alloc, &.{ rootParent(home), rootName() });
    try all.appendSlice(alloc, parts);
    return std.Io.Dir.path.join(alloc, all.items);
}

pub fn rootDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{});
}

/// tx's folder as `tx status` shows it, or null when neither `TX_HOME` nor
/// `home` names one. The caller owns the result.
pub fn activeRoot(alloc: Allocator, home: ?[]const u8) !?[]u8 {
    if (tx_home == null and home == null) return null;
    return try rootDir(alloc, home orelse "");
}

pub fn settingsPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{settings_file_name});
}

pub fn mcpConfigPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mcp_config_file_name});
}

pub fn managedSkillsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{managed_skills_dir_name});
}

pub fn modsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{mods_dir_name});
}

/// The mods folder that sits beside a managed skills folder under the same
/// tx folder (`rootPath` joins both). Null when the path has no parent.
pub fn modsDirBesideSkills(alloc: Allocator, managed_skills_dir: []const u8) !?[]u8 {
    const tx_folder = std.Io.Dir.path.dirname(managed_skills_dir) orelse return null;
    return try std.Io.Dir.path.join(alloc, &.{ tx_folder, mods_dir_name });
}

/// `managedSkillsDir` inside `root_parent`, the folder that holds tx's
/// folder, such as the real path of `rootParent`. The caller owns the result.
pub fn managedSkillsDirIn(alloc: Allocator, root_parent: []const u8) ![]u8 {
    return std.Io.Dir.path.join(alloc, &.{ root_parent, rootName(), managed_skills_dir_name });
}

/// Agent profiles, one folder each. A repository keeps its own under
/// `<workspace>/.tx/agents`.
pub const agents_dir_name = "agents";

pub fn agentsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{agents_dir_name});
}

pub fn sessionsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{sessions_dir_name});
}

/// The host records, which list the sessions that ran together in one tx
/// process.
pub fn hostsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{hosts_dir_name});
}

pub fn promptHistoryPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{prompt_history_file_name});
}

/// Workspace file index snapshots. Follows `TX_HOME` like every tx folder.
pub fn fileIndexDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{file_index_dir_name});
}

pub fn logsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{logs_dir_name});
}

pub fn traceLogPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ logs_dir_name, trace_log_file_name });
}

pub const diagnostics_dir_name = "diagnostics";
pub const last_shutdown_report_file_name = "last-shutdown.json";
pub const last_crash_report_file_name = "last-crash.jsonl";

pub fn lastShutdownReportPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ diagnostics_dir_name, last_shutdown_report_file_name });
}

pub fn lastCrashReportPath(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{ diagnostics_dir_name, last_crash_report_file_name });
}

pub fn recordingsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{recordings_dir_name});
}

/// The folder where `TX_DEBUG_REVIEW_RECORD=1` saves each auto-mode review
/// request and the reviewer's answer. It sits under the profile folder.
pub fn reviewRecordsDir(alloc: Allocator, home: []const u8) ![]u8 {
    return rootPath(alloc, home, &.{review_records_dir_name});
}
