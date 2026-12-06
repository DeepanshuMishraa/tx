//! Tx's Rex workspace: in a Rex terminal, Tx names the session after the
//! project folder once, names its tab after the thread, opens new threads in
//! new tabs, and shows each running subagent in a pane beside the thread.
//!
//! The main thread only queues commands; one background task runs `rex` for
//! them in order (R2.1). The queue is bounded, and a full queue drops the
//! command with a trace line (R3).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const gate = @import("../rex_rename/gate.zig");
const rex_cli = @import("../rex_rename/rex_cli.zig");

const trace_scope = "rex_workspace";
const max_queued = 32;
const max_panes = 16;
const max_output_bytes = 4096;
/// A pane gets this share of the tab, next to the thread.
const pane_ratio = "40";

pub const Command = union(enum) {
    /// Session label; sent once, at startup.
    name_session: []const u8,
    /// Tab label; the thread's title.
    name_tab: []const u8,
    /// Opens a tab running Tx; an empty thread ID starts a fresh composer.
    open_tab: []const u8,
    /// Opens a pane watching `thread_id`, remembered under `key`.
    open_pane: struct { key: []const u8, thread_id: []const u8 },
    /// Closes the pane opened under this key.
    close_pane: []const u8,

    fn dupe(self: Command, alloc: std.mem.Allocator) !Command {
        return switch (self) {
            .name_session => |label| .{ .name_session = try alloc.dupe(u8, label) },
            .name_tab => |label| .{ .name_tab = try alloc.dupe(u8, label) },
            .open_tab => |thread_id| .{ .open_tab = try alloc.dupe(u8, thread_id) },
            .open_pane => |pane| .{ .open_pane = .{ .key = try alloc.dupe(u8, pane.key), .thread_id = try alloc.dupe(u8, pane.thread_id) } },
            .close_pane => |key| .{ .close_pane = try alloc.dupe(u8, key) },
        };
    }
};

/// The values the workspace needs from Tx's environment, read on the main
/// thread without disk access.
pub const Env = struct {
    rex: gate.Env,
    /// `FX_T3_URL`, passed on to the Tx processes Rex starts.
    t3_url: ?[]const u8,
};

const Job = struct {
    arena: std.heap.ArenaAllocator,
    command: Command,
};

const Pane = struct {
    key: []u8,
    block: []u8,
};

