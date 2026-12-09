//! A change that waits for its hooks (R2.1, R4.2): a permission-mode change, a setting change, a model change, or the
//! observe-only check after a model change. The change is held here while a `HookGate` (user_hooks.zig) runs the check on
//! its thread, and the tick applies the answer or shows it (`app_commands.collectHookGateFacts`). One check runs at a time,
//! and Esc twice stops it. The App owns this runtime: it starts a change, takes its answer, and cancels and joins the check on
//! shutdown (PR #57 lesson 2).

const std = @import("std");
const runtime_lifecycle = @import("../agent/runtime/lifecycle.zig");
const user_hooks = @import("../agent/runtime/user_hooks.zig");
const types = @import("../shared/types.zig");
const setting_change = @import("../config/setting_change.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const hooks_host = @import("../hooks_host/hooks_host.zig");

/// A permission mode change: from `old` to `target`. A reset (`/permissions reset`) goes to ask and
/// clears the session grants. `typed` is whether a person typed `/permissions`: that command prints a
/// notice when its change applies, and Shift+Tab prints none.
pub const PermissionModeChange = struct {
    old: types.PermissionMode,
    target: types.PermissionMode,
    reset: bool,
    typed: bool,
};

/// The effort and speed the model picker chose. They apply after the model changes.
pub const PickerChoice = struct {
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool,
};

/// A model change from `from` to `to`. `announce` is whether a typed `/model` prints its announcement when the change
/// applies. `picker` holds the effort and speed the model picker chose; it is null for a typed change. The strings are
/// borrowed when a change starts, and the pending change owns its own copies.
pub const ModelChange = struct {
    from: []const u8,
    to: []const u8,
    announce: bool,
    picker: ?PickerChoice,
};

/// A model change that already applied, for its PostModelSwitch hooks. The check is observe-only: nothing applies when it ends.
pub const ModelSwitch = struct {
    from: []const u8,
    to: []const u8,
};

/// What waits for its hooks. A permission-mode, setting, or model change waits for its refusal. A model switch only observes.
pub const Change = union(enum) {
    permission_mode: PermissionModeChange,
    setting: setting_change.SettingChange,
    model: ModelChange,
    model_switched: ModelSwitch,

    /// Whose change this is when its check ends.
    pub const Owner = enum {
        /// The screen and the session it was made on: a typed command, a setting, or a permission mode. It is dropped when
        /// either changed (R2.1).
        screen,
        /// A pick the person submitted in a model picker. It belongs to the agent it was made for, wherever the screen is.
        pick,
        /// The PostModelSwitch check of a switch that already applied. Its notices and context belong to the agent that
        /// switched, wherever the screen is.
        switched,
    };

    pub fn owner(self: Change) Owner {
        return switch (self) {
            .model => |change| if (change.picker != null) .pick else .screen,
            .setting => |change| if (change.picked != null) .pick else .screen,
            .permission_mode => .screen,
            .model_switched => .switched,
        };
    }

    /// A copy of this change whose strings `alloc` owns. The pending change dupes into its own arena.
    fn dupe(self: Change, alloc: std.mem.Allocator) !Change {
        return switch (self) {
            .permission_mode => |mode| .{ .permission_mode = mode },
            .setting => |setting| .{ .setting = try dupeSetting(alloc, setting) },
            .model => |change| .{ .model = .{
                .from = try alloc.dupe(u8, change.from),
                .to = try alloc.dupe(u8, change.to),
                .announce = change.announce,
                .picker = change.picker,
            } },
            .model_switched => |switched| .{ .model_switched = .{
                .from = try alloc.dupe(u8, switched.from),
                .to = try alloc.dupe(u8, switched.to),
            } },
        };
    }
};

fn dupeSetting(alloc: std.mem.Allocator, setting: setting_change.SettingChange) !setting_change.SettingChange {
    var copy = setting;
    copy.source = try alloc.dupe(u8, setting.source);
    copy.old_value = try alloc.dupe(u8, setting.old_value);
    copy.new_value = try alloc.dupe(u8, setting.new_value);
    copy.value = try alloc.dupe(u8, setting.value);
    if (setting.picked) |picked| {
        copy.picked = .{
            .model = try alloc.dupe(u8, picked.model),
            .fast_mode = picked.fast_mode,
            .ultrafast_mode = picked.ultrafast_mode,
        };
    }
    return copy;
}

const Pending = struct {
    /// Owns the change's strings and the session copy. It is freed when the change is taken and finished, or on deinit.
    arena: std.heap.ArenaAllocator,
    change: Change,
    /// The agent the change was made for, by address; it is compared and never read. Null once that agent left
    /// (`State.forgetAgent`).
    agent_key: ?usize,
    /// The session the change was made in, copied into `arena`. Null when that session has no id yet.
    session_id: ?[]const u8,
};

/// A finished check: the change it decided, and the hooks' answer. `deinit` frees the change and the answer.
pub const Taken = struct {
    arena: std.heap.ArenaAllocator,
    change: Change,
    /// Null when the agent the change was made for left while its hooks ran.
    agent_key: ?usize,
    session_id: ?[]const u8,
    result: user_hooks.HookGate.Result,

    pub fn deinit(self: *Taken) void {
        self.result.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const State = struct {
    gate: user_hooks.HookGate = .{ .alloc = std.heap.c_allocator },
    pending: ?Pending = null,

    /// Starts the check for `change` when a trusted hook would run for it. Returns false when none would: the caller
    /// applies the change now. Returns error.HookGateBusy while another change waits. The change's strings and the
    /// session id are copied into the pending change; the agent is recorded by address.
    pub fn begin(
        self: *State,
        lifecycle: runtime_lifecycle.LifecycleContext,
        change: Change,
        agent_key: usize,
        session_id: ?[]const u8,
    ) !bool {
        if (self.pending != null) return error.HookGateBusy;
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        errdefer arena.deinit();
        const owned = try change.dupe(arena.allocator());
        const copy: ?[]const u8 = if (session_id) |text| try arena.allocator().dupe(u8, text) else null;
        const started = switch (change) {
            .permission_mode => |mode| try user_hooks.beginConfigChange(
                &self.gate,
                lifecycle,
                "permissions",
                "permission_mode",
                mode.old.label(),
                mode.target.label(),
            ),
            .setting => |setting| try user_hooks.beginConfigChange(
                &self.gate,
                lifecycle,
                setting.source,
                @tagName(setting.setting),
                setting.old_value,
                setting.new_value,
            ),
            .model => |model| try user_hooks.beginPreModelSwitch(&self.gate, lifecycle, model.from, model.to),
            .model_switched => |switched| try user_hooks.beginPostModelSwitch(&self.gate, lifecycle, switched.from, switched.to),
        };
        if (!started) {
            arena.deinit();
            return false;
        }
        self.pending = .{ .arena = arena, .change = owned, .agent_key = agent_key, .session_id = copy };
        return true;
    }

    /// The finished check, or null while it runs or no change waits. It never waits on a hook.
    pub fn take(self: *State) ?Taken {
        var result = self.gate.take() orelse return null;
        const pending = self.pending orelse {
            result.deinit();
            return null;
        };
        self.pending = null;
        return .{
            .arena = pending.arena,
            .change = pending.change,
            .agent_key = pending.agent_key,
            .session_id = pending.session_id,
            .result = result,
        };
    }

    /// Esc: asks the check to stop. The hooks stop within one poll, and the next `take` returns
    /// `cancelled`. Returns false when no change waits.
    pub fn cancel(self: *State) bool {
        if (self.pending == null) return false;
        return self.gate.requestCancel();
    }

    /// Whether a change waits for its hooks, or for the tick to take their finished decision.
    pub fn isPending(self: *const State) bool {
        return self.pending != null;
    }

    /// The agent, by address, whose submitted pick the waiting change is, or null when the waiting change is no pick.
    pub fn heldPickAgent(self: *const State) ?usize {
        const pending = self.pending orelse return null;
        return if (pending.change.owner() == .pick) pending.agent_key else null;
    }

    /// The agent at `agent_key` left. A change it started can no longer reach it, so its hooks are asked to stop, and
    /// the change keeps no owner: its answer is dropped as one whose agent is gone (R2.1), and an agent that takes the
    /// same address later is never taken for it.
    pub fn forgetAgent(self: *State, agent_key: usize) void {
        const pending = if (self.pending) |*pending| pending else return;
        if (pending.agent_key != agent_key) return;
        pending.agent_key = null;
        _ = self.gate.requestCancel();
    }

    /// Whether the waiting change is a pick the person submitted for the agent at `agent_key`. Until its hooks decide,
    /// that agent's request is being answered, not waiting for the person.
    pub fn holdsPickFor(self: *const State, agent_key: usize) bool {
        return self.heldPickAgent() == agent_key;
    }

    /// Whether Esc and Ctrl-C can still stop the waiting change's hooks: they run. A check that has finished is
    /// no longer active work, as for `cancel`, though the change still waits for the tick (`isPending`).
    pub fn cancelable(self: *const State) bool {
        return self.pending != null and self.gate.cancelable();
    }

    /// The footer's working line while a change waits, or "" when none does.
    pub fn statusText(self: *const State) []const u8 {
        const pending = self.pending orelse return "";
        return switch (pending.change) {
            .permission_mode => "Checking hooks for the permission mode… Esc twice stops it",
            .setting => "Checking hooks for the setting change… Esc twice stops it",
            .model => "Checking hooks for the model change… Esc twice stops it",
            .model_switched => "Running the model switch hooks… Esc twice stops them",
        };
    }

    /// Shutdown: cancels and joins the check, then frees what waits. The hooks stop within one poll, so
    /// exit does not wait on them.
    pub fn deinit(self: *State) void {
        self.gate.deinit();
        if (self.pending) |*pending| pending.arena.deinit();
        self.pending = null;
    }
};

/// Why a finished change did not reach the agent it was made for (R2.1). A change that reaches it is
/// `GatedTarget.agent` (`app_agent_runtime.gatedTarget`), so it has no reason here.
pub const Reach = enum {
    /// The agent or the instance that started the change closed while its hooks ran.
    agent_closed,
    /// The change belongs to the screen, and another agent is on screen now.
    screen_changed,
    /// Its agent is in another session now.
    session_changed,

    /// The notice a dropped `change` shows, naming why it was dropped: the one text every finish shows.
    pub fn droppedNotice(self: Reach, comptime change: []const u8) []const u8 {
        return switch (self) {
            .agent_closed => "The " ++ change ++ " was dropped: its agent closed while its hooks ran.",
            .screen_changed, .session_changed => "The " ++ change ++ " was dropped: the session changed while its hooks ran.",
        };
    }
};

/// Whether `current_session` is the session a finished change was made in. A session without an id matches only a
/// change that had none.
pub fn sameSession(taken: *const Taken, current_session: ?[]const u8) bool {
    const was = taken.session_id orelse return current_session == null;
    const now = current_session orelse return false;
    return std.mem.eql(u8, now, was);
}

// --- tests ---

const testing = std.testing;

/// Approves the hook files under `home`, as `tx hook trust` does, so the check can run their hooks.
fn trustHooks(alloc: std.mem.Allocator, home: []const u8) !void {
    var listed = try hooks_host.folder_trust.review(alloc, .{ .home = home, .workspace_root = home });
    defer listed.deinit();
    _ = try hooks_host.folder_trust.apply(alloc, home, &listed);
}

/// Writes the profile hooks file under `home` and starts a runtime on it, with a PATH for the hooks' shell.
const TestHooks = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    env: std.process.Environ.Map,
    runtime: ?runtime_lifecycle.UserHooksRuntime = null,

    fn init(alloc: std.mem.Allocator, text: []const u8) !TestHooks {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        errdefer alloc.free(home);
        var env = std.process.Environ.Map.init(alloc);
        errdefer env.deinit();
        try env.put("PATH", "/usr/bin:/bin");
        var hooks: TestHooks = .{ .tmp = tmp, .home = home, .env = env };
        try hooks.tmp.dir.createDirPath(io_mod.getIo(), ".tx");
        const file_path = try profile_paths.rootPath(alloc, home, &.{"hooks.json"});
        defer alloc.free(file_path);
        try io_mod.writeFileAtomic(alloc, file_path, text);
        try std.Io.Dir.cwd().setFilePermissions(io_mod.getIo(), file_path, std.Io.File.Permissions.fromMode(0o600), .{});
        try trustHooks(alloc, home);
        return hooks;
    }

    fn deinit(self: *TestHooks, alloc: std.mem.Allocator) void {
        if (self.runtime) |*runtime| runtime.deinit();
        alloc.free(self.home);
        self.env.deinit();
        self.tmp.cleanup();
    }
};
