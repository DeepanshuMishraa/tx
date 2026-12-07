//! One decision for one shell command: the target, and why it differs from the
//! model's request. Pure: no I/O and no clock. `decide` does not allocate;
//! `reasonLine` formats into the caller's arena.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const config = @import("config.zig");
const wildcard = @import("../shared/wildcard.zig");

const parse = config.parse;

/// Where the model asked the command to run. `decide` takes null for no request.
pub const Request = enum { local, remote };

/// Why the target is not the one the request named. `floor` is the `workspaces`
/// folder that forces isolation. `rule` is the pattern of the rule that chose
/// the target. Both borrow from the config.
pub const Reason = union(enum) {
    floor: []const u8,
    rule: []const u8,
};

pub const Decision = struct {
    target: config.Target,
    reason: ?Reason = null,
};

/// The line that says why a run went where it went, or null when the model's
/// request did not decide it. `placement` is the target's name (`local`,
/// `remote` or `isolated`) and fills the rule line. The text lives in `arena`.
pub fn reasonLine(arena: std.mem.Allocator, reason: ?Reason, placement: []const u8) std.mem.Allocator.Error!?[]u8 {
    const value = reason orelse return null;
    return switch (value) {
        .floor => |folder| try fmt_rt.allocPrint(arena, "fx: ran isolated because of your folder rule for {s}", .{folder}),
        .rule => |pattern| try fmt_rt.allocPrint(arena, "fx: ran on {s} because of your rule for {s}", .{ placement, pattern }),
    };
}

/// The host's line for a placed run that its own timeout stopped (spec N7). The
/// runner's N5 line, when it prints one, says whether the remote command was
/// killed. The text lives in `arena`.
pub fn timeoutLine(arena: std.mem.Allocator, timeout_ms: usize) std.mem.Allocator.Error![]u8 {
    return fmt_rt.allocPrint(arena, "fx: timed out after {d} ms", .{timeout_ms});
}

/// The host's line for a placed command that a force stop ended (spec N6). The remote
/// command was not killed, so it may still run in the sandbox. The text lives in `arena`.
pub fn forceStopLine(arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return arena.dupe(u8, "fx: force stop: the remote command may still run in the sandbox");
}

/// The target for `command` run in `workspace_root`, given the model's request.
/// D1: the folder default is the target of the longest `workspaces` folder that
/// contains the root. D2: an isolated folder default is a floor. Only rules that
/// choose an isolated target apply, and the target stays isolated whatever the
/// request. D3: otherwise the first matching rule sets the target. D4: otherwise
/// the request sets it. D5: otherwise the folder default, else local. Leading and
/// trailing whitespace in the command does not count.
pub fn decide(cfg: *const config.Config, workspace_root: []const u8, command: []const u8, request: ?Request) Decision {
    const trimmed = std.mem.trim(u8, command, &std.ascii.whitespace);
    const folder = config.longestCovering(cfg.workspaces, workspace_root);
    if (folder) |index| {
        const workspace = cfg.workspaces[index];
        if (workspace.target.placement == .isolated) {
            return floorDecision(cfg, workspace.folder, workspace.target, trimmed, request);
        }
    }
    if (firstMatch(cfg, trimmed, false)) |index| {
        const rule = cfg.rules[index];
        return .{ .target = rule.target, .reason = ruleReason(request, rule.pattern, rule.target) };
    }
    if (request) |asked| return .{ .target = requested(asked) };
    if (folder) |index| return .{ .target = cfg.workspaces[index].target };
    return .{ .target = .{ .placement = .local } };
}

/// D2: the folder default is isolated. Only isolated rules apply, so a rule may
/// choose the profile, but the placement stays isolated.
fn floorDecision(
    cfg: *const config.Config,
    folder: []const u8,
    folder_target: config.Target,
    trimmed: []const u8,
    request: ?Request,
) Decision {
    const reason: ?Reason = if (request) |_| Reason{ .floor = folder } else null;
    if (firstMatch(cfg, trimmed, true)) |index| {
        return .{ .target = cfg.rules[index].target, .reason = reason };
    }
    return .{ .target = folder_target, .reason = reason };
}

/// The index of the first rule whose pattern matches the trimmed command. With
/// `isolated_only`, rules that choose a shared target are skipped.
fn firstMatch(cfg: *const config.Config, trimmed: []const u8, isolated_only: bool) ?usize {
    for (cfg.rules, 0..) |rule, index| {
        if (isolated_only and rule.target.placement != .isolated) continue;
        if (wildcard.match(rule.pattern, trimmed)) return index;
    }
    return null;
}

/// D3: the rule's reason, given only when the model asked for another place.
fn ruleReason(request: ?Request, pattern: []const u8, target: config.Target) ?Reason {
    const asked = request orelse return null;
    if (!differs(asked, target)) return null;
    return Reason{ .rule = pattern };
}

/// D4: the request as a target. A request never names isolated.
fn requested(asked: Request) config.Target {
    return switch (asked) {
        .local => .{ .placement = .local },
        .remote => .{ .placement = .remote },
    };
}

/// True when `target` is not the place the request names.
fn differs(asked: Request, target: config.Target) bool {
    return switch (asked) {
        .local => target.placement != .local,
        .remote => target.placement != .remote,
    };
}