pub const Workspace = struct {
    mutex: std.Io.Mutex = .init,
    queue: [max_queued]*Job = undefined,
    queued: usize = 0,
    running: bool = false,
    stopped: bool = false,
    cancel: std.atomic.Value(bool) = .init(false),
    future: ?std.Io.Future(void) = null,
    alloc: std.mem.Allocator = undefined,
    /// Null when Tx does not run in a Rex terminal; set by `init`.
    target: ?gate.Target = null,
    workspace_root: []const u8 = "",
    t3_url: ?[]const u8 = null,
    /// Task only: resolved on first use.
    rex_path: ?[]const u8 = null,
    exe_buf: [std.fs.max_path_bytes]u8 = undefined,
    exe_len: usize = 0,
    panes: [max_panes]Pane = undefined,
    pane_count: usize = 0,

    /// Reads the environment. Borrows `env` strings and `workspace_root`,
    /// which must outlive the workspace.
    pub fn init(self: *Workspace, alloc: std.mem.Allocator, env: Env, workspace_root: []const u8) void {
        self.alloc = alloc;
        self.target = gate.envTarget(env.rex);
        self.workspace_root = workspace_root;
        self.t3_url = env.t3_url;
        debug_trace.logf(trace_scope, "init rex={}", .{self.target != null});
    }

    pub fn available(self: *const Workspace) bool {
        return !builtin.single_threaded and self.target != null;
    }

    /// Queues `command`; false when it was dropped (no Rex, stopped, or a
    /// full queue). Copies what it keeps.
    pub fn send(self: *Workspace, command: Command) bool {
        if (!self.available()) return false;
        const job = self.alloc.create(Job) catch |err| return drop(command, @errorName(err));
        job.* = .{ .arena = .init(self.alloc), .command = undefined };
        job.command = command.dupe(job.arena.allocator()) catch |err| {
            job.arena.deinit();
            self.alloc.destroy(job);
            return drop(command, @errorName(err));
        };
        const io = io_mod.getIo();
        var start = false;
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            if (self.stopped or self.queued == max_queued) {
                job.arena.deinit();
                self.alloc.destroy(job);
                return drop(command, if (self.stopped) "stopped" else "queue_full");
            }
            self.queue[self.queued] = job;
            self.queued += 1;
            if (!self.running) {
                self.running = true;
                start = true;
            }
        }
        if (start) self.startTask();
        return true;
    }

    /// Stops the task and kills a running `rex`. Queued commands are dropped.
    pub fn deinit(self: *Workspace) void {
        if (builtin.single_threaded) return;
        const io = io_mod.getIo();
        {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            self.stopped = true;
            for (self.queue[0..self.queued]) |job| destroyJob(self.alloc, job);
            self.queued = 0;
        }
        self.cancel.store(true, .release);
        if (self.future) |*future| future.await(io);
        self.future = null;
        for (self.panes[0..self.pane_count]) |pane| {
            self.alloc.free(pane.key);
            self.alloc.free(pane.block);
        }
        self.pane_count = 0;
        if (self.rex_path) |path| self.alloc.free(path);
        self.rex_path = null;
    }

    fn startTask(self: *Workspace) void {
        const io = io_mod.getIo();
        if (self.future) |*future| future.await(io);
        self.future = io.concurrent(run, .{self}) catch |err| {
            debug_trace.logf(trace_scope, "task did not start error={s}", .{@errorName(err)});
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            for (self.queue[0..self.queued]) |job| destroyJob(self.alloc, job);
            self.queued = 0;
            self.running = false;
            return;
        };
    }

    fn take(self: *Workspace) ?*Job {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.queued == 0 or self.stopped) {
            self.running = false;
            return null;
        }
        const job = self.queue[0];
        std.mem.copyForwards(*Job, self.queue[0 .. self.queued - 1], self.queue[1..self.queued]);
        self.queued -= 1;
        return job;
    }

    fn run(self: *Workspace) void {
        while (self.take()) |job| {
            defer destroyJob(self.alloc, job);
            if (self.apply(job.arena.allocator(), job.command)) {
                debug_trace.logf(trace_scope, "command applied kind={s}", .{@tagName(job.command)});
            } else |err| {
                debug_trace.logf(trace_scope, "command failed kind={s} error={s}", .{ @tagName(job.command), @errorName(err) });
            }
        }
    }

    fn apply(self: *Workspace, arena: std.mem.Allocator, command: Command) !void {
        const target = self.target orelse return error.RexUnavailable;
        const rex_path = self.rex_path orelse path: {
            const path = gate.rexPath(self.alloc, target.rex_bin_dir, self.workspace_root) orelse return error.RexGateClosed;
            self.rex_path = path;
            break :path path;
        };
        const cli: rex_cli.Cli = .{ .rex_path = rex_path, .cancel = &self.cancel };
        var out: [max_output_bytes]u8 = undefined;
        switch (command) {
            .name_session => |label| _ = cli.capture(&.{ "session", "rename", "--", label }, &out) orelse return error.RexSessionRenameFailed,
            .name_tab => |label| _ = cli.capture(&.{ "window", "rename", "--", label }, &out) orelse return error.RexWindowRenameFailed,
            .open_tab => |thread_id| {
                var argv: Argv = .{};
                argv.add(&.{ "window", "new", "New thread", "-c", self.workspace_root, "--" });
                try self.addTx(arena, &argv, thread_id, false);
                _ = cli.capture(argv.items(), &out) orelse return error.RexWindowNewFailed;
            },
            .open_pane => |pane| {
                if (self.findPane(pane.key) != null) return;
                if (self.pane_count == max_panes) return error.TooManyRexPanes;
                var argv: Argv = .{};
                argv.add(&.{ "split", "-b", target.block, "--split=right", "--ratio", pane_ratio, "--focus=false", "--json", "-c", self.workspace_root, "--" });
                try self.addTx(arena, &argv, pane.thread_id, true);
                const json = cli.capture(argv.items(), &out) orelse return error.RexSplitFailed;
                const block = try createdBlock(arena, json);
                const key = try self.alloc.dupe(u8, pane.key);
                errdefer self.alloc.free(key);
                self.panes[self.pane_count] = .{ .key = key, .block = try self.alloc.dupe(u8, block) };
                self.pane_count += 1;
            },
            .close_pane => |key| {
                const index = self.findPane(key) orelse return;
                const pane = self.panes[index];
                self.panes[index] = self.panes[self.pane_count - 1];
                self.pane_count -= 1;
                defer {
                    self.alloc.free(pane.key);
                    self.alloc.free(pane.block);
                }
                _ = cli.capture(&.{ "block", "close", pane.block }, &out) orelse return error.RexBlockCloseFailed;
            },
        }
    }

    fn findPane(self: *const Workspace, key: []const u8) ?usize {
        for (self.panes[0..self.pane_count], 0..) |pane, index| {
            if (std.mem.eql(u8, pane.key, key)) return index;
        }
        return null;
    }

    /// Appends the command that starts this Tx binary on `thread_id`.
    fn addTx(self: *Workspace, arena: std.mem.Allocator, argv: *Argv, thread_id: []const u8, watch: bool) !void {
        if (self.exe_len == 0) {
            self.exe_len = std.process.executablePath(io_mod.getIo(), &self.exe_buf) catch return error.TxPathUnavailable;
        }
        // Rex starts commands with the login shell's environment, not Tx's.
        argv.add(&.{"/usr/bin/env"});
        if (self.t3_url) |url| argv.add(&.{try std.fmt.allocPrint(arena, "FX_T3_URL={s}", .{url})});
        if (thread_id.len != 0) argv.add(&.{try std.fmt.allocPrint(arena, "FX_T3_THREAD={s}", .{thread_id})});
        if (watch) argv.add(&.{"FX_T3_WATCH=1"});
        argv.add(&.{self.exe_buf[0..self.exe_len]});
    }
};

