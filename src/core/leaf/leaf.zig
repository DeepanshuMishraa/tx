//! Maps Tx's `/pr`, `/checks`, and `/diff` onto leaf, the terminal reader
//! that browses pull requests, their checks, and diffs. Pure: it builds the
//! command, and the caller runs it in a pane or tells the person to.
const std = @import("std");

pub const Diff = union(enum) {
    /// `leaf diff`: unstaged changes.
    worktree,
    /// `leaf diff --staged`.
    staged,
    /// `leaf diff --branch`: the working tree against the merge base.
    branch,
    /// `leaf diff <source>`: a path, revision, or pull request link.
    source: []const u8,
};

pub const View = union(enum) {
    /// `leaf pr`: the person's queue and this repository.
    pull_requests,
    /// `leaf pr <ref>`: a number, `owner/repo#number`, or link.
    pull_request: []const u8,
    /// The pull request of the current branch, found with `gh`. Its Checks
    /// tab is one key away, since leaf opens a pull request on Summary.
    branch_pull_request,
    diff: Diff,

    pub fn opensChecks(self: View) bool {
        return self == .branch_pull_request;
    }
};

pub const Parsed = union(enum) {
    view: View,
    /// The command was one of leaf's, but its argument was not; holds usage.
    usage: []const u8,
};

pub const max_argv = 3;

const branch_pull_request_script =
    \\n=$(gh pr view --json number --jq .number) && exec leaf pr "$n"
    \\echo "No open pull request for this branch. Press Enter to close."
    \\read -r _
;

/// The leaf view `text` asks for, or null when it is not a leaf command.
/// Borrows `text`.
pub fn parse(text: []const u8) ?Parsed {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const name_end = std.mem.indexOfAny(u8, trimmed, " \t") orelse trimmed.len;
    const name = trimmed[0..name_end];
    const argument = std.mem.trim(u8, trimmed[name_end..], " \t");
    if (std.mem.eql(u8, name, "/pr")) {
        if (argument.len == 0) return .{ .view = .pull_requests };
        if (!plainArgument(argument)) return .{ .usage = "Usage: /pr [number | owner/repo#number | link]" };
        return .{ .view = .{ .pull_request = argument } };
    }
    if (std.mem.eql(u8, name, "/checks")) {
        if (argument.len == 0) return .{ .view = .branch_pull_request };
        if (!plainArgument(argument)) return .{ .usage = "Usage: /checks [number | owner/repo#number | link]" };
        return .{ .view = .{ .pull_request = argument } };
    }
    if (std.mem.eql(u8, name, "/diff")) {
        if (argument.len == 0) return .{ .view = .{ .diff = .worktree } };
        if (std.mem.eql(u8, argument, "staged")) return .{ .view = .{ .diff = .staged } };
        if (std.mem.eql(u8, argument, "branch")) return .{ .view = .{ .diff = .branch } };
        if (!plainArgument(argument)) return .{ .usage = "Usage: /diff [staged | branch | path | revision | link]" };
        return .{ .view = .{ .diff = .{ .source = argument } } };
    }
    return null;
}

/// One word that leaf cannot read as a flag.
fn plainArgument(argument: []const u8) bool {
    if (argument.len == 0 or argument[0] == '-') return false;
    for (argument) |byte| {
        if (byte <= ' ' or byte == 0x7f) return false;
    }
    return true;
}

/// The program and arguments that show `view`, borrowing from it.
pub fn argv(view: View, buf: *[max_argv][]const u8) []const []const u8 {
    const items: []const []const u8 = switch (view) {
        .pull_requests => &.{ "leaf", "pr" },
        .pull_request => |ref| blk: {
            buf.* = .{ "leaf", "pr", ref };
            break :blk buf[0..3];
        },
        .branch_pull_request => &.{ "/bin/sh", "-c", branch_pull_request_script },
        .diff => |diff| switch (diff) {
            .worktree => &.{ "leaf", "diff" },
            .staged => &.{ "leaf", "diff", "--staged" },
            .branch => &.{ "leaf", "diff", "--branch" },
            .source => |source| blk: {
                buf.* = .{ "leaf", "diff", source };
                break :blk buf[0..3];
            },
        },
    };
    return items;
}

/// The command a person runs for `view` in another terminal.
pub fn writeCommand(view: View, writer: *std.Io.Writer) !void {
    switch (view) {
        .pull_requests => try writer.writeAll("leaf pr"),
        .pull_request => |ref| try writer.print("leaf pr {s}", .{ref}),
        .branch_pull_request => try writer.writeAll("leaf pr $(gh pr view --json number --jq .number)"),
        .diff => |diff| switch (diff) {
            .worktree => try writer.writeAll("leaf diff"),
            .staged => try writer.writeAll("leaf diff --staged"),
            .branch => try writer.writeAll("leaf diff --branch"),
            .source => |source| try writer.print("leaf diff {s}", .{source}),
        },
    }
}
