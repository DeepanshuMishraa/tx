//! The launch of one placed shell command. It is the one POSIX shell string that starts the
//! runner as a local command (spec L3): `exec` of the quoted argv, run by `/bin/sh -c`. A
//! built-in run takes the L1 values, and a third-party provider takes the L2 values. This
//! module is pure: no I/O and no clock.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const command_environment = @import("../execution/command_environment.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const runner_main = @import("runner_main.zig");

/// Extra provider arguments for isolated runs with one profile name.
pub const Profile = struct {
    name: []const u8,
    args: []const []const u8,
};

/// The L1 values of the built-in runner. The host passes the values it loaded, so the
/// runner never reads the config file. The login token itself never goes in the launch:
/// only its SHA-256 hex does.
pub const Builtin = struct {
    team_id: []const u8,
    team_slug: []const u8,
    project_id: []const u8,
    project_name: []const u8,
    user_id: []const u8,
    token_sha256: []const u8,
    include: []const []const u8 = &.{},
    bring_back: []const []const u8 = &.{},
    vcpus: ?u8 = null,
};

/// What the provider needs to start one placed run. The strings are borrowed
/// for the calls that use them.
pub const Launch = struct {
    /// The provider program and its first arguments. The built-in runner's argv
    /// is `fx __fx_runner__`.
    provider: []const []const u8,
    /// Passed to the provider before its subcommand. A third-party provider only.
    provider_args: []const []const u8 = &.{},
    /// The state folder. A built-in run gets its keyed folder (spec L5).
    state_dir: []const u8,
    /// The workspace root that remote runs mirror.
    workspace_root: []const u8,
    /// Variables passed to remote runs.
    env: []const []const u8 = &.{},
    /// Extra provider arguments for isolated runs, by profile name.
    profiles: []const Profile = &.{},
    /// How long the provider waits after SIGTERM before SIGKILL.
    grace_ms: u32,
    /// Set for the built-in runner (L1). Null for a third-party provider (L2).
    builtin: ?Builtin = null,
};

pub const InvocationError = error{ LocalPlacement, UnknownProfile } || std.mem.Allocator.Error;

/// The one POSIX shell string that runs `command` through the runner in `cwd`. `exec` is the
/// only word left bare. Every other word is quoted by `command_lex.quoteWord`, which leaves a
/// word bare only when it is safe as it is. The caller owns the result, which is allocated with
/// `alloc` and freed with it. The quoted words are built in a scratch arena, which is freed
/// before this returns, so only the result outlives the call.
///
/// `timeout_ms` is the call's own timeout. It is passed to the built-in runner only (L1).
/// A remote run passes `--env` for each name in `launch.env`. An isolated run passes `--profile`
/// with the profile's arguments, and `default` when `profile` is null. A profile other than
/// `default` must be in `launch.profiles`. A local command has no runner, so it is an error.
pub fn invocation(
    alloc: std.mem.Allocator,
    launch: *const Launch,
    command: []const u8,
    cwd: []const u8,
    placement: command_environment.Placement,
    profile: ?[]const u8,
    timeout_ms: ?usize,
) InvocationError![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const text = try buildInvocation(scratch.allocator(), launch, command, cwd, placement, profile, timeout_ms);
    return alloc.dupe(u8, text);
}