const Argv = struct {
    buf: [19][]const u8 = undefined,
    len: usize = 0,

    fn add(self: *Argv, args: []const []const u8) void {
        for (args) |arg| {
            if (self.len == self.buf.len) return;
            self.buf[self.len] = arg;
            self.len += 1;
        }
    }

    fn items(self: *const Argv) []const []const u8 {
        return self.buf[0..self.len];
    }
};

/// The block a `rex split --json` reply created.
fn createdBlock(arena: std.mem.Allocator, json: []const u8) ![]const u8 {
    const Reply = struct { block_ids: []const []const u8 };
    const reply = try std.json.parseFromSliceLeaky(Reply, arena, json, .{ .ignore_unknown_fields = true });
    if (reply.block_ids.len == 0) return error.RexSplitReturnedNoBlock;
    return reply.block_ids[0];
}

fn destroyJob(alloc: std.mem.Allocator, job: *Job) void {
    job.arena.deinit();
    alloc.destroy(job);
}

fn drop(command: Command, reason: []const u8) bool {
    debug_trace.logf(trace_scope, "command dropped kind={s} reason={s}", .{ @tagName(command), reason });
    return false;
}

/// The session label for a workspace: its folder name.
pub fn sessionLabel(workspace_root: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, workspace_root, "/");
    return std.fs.path.basename(trimmed);
}

test "the session takes the project folder's name" {
    try std.testing.expectEqualStrings("tx", sessionLabel("/Users/me/Code/tx"));
    try std.testing.expectEqualStrings("tx", sessionLabel("/Users/me/Code/tx/"));
    try std.testing.expectEqualStrings("", sessionLabel("/"));
}

test "a split reply names the block it created" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const json =
        \\{"anchor_id":"block:a","block_ids":["block:new"],"split_ids":["split:s"],"revision":3}
    ;
    try std.testing.expectEqualStrings("block:new", try createdBlock(arena.allocator(), json));
    try std.testing.expectError(error.RexSplitReturnedNoBlock, createdBlock(arena.allocator(), "{\"block_ids\":[]}"));
}

test "a workspace outside Rex drops commands" {
    var workspace: Workspace = .{};
    workspace.init(std.testing.allocator, .{ .rex = .{ .rex_bin_dir = null, .rex_block = null, .rex_server = null }, .t3_url = null }, "/repo");
    try std.testing.expect(!workspace.send(.{ .name_tab = "x" }));
    workspace.deinit();
}
