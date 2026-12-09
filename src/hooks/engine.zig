//! Runs the hooks that match one event and merges their answers into one outcome.

const std = @import("std");
const event = @import("event.zig");
const answer = @import("answer.zig");
const config = @import("config.zig");
const host = @import("host.zig");
const merge = @import("merge.zig");
const protocol = @import("protocol.zig");
const limits = @import("limits.zig");

/// One of tx's own in-process handlers, such as sound. Builtins run before user hooks.
pub const Builtin = struct {
    /// Shown in traces and notices, such as "tx.sound".
    name: []const u8,
    /// The events it runs for.
    events: std.EnumSet(event.EventName),
    ctx: *anyopaque,
    /// Must not block. Slices in the answer must stay valid until the engine's `run` returns.
    run: *const fn (ctx: *anyopaque, ev: *const event.Event) answer.Answer,
};

pub const Engine = struct {
    host: host.Host,
    builtins: []const Builtin = &.{},

    /// Whether any builtin or any of `hooks` would run for this event, so a caller can skip
    /// building event data when nothing listens.
    pub fn wants(self: *const Engine, hooks: []const *const config.Hook, name: event.EventName, match_value: ?[]const u8) bool {
        for (self.builtins) |builtin| {
            if (builtin.events.contains(name)) return true;
        }
        for (hooks) |hook| {
            if (hookMatches(hook, name, match_value)) return true;
        }
        return false;
    }

    /// How many of `hooks` fit this event and match `match_value`. A caller that ran only the
    /// trusted hooks uses it to count the waiting ones it skipped.
    pub fn countMatching(hooks: []const *const config.Hook, name: event.EventName, match_value: ?[]const u8) usize {
        var count: usize = 0;
        for (hooks) |hook| {
            if (hookMatches(hook, name, match_value)) count += 1;
        }
        return count;
    }

    /// Runs every builtin for `ev.name`, then every hook in `hooks` (in order) that fits the
    /// event, and merges the results. The caller owns the outcome, allocated with `alloc`.
    /// No new hook process starts once `cancel` is true, and a run that the cancel stopped before a
    /// matching hook started is marked `cancelled`.
    pub fn run(
        self: *const Engine,
        alloc: std.mem.Allocator,
        hooks: []const *const config.Hook,
        ev: event.Event,
        cancel: ?*const std.atomic.Value(bool),
    ) std.mem.Allocator.Error!answer.Outcome {
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var results: std.ArrayList(answer.HandlerResult) = .empty;

        for (self.builtins) |builtin| {
            if (!builtin.events.contains(ev.name)) continue;
            const started = self.host.now_ms(self.host.ctx);
            const given = builtin.run(builtin.ctx, &ev);
            const finished = self.host.now_ms(self.host.ctx);
            try results.append(arena, .{
                .hook_id = builtin.name,
                .result = .{ .answer = given },
                .duration_ms = finished -| started,
            });
        }

        var stdin: ?[]u8 = null;
        var env: ?[]const host.EnvVar = null;
        // A matching hook did not start because of the cancel, so the answers so far are not the run's decision.
        var stopped_by_cancel = false;

        for (hooks) |hook| {
            if (!hookMatches(hook, ev.name, ev.match_value)) continue;
            if (cancel) |flag| {
                if (flag.load(.acquire)) {
                    stopped_by_cancel = true;
                    break;
                }
            }
            // Checked here, not once per run, so a hook file that an earlier hook of this run changed counts.
            if (self.host.hook_gate) |gateNow| {
                switch (try gateNow(self.host.ctx, arena, hook)) {
                    .run => {},
                    .waits => {
                        self.host.trace(self.host.ctx, try arena.print("hook {s} {s} did not run: it waits for trust", .{
                            hook.id,
                            ev.name.fileName(),
                        }));
                        continue;
                    },
                    .changed => {
                        try results.append(arena, .{ .hook_id = hook.id, .result = .changed });
                        self.host.trace(self.host.ctx, try arena.print("hook {s} {s} did not run: its hook file changed since the person trusted it", .{
                            hook.id,
                            ev.name.fileName(),
                        }));
                        continue;
                    },
                }
            }
            if (stdin == null) {
                stdin = try protocol.buildInput(arena, ev);
                env = try buildEnv(arena, ev);
            }
            const argv = switch (hook.command) {
                .shell => |text| try shellArgv(arena, text),
                .argv => |items| try argvList(arena, items),
            };

            const started = self.host.now_ms(self.host.ctx);
            const ended = try self.host.run_process(self.host.ctx, arena, .{
                .argv = argv,
                .stdin = stdin.?,
                .cwd = ev.scope.cwd,
                .session_id = ev.scope.chat_session_id orelse ev.scope.session_id,
                .agent = ev.scope.agent,
                .env = env.?,
                .timeout_ms = hook.timeout_ms,
                .stdout_limit = limits.stdout_bytes,
                .stderr_limit = limits.stderr_bytes,
                .cancel = cancel,
            });
            const finished = self.host.now_ms(self.host.ctx);

            const result: answer.Result = switch (ended) {
                .exited => |exited| if (exited.stdout_overflow)
                    failure(.output_too_large, null, "")
                else
                    try protocol.readOutput(arena, ev.name, hook.on_failure, ev.updated_input_max_depth, .{
                        .code = exited.code,
                        .stdout = exited.stdout,
                        .stderr = exited.stderr,
                    }),
                .signaled => |signaled| .{ .failure = .{
                    .kind = .signaled,
                    .signal = signaled.signal,
                    .detail = protocol.firstLine(signaled.stderr),
                } },
                .spawn_failed => |text| failure(.spawn_failed, null, text),
                .timed_out => failure(.timed_out, null, ""),
                .cancelled => failure(.cancelled, null, ""),
            };

            const elapsed = finished -| started;
            try results.append(arena, .{
                .hook_id = hook.id,
                .on_failure = hook.on_failure,
                .result = result,
                .duration_ms = elapsed,
            });

            self.host.trace(self.host.ctx, switch (result) {
                .answer => try arena.print("hook {s} {s} answered in {d} ms", .{
                    hook.id,
                    ev.name.fileName(),
                    elapsed,
                }),
                .failure => |failed| try arena.print("hook {s} {s} failed ({s}) in {d} ms", .{
                    hook.id,
                    ev.name.fileName(),
                    @tagName(failed.kind),
                    elapsed,
                }),
                // A hook that changed never starts, so it continues above and never reaches this line.
                .changed => unreachable,
            });
        }

        var outcome = try merge.merge(alloc, ev.name, results.items);
        if (stopped_by_cancel) outcome.cancelled = true;
        return outcome;
    }
};