/// Builds the invocation text in `arena`, which the caller frees.
fn buildInvocation(
    arena: std.mem.Allocator,
    launch: *const Launch,
    command: []const u8,
    cwd: []const u8,
    placement: command_environment.Placement,
    profile: ?[]const u8,
    timeout_ms: ?usize,
) InvocationError![]const u8 {
    const mode: []const u8 = switch (placement) {
        .local => return error.LocalPlacement,
        .remote => "remote",
        .isolated => "isolated",
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "exec");
    for (launch.provider) |word| try appendWord(arena, &out, word);
    if (launch.builtin) |builtin| {
        try appendWords(arena, &out, &.{ "run", "--contract", runner_main.contract_version });
        try appendWords(arena, &out, &.{ "--mode", mode, "--root", launch.workspace_root, "--cwd", cwd, "--state", launch.state_dir });
        try appendPair(arena, &out, "--team", builtin.team_id);
        try appendPair(arena, &out, "--project", builtin.project_id);
        try appendPair(arena, &out, "--token-sha256", builtin.token_sha256);
        try appendPair(arena, &out, "--team-slug", builtin.team_slug);
        try appendPair(arena, &out, "--project-name", builtin.project_name);
        try appendPair(arena, &out, "--user-id", builtin.user_id);
        try appendPair(arena, &out, "--grace-ms", try fmt_rt.allocPrint(arena, "{d}", .{launch.grace_ms}));
        if (timeout_ms) |value| try appendPair(arena, &out, "--timeout-ms", try fmt_rt.allocPrint(arena, "{d}", .{value}));
        for (builtin.include) |path| try appendPair(arena, &out, "--include", path);
        for (builtin.bring_back) |path| try appendPair(arena, &out, "--bring-back", path);
        if (builtin.vcpus) |count| try appendPair(arena, &out, "--vcpus", try fmt_rt.allocPrint(arena, "{d}", .{count}));
    } else {
        for (launch.provider_args) |word| try appendWord(arena, &out, word);
        try appendWords(arena, &out, &.{ "run", "--mode", mode, "--root", launch.workspace_root, "--cwd", cwd, "--state", launch.state_dir });
    }
    if (placement == .remote) {
        for (launch.env) |name| try appendPair(arena, &out, "--env", name);
    } else {
        const name = profile orelse command_environment.default_profile_name;
        try appendPair(arena, &out, "--profile", name);
        for (try profileArgs(launch, name)) |word| try appendWord(arena, &out, word);
    }
    try appendWord(arena, &out, "--");
    try appendWord(arena, &out, command);
    return out.toOwnedSlice(arena);
}

/// A deep copy that owns its strings, so it outlives the arena that built the
/// source. Every field is copied here, so a new field cannot be dropped by a copy.
pub fn duplicate(source: *const Launch, alloc: std.mem.Allocator) std.mem.Allocator.Error!Launch {
    return .{
        .provider = try dupeStrings(alloc, source.provider),
        .provider_args = try dupeStrings(alloc, source.provider_args),
        .state_dir = try alloc.dupe(u8, source.state_dir),
        .workspace_root = try alloc.dupe(u8, source.workspace_root),
        .env = try dupeStrings(alloc, source.env),
        .profiles = try dupeProfiles(alloc, source.profiles),
        .grace_ms = source.grace_ms,
        .builtin = if (source.builtin) |value| try dupeBuiltin(alloc, value) else null,
    };
}

fn dupeStrings(alloc: std.mem.Allocator, items: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    const out = try alloc.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try alloc.dupe(u8, item);
    return out;
}

fn dupeProfiles(alloc: std.mem.Allocator, items: []const Profile) std.mem.Allocator.Error![]const Profile {
    const out = try alloc.alloc(Profile, items.len);
    for (items, out) |item, *slot| {
        slot.* = .{ .name = try alloc.dupe(u8, item.name), .args = try dupeStrings(alloc, item.args) };
    }
    return out;
}

fn dupeBuiltin(alloc: std.mem.Allocator, value: Builtin) std.mem.Allocator.Error!Builtin {
    return .{
        .team_id = try alloc.dupe(u8, value.team_id),
        .team_slug = try alloc.dupe(u8, value.team_slug),
        .project_id = try alloc.dupe(u8, value.project_id),
        .project_name = try alloc.dupe(u8, value.project_name),
        .user_id = try alloc.dupe(u8, value.user_id),
        .token_sha256 = try alloc.dupe(u8, value.token_sha256),
        .include = try dupeStrings(alloc, value.include),
        .bring_back = try dupeStrings(alloc, value.bring_back),
        .vcpus = value.vcpus,
    };
}

/// Appends `word` after a space, as one shell word.
fn appendWord(arena: std.mem.Allocator, out: *std.ArrayList(u8), word: []const u8) !void {
    try out.append(arena, ' ');
    try out.appendSlice(arena, try command_lex.quoteWord(arena, word));
}

fn appendWords(arena: std.mem.Allocator, out: *std.ArrayList(u8), words: []const []const u8) !void {
    for (words) |word| try appendWord(arena, out, word);
}

fn appendPair(arena: std.mem.Allocator, out: *std.ArrayList(u8), flag: []const u8, value: []const u8) !void {
    try appendWord(arena, out, flag);
    try appendWord(arena, out, value);
}

/// The extra arguments for `name`. `default` needs no entry in `profiles`. Any
/// other name must have one.
fn profileArgs(launch: *const Launch, name: []const u8) error{UnknownProfile}![]const []const u8 {
    for (launch.profiles) |profile| {
        if (std.mem.eql(u8, profile.name, name)) return profile.args;
    }
    if (std.mem.eql(u8, name, command_environment.default_profile_name)) return &.{};
    return error.UnknownProfile;
}