/// Whether `hook` runs for an event with this name and match value.
fn hookMatches(hook: *const config.Hook, name: event.EventName, match_value: ?[]const u8) bool {
    if (hook.event != name) return false;
    const value = match_value orelse "";
    return switch (name.capabilities().match) {
        .none => true,
        .tool_name => hook.matcher.matchesTool(value),
        else => hook.matcher.matches(value),
    };
}

fn failure(kind: answer.FailureKind, exit_code: ?u8, detail: []const u8) answer.Result {
    return .{ .failure = .{ .kind = kind, .exit_code = exit_code, .detail = detail } };
}

/// The environment tx adds for every hook process of this event. The chat
/// and the subagent's names go in the request, and the host sets them.
fn buildEnv(arena: std.mem.Allocator, ev: event.Event) std.mem.Allocator.Error![]const host.EnvVar {
    var list: std.ArrayList(host.EnvVar) = .empty;
    try list.append(arena, .{ .name = "TX_PROJECT_DIR", .value = ev.scope.project_dir });
    try list.append(arena, .{ .name = "TX_HOOK_EVENT", .value = ev.name.fileName() });
    try list.append(arena, .{ .name = "CLAUDE_PROJECT_DIR", .value = ev.scope.project_dir });
    return try list.toOwnedSlice(arena);
}

/// The program that runs a hook's shell command. A command is shell text, so it runs through the
/// POSIX shell at this path, which macOS and Linux both have.
const shell_program = "/bin/sh";

fn shellArgv(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const []const u8 {
    const argv = try arena.alloc([]const u8, 3);
    argv[0] = shell_program;
    argv[1] = "-c";
    argv[2] = text;
    return argv;
}

fn argvList(arena: std.mem.Allocator, items: [][]u8) std.mem.Allocator.Error![]const []const u8 {
    const argv = try arena.alloc([]const u8, items.len);
    for (items, 0..) |item, index| argv[index] = item;
    return argv;
}

/// One planned process ending the fake host hands back.
const Planned = union(enum) {
    exit: struct { code: u8, stdout: []const u8 = "", stderr: []const u8 = "", overflow: bool = false },
    signal: struct { number: u32, stderr: []const u8 = "" },
    spawn_failed: []const u8,
    timed_out,
    cancelled,
};

/// One script the fake host answers, keyed by the last argument.
const Script = struct { last_arg: []const u8, result: Planned };

/// One process request the fake host recorded. Owned memory, freed by Fake.deinit.
const Call = struct {
    argv: [][]u8,
    stdin: []u8,
    cwd: []u8,
    session_id: ?[]u8,
    agent: ?[]u8,
    env: []host.EnvVar,
    timeout_ms: u32,
    stdout_limit: usize,
    stderr_limit: usize,
};

/// A host that answers from a script table, counts its calls, and moves a clock.
const Fake = struct {
    scripts: []const Script,
    calls: std.ArrayList(Call) = .empty,
    clock: u64 = 0,
    traces: std.ArrayList([]u8) = .empty,
    /// Set to true once `cancel_after_calls` processes have run, as a cancel that lands while a hook runs.
    cancel_after_call: ?*std.atomic.Value(bool) = null,
    cancel_after_calls: usize = 1,

    fn deinit(self: *Fake) void {
        const alloc = std.testing.allocator;
        for (self.calls.items) |*call| {
            freeStrings(alloc, call.argv);
            alloc.free(call.stdin);
            alloc.free(call.cwd);
            if (call.session_id) |id| alloc.free(id);
            if (call.agent) |names| alloc.free(names);
            for (call.env) |entry| {
                alloc.free(entry.name);
                alloc.free(entry.value);
            }
            if (call.env.len > 0) alloc.free(call.env);
        }
        self.calls.deinit(alloc);
        for (self.traces.items) |line| alloc.free(line);
        self.traces.deinit(alloc);
    }

    fn trace(ctx: *anyopaque, line: []const u8) void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        // Out of memory drops this trace line. Tests that check traces run with memory available.
        const copy = std.testing.allocator.dupe(u8, line) catch return;
        // Out of memory after the copy: free it, so the fake does not leak.
        self.traces.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
        };
    }
};

fn freeStrings(alloc: std.mem.Allocator, items: [][]u8) void {
    for (items) |item| alloc.free(item);
    if (items.len > 0) alloc.free(items);
}

/// An allocator that forwards to a child and never grows memory in place, so every
/// allocation sequence is the same on every run of the failure sweep.
const NoResize = struct {
    child: std.mem.Allocator,

    fn allocator(self: *NoResize) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *NoResize = @ptrCast(@alignCast(ctx));
        return self.child.vtable.alloc(self.child.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ctx;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *NoResize = @ptrCast(@alignCast(ctx));
        self.child.vtable.free(self.child.ptr, memory, alignment, ret_addr);
    }
};
