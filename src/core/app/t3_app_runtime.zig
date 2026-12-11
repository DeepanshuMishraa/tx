//! Bridges an attached T3 thread to the Tx terminal loop.
const std = @import("std");
const t3 = @import("../t3/t3.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const text_utils = @import("../shared/text_utils.zig");
const types = @import("../shared/types.zig");
const ReasoningEffort = types.ReasoningEffort;
const token_estimate = @import("../shared/token_estimate.zig");
const pasted_blocks = @import("../input/pasted_blocks.zig");
const list_window = @import("../shared/list_window.zig");
const rex_workspace = @import("../rex_workspace/rex_workspace.zig");
const leaf = @import("../leaf/leaf.zig");
const connection = @import("../t3/t3.zig").connection;
const shell_runtime = @import("../../ui/shell_runtime.zig");
const image_preview = @import("../../ui/image_preview/image_preview.zig");

pub fn enabled(override: ?[]const u8) bool {
    return if (override) |value| !equal(value, "off") else true;
}

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const reconnect_delay: std.Io.Duration = .fromSeconds(2);
const subscription_idle: std.Io.Duration = .fromSeconds(30);
const max_displayed_messages = 8192;
const max_follow_ups = 32;
const max_follow_up_previews = 4;
const max_follow_up_preview_bytes = 512;
const FollowUp = t3.preference.FollowUp;
const ErrorNotices = t3.preference.ErrorNotices;
const UsageWidget = t3.preference.UsageWidget;
const InlineDiffs = t3.preference.InlineDiffs;
const ui_render = @import("../../ui/render.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const registered_entities = @import("../input/registered_entities.zig");
const Skill = skill_contract.Skill;
/// How often `/widget` has T3 check the limits again. T3 doesn't re-check
/// them on its own while a provider works, so reading its cache stays stale.
const usage_poll_interval: std.Io.Duration = .fromSeconds(60);

pub const Footer = struct {
    model: []const u8 = "T3",
    effort: ?ReasoningEffort = null,
    connection_note: []const u8 = "",
    stream: types.StreamState = .{},
    /// The selected provider's limits while `/widget` is on.
    usage_meter: t3.usage_limits.Windows = .{},
    /// The permission mode while `/widget` is on.
    mode_badge: ?ui_render.ModeBadge = null,
    /// The model runs in fast mode.
    fast: bool = false,
    /// A short error under the input, such as `/fast` on a model without it.
    transient_error: []const u8 = "",
};

/// How long a transient error stays under the input.
const transient_error_ms: i64 = 3000;

const TransientError = struct {
    buffer: [160]u8 = undefined,
    len: usize = 0,
    until_ms: i64,

    fn text(self: *const TransientError) []const u8 {
        return self.buffer[0..self.len];
    }
};

fn modeBadge(mode: t3.RuntimeMode) ui_render.ModeBadge {
    return switch (mode) {
        .@"approval-required" => .{ .label = "ask", .risk = .asks },
        .@"auto-accept-edits" => .{ .label = "accept edits", .risk = .partly },
        .auto => .{ .label = "auto", .risk = .partly },
        .@"full-access" => .{ .label = "never ask", .risk = .never_asks },
    };
}

const Config = struct {
    origin: []const u8,
    thread_id: []const u8,
    token_file: []const u8,
    /// A read-only view of a subagent's thread, opened in a Rex pane.
    watch: bool = false,

    fn fromEnvironment() ?Config {
        const origin = io_mod.getenv("TX_T3_URL");
        if (!enabled(origin)) return null;
        const thread_id = io_mod.getenv("TX_T3_THREAD") orelse "";
        return .{
            .origin = origin orelse "",
            .thread_id = thread_id,
            .token_file = io_mod.getenv("TX_T3_TOKEN_FILE") orelse "",
            .watch = thread_id.len != 0 and equal(io_mod.getenv("TX_T3_WATCH") orelse "", "1"),
        };
    }
};

const ExitTarget = struct {
    config: Config,
    model: ?t3.ModelSelection = null,
};

const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    value: Value = .null,
    last_model: ?t3.ModelSelection = null,
    follow_up: ?FollowUp = null,
    messages: []const t3.turn.Message = &.{},
    /// Turn items in T3's order, and how each user message shows.
    items: []const Value = &.{},
    visibility: std.StringHashMapUnmanaged(t3.turn.Visibility) = .empty,

    /// Fills the derived views. Storage belongs to the snapshot's arena.
    fn index(self: *Snapshot) !void {
        const arena = self.arena.allocator();
        self.messages = try t3.turn.orderedMessages(arena, self.value);
        self.items = try t3.turn.orderedItems(arena, self.value);
        for (self.messages) |view| {
            const id = string(field(view.value, "id"));
            if (id.len != 0) try self.visibility.put(arena, id, view.visibility);
        }
    }

    fn deinit(self: *Snapshot) void {
        self.arena.deinit();
    }
};

const PendingPrompt = struct {
    id: [32]u8,
    stream: types.StreamState,
};

const OutgoingFollowUp = struct {
    text: []u8,
    mode: FollowUp,
    message_id: ?[32]u8 = null,
};

/// T3's own default for new threads (`DEFAULT_RUNTIME_MODE` on the server).
/// `/mode` changes it for the current thread and the threads Tx opens next.
const default_runtime_mode: t3.RuntimeMode = .@"full-access";

/// An image the composer holds, read from disk when the send runs.
const ImageRef = struct { id: usize = 0, path: []const u8, media_type: []const u8 };

/// Picker ids for a question's options; ids must be short ASCII tokens.
const option_ids = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "9", "10", "11", "12", "13", "14", "15", "16" };

const Action = union(enum) {
    send: struct {
        text: []const u8,
        mode: t3.DispatchMode,
        follow_up: bool = false,
        first_message: bool = false,
        images: []const ImageRef = &.{},
    },
    follow_up_preference: FollowUp,
    selection: t3.ModelSelection,
    create: struct {
        project_id: []const u8,
        workspace: []const u8,
        model: t3.ModelSelection,
        prompt: ?[]const u8 = null,
        images: []const ImageRef = &.{},
        runtime_mode: t3.RuntimeMode = default_runtime_mode,
    },
    approve: struct { request_id: []const u8, decision: t3.ApprovalDecision },
    /// `answers_json` is a JSON object of question IDs to answers.
    answer: struct { request_id: []const u8, answers_json: []const u8 },
    rename: []const u8,
    archive,
    runtime_mode: t3.RuntimeMode,
    interaction_mode: t3.InteractionMode,
    stop_subagent: struct { run_id: []const u8, subagent_id: []const u8 },
    stop,
    settle,
    unsettle,
};

/// The commands the `/` picker lists. Ties in use keep this order.
const commands = [_][]const u8{ "/model", "/provider", "/new", "/threads", "/effort", "/fast", "/mode", "/plan", "/rename", "/agents", "/stop", "/settle", "/unsettle", "/archive", "/followup", "/errors", "/usage", "/widget", "/pr", "/checks", "/diff", "/clear", "/sound", "/help", "/quit" };
const thread_only_commands = [_][]const u8{ "/effort", "/stop", "/settle", "/unsettle", "/plan", "/rename", "/agents", "/archive" };
const CommandUsage = [commands.len]u32;

/// Positions in `commands`, most used first.
fn commandOrder(usage: CommandUsage) [commands.len]usize {
    var order: [commands.len]usize = undefined;
    for (&order, 0..) |*slot, index| slot.* = index;
    std.sort.insertion(usize, &order, usage, struct {
        fn moreUsed(counts: CommandUsage, left: usize, right: usize) bool {
            return counts[left] > counts[right];
        }
    }.moreUsed);
    return order;
}

test "the T3 command picker lists the most used commands first" {
    var usage: CommandUsage = @splat(0);
    const mode = for (commands, 0..) |command, index| {
        if (equal(command, "/mode")) break index;
    } else unreachable;
    try std.testing.expectEqualStrings("/model", commands[commandOrder(usage)[0]]);
    usage[mode] = 3;
    const order = commandOrder(usage);
    try std.testing.expectEqualStrings("/mode", commands[order[0]]);
    try std.testing.expectEqualStrings("/model", commands[order[1]]);
}

const exit_settle_timeout: std.Io.Duration = .fromMilliseconds(1200);

/// The `/usage` panel: none at the tail, the limits shown, or a check
/// running with a spinner in the panel's place.
const UsagePanel = enum { none, shown, refreshing };

/// Wakes the loop each spinner frame until `spinning` clears.
fn tickUsageSpinner(spinning: *const std.atomic.Value(bool), io: std.Io) void {
    while (spinning.load(.acquire)) {
        shell_runtime.wakeLoop();
        io.sleep(.fromMilliseconds(80), .awake) catch return;
    }
}

pub const Picker = struct {
    pub const Kind = enum { commands, providers, model_providers, models, model_effort, effort, threads, follow_up, error_notices, usage_widget, modes, approval, question };

    pub const capacity = 512;

    kind: Kind,
    prefix: []const u8,
    ids: [capacity][]const u8 = undefined,
    labels: [capacity][]const u8 = undefined,
    count: usize = 0,
    index: usize = 0,
    /// First visible row when the list is taller than the footer allows.
    window_start: usize = 0,
    /// Rows from here on are skills; `ids` holds each skill's name.
    skill_start: usize = capacity,

    pub fn isSkill(self: *const Picker, index: usize) bool {
        return index >= self.skill_start and index < self.count;
    }

    /// Adds a skill row labeled `/name`, the label written into `text`,
    /// which outlives the picker.
    fn addSkill(self: *Picker, skill: Skill, text: *SkillLabelText) void {
        if (self.count == self.ids.len or skill.name.len == 0) return;
        const label = text.put(skill.name) orelse return;
        self.ids[self.count] = skill.name;
        self.labels[self.count] = label;
        self.count += 1;
    }

    fn add(self: *Picker, id: []const u8, label: []const u8, query: []const u8) void {
        if (self.count == self.ids.len or id.len == 0 or id.len > 256) return;
        for (id) |byte| if (byte <= ' ' or byte > '~') return;
        if (query.len != 0 and std.ascii.findIgnoreCase(id, query) == null and
            std.ascii.findIgnoreCase(label, query) == null) return;
        for (label) |byte| {
            if (byte < ' ' or byte == 0x7f) {
                self.add(id, id, query);
                return;
            }
        }
        self.ids[self.count] = id;
        self.labels[self.count] = label;
        self.count += 1;
    }
};

/// The `/name` labels of the picker's skill rows. The state owns it so the
/// labels stay valid while a copied picker is drawn; each build rewrites it.
const SkillLabelText = struct {
    bytes: [16384]u8 = undefined,
    len: usize = 0,

    fn put(self: *SkillLabelText, name: []const u8) ?[]const u8 {
        const label_len = name.len + 1;
        if (self.bytes.len - self.len < label_len) return null;
        const label = self.bytes[self.len..][0..label_len];
        label[0] = '/';
        @memcpy(label[1..], name);
        self.len += label_len;
        return label;
    }
};

const ActionJob = struct {
    arena: std.heap.ArenaAllocator,
    action: Action,
    command_id: [32]u8,
    message_id: [32]u8,
    prompt_id: [32]u8,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    created_thread: bool = false,
    model_to_remember: ?t3.ModelSelection = null,
    preference_failure: ?anyerror = null,
};

pub const State = struct {
    config: ?Config = null,
    initialized: bool = false,
    picker_index: usize = 0,
    picker_window_start: usize = 0,
    /// The composer text the picker last listed for.
    picker_input_hash: u64 = 0,
    /// How often each of `commands` ran; null until first read from the profile.
    command_usage: ?CommandUsage = null,
    transient_error: ?TransientError = null,
    skill_label_text: SkillLabelText = .{},
    rex: rex_workspace.Workspace = .{},
    rex_started: bool = false,
    /// Edits draw their diff under their row; `i` flips it. Null until read
    /// from the profile.
    inline_diffs: ?InlineDiffs = null,
    /// The thread has a finished edit, so `i` has a diff to show.
    saw_edit: bool = false,
    /// Each edit's unified diff by item ID, "" when T3 has none. T3 leaves
    /// diffs out of the projection, so they are read when first shown.
    diffs: std.StringHashMapUnmanaged([]u8) = .empty,
    /// Edits the next diff read asks T3 for.
    diffs_wanted: std.ArrayList([]u8) = .empty,
    diff_read: ?*DiffRead = null,
    diff_read_task: ?std.Io.Future(void) = null,
    /// Diffs arrived after their rows were drawn: redraw once no turn streams.
    diffs_stale: bool = false,
    /// The tab label last sent to Rex.
    tab_title: std.ArrayList(u8) = .empty,
    /// Subagents with a Rex pane: true while open, false once closed.
    panes: std.StringHashMapUnmanaged(bool) = .empty,
    /// Answers given so far to a multi-question request, as JSON object
    /// members; T3 receives them together once the last question is answered.
    answers: std.ArrayList(u8) = .empty,
    answered: usize = 0,
    answers_request: std.ArrayList(u8) = .empty,

    // Only these three fields cross the lock from the refresh task to the UI.
    mutex: std.Io.Mutex = .init,
    pending_projection: ?Snapshot = null,
    pending_catalog: ?Snapshot = null,
    pending_threads: ?Snapshot = null,
    discovery_error: ?anyerror = null,
    connection_failure: ?anyerror = null,
    usage_failure: ?anyerror = null,
    /// A one-time usage read has posted its result.
    usage_read_done: bool = false,

    /// Reads the provider catalog for its usage limits: once for `/usage`, or
    /// every `usage_poll_interval` while `/widget` is on.
    usage_poll: ?std.Io.Future(void) = null,
    usage_poll_repeats: bool = false,
    /// `/usage`'s own read, after T3 checks the limits again.
    usage_check: ?std.Io.Future(void) = null,
    /// `/usage` waits for the next catalog to print.
    usage_report_pending: bool = false,
    /// The `/usage` panel at the transcript's tail, redrawn in place.
    usage_panel: UsagePanel = .none,
    usage_panel_entry: ?u32 = null,
    /// Wakes the loop to turn the spinner while a check runs.
    usage_spinner: ?std.Io.Future(void) = null,
    usage_spinning: std.atomic.Value(bool) = .init(false),
    usage_spinner_shown: usize = std.math.maxInt(usize),
    /// The /widget choice; null until first read from the profile.
    usage_widget: ?UsageWidget = null,

    refresh: ?std.Io.Future(void) = null,
    discovery: ?std.Io.Future(void) = null,
    discovery_started: bool = false,
    threads: ?Snapshot = null,
    attached_thread: ?[]u8 = null,
    action: ?std.Io.Future(void) = null,
    job: ?*ActionJob = null,
    stop_action: ?std.Io.Future(void) = null,
    stop_job: ?*ActionJob = null,
    uncertain_send: ?*ActionJob = null,
    projection: ?Snapshot = null,
    catalog: ?Snapshot = null,
    displayed: std.StringHashMapUnmanaged(void) = .empty,
    summarized: std.StringHashMapUnmanaged(void) = .empty,
    /// The tool rows drawn so far, by T3 item ID, and how each last ended.
    tools: std.StringHashMapUnmanaged(t3.activity.State) = .empty,
    preferred: ?std.json.Parsed(t3.ModelSelection) = null,
    pending_prompt: ?PendingPrompt = null,
    follow_up: ?FollowUp = null,
    runtime_mode: t3.RuntimeMode = default_runtime_mode,
    outgoing_follow_ups: std.ArrayList(OutgoingFollowUp) = .empty,
    /// The /errors choice; null until first read from the profile.
    error_notices: ?ErrorNotices = null,
    stop_after_ack: bool = false,
    settlement_pending: bool = false,
    /// Protected by mutex with the attached thread ID. The exit action can
    /// read both from the signal closer while the UI is still running.
    settled_before_exit: bool = false,
    /// A creation T3 acknowledged while the composer still awaits the job.
    created_thread_for_exit: ?[32]u8 = null,
    thread_settled: bool = false,
    /// A message sent to a settled thread waits in the composer while the
    /// thread unsettles, then goes out.
    send_after_unsettle: bool = false,
    remote_stream: types.StreamState = .{},
    live_reply: std.ArrayList(u8) = .empty,
    last_reported_failure: ?anyerror = null,

    pub fn active(self: *State) bool {
        if (!self.initialized) {
            self.config = Config.fromEnvironment();
            self.initialized = true;
        }
        return self.config != null;
    }

    pub fn ownsThread(self: *const State) bool {
        const config = self.config orelse return false;
        return !config.watch and config.thread_id.len != 0;
    }

    /// Tells the terminal (OSC 7577) that `TX_T3_THREAD=<id> tx` resumes this
    /// tab. Rex then brings the thread back after a restart, and the Rex
    /// "Tx: Threads…" picker finds the tab by that argument. A fresh
    /// composer withdraws the record; a subagent watcher reports nothing.
    pub fn reportResume(self: *State, app: anytype) void {
        const App = @TypeOf(app.*);
        if (!self.active() or self.config.?.watch) return;
        const token = App.programResumeToken() orelse return;
        const pid: u32 = @intCast(std.c.getpid());
        const time_s = @divFloor(io_mod.milliTimestamp(), std.time.ms_per_s);
        const thread_id = self.config.?.thread_id;
        if (thread_id.len == 0) {
            const bytes = app.program_resume.clear(token, pid, time_s) orelse return;
            // The same thread, attached again, reports again.
            app.program_resume.last_session_len = null;
            app.writeProgramResume(bytes);
            return;
        }
        if (!app.program_resume.changed(thread_id)) return;
        var exe_buf: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe = App.programResumeExecutable(&exe_buf) orelse "tx";
        var thread_buf: [256]u8 = undefined;
        var url_buf: [1024]u8 = undefined;
        var argv: [4][]const u8 = undefined;
        var count: usize = 0;
        argv[count] = "/usr/bin/env";
        count += 1;
        argv[count] = std.fmt.bufPrint(&thread_buf, "TX_T3_THREAD={s}", .{thread_id}) catch return;
        count += 1;
        if (io_mod.getenv("TX_T3_URL")) |url| {
            argv[count] = std.fmt.bufPrint(&url_buf, "TX_T3_URL={s}", .{url}) catch return;
            count += 1;
        }
        argv[count] = exe;
        count += 1;
        const process: @TypeOf(app.program_resume).Process = .{ .pid = pid, .time_s = time_s, .executable = exe, .cwd = app.workspace_root };
        const bytes = app.program_resume.updateArgv(token, process, thread_id, argv[0..count]) orelse return;
        app.writeProgramResume(bytes);
    }

    pub fn footer(self: *const State, cwd: []const u8) Footer {
        var view: Footer = .{};
        view.stream = self.stream();
        const cancelling = self.stop_after_ack or self.stop_job != null;
        if (self.config.?.thread_id.len == 0) {
            if (self.threads == null) {
                view.connection_note = if (!self.discovery_started or self.discovery != null)
                    "Connecting to T3…"
                else
                    "T3 unavailable";
            }
            if (self.defaultModel(cwd)) |model| {
                view.model = model.model;
                view.usage_meter = self.usageMeter(model.instanceId);
                if (self.usage_widget == .on) view.mode_badge = modeBadge(self.runtime_mode);
                const catalog: t3.Catalog = .{ .config = self.catalog.?.value, .project_id = string(field(self.workspaceProject(cwd), "id")), .cwd = cwd };
                const descriptor = reasoningDescriptor(catalog, model.instanceId, model.model);
                const option_id = reasoningOptionId(descriptor);
                view.effort = defaultEffort(descriptor);
                for (model.options) |option| {
                    if (equal(option.id, option_id)) {
                        view.effort = ReasoningEffort.parseNamed(string(option.value)) orelse view.effort;
                        break;
                    }
                }
                if (findModel(catalog, model.instanceId, model.model)) |details| if (details.fast()) |switch_| {
                    view.fast = switch_.isOn(selectedOption(model.options, switch_.option_id));
                };
            }
            if (cancelling) view.connection_note = "Cancelling…";
            view.transient_error = self.transientErrorText();
            return view;
        }
        if (self.last_reported_failure != null) {
            view.connection_note = "Reconnecting to T3…";
        } else if (self.projection == null) {
            view.connection_note = "Connecting to the T3 thread…";
        }
        if (cancelling) view.connection_note = "Cancelling…";
        if (self.send_after_unsettle and view.connection_note.len == 0) {
            view.connection_note = "Reopening the thread…";
        } else if (self.thread_settled and view.connection_note.len == 0) view.connection_note = "Settled · send a message to continue";
        if (self.settlement_pending and !cancelling) {
            view.connection_note = if (self.stream().active) "Will settle after the turn" else "Settling in T3…";
        }
        const thread = field(if (self.projection) |snapshot| snapshot.value else .null, "thread");
        const selection = field(thread, "modelSelection");
        const model = string(field(selection, "model"));
        if (model.len == 0) return view;
        view.model = model;
        view.usage_meter = self.usageMeter(string(field(selection, "instanceId")));
        if (self.usage_widget == .on) view.mode_badge = modeBadge(t3.RuntimeMode.parse(string(field(thread, "runtimeMode"))) orelse self.runtime_mode);
        const descriptor = if (self.catalog) |snapshot|
            reasoningDescriptor(.{ .config = snapshot.value, .project_id = string(field(thread, "projectId")), .cwd = cwd }, string(field(selection, "instanceId")), model)
        else
            null;
        const option_id = reasoningOptionId(descriptor);
        view.effort = defaultEffort(descriptor);
        for (array(field(selection, "options"))) |option| {
            if (!equal(string(field(option, "id")), option_id)) continue;
            view.effort = ReasoningEffort.parseNamed(string(field(option, "value"))) orelse view.effort;
            break;
        }
        if (self.catalog) |snapshot| {
            const catalog: t3.Catalog = .{ .config = snapshot.value, .project_id = string(field(thread, "projectId")), .cwd = cwd };
            if (findModel(catalog, string(field(selection, "instanceId")), model)) |details| if (details.fast()) |switch_| {
                view.fast = switch_.isOn(projectedOption(selection, switch_.option_id));
            };
        }
        view.transient_error = self.transientErrorText();
        return view;
    }

    fn transientErrorText(self: *const State) []const u8 {
        const shown = if (self.transient_error) |*shown| shown else return "";
        return shown.text();
    }

    /// Shows `text` in red under the input for a few seconds.
    fn showTransientError(self: *State, app: anytype, comptime format: []const u8, args: anytype) void {
        var shown: TransientError = .{ .until_ms = io_mod.milliTimestamp() + transient_error_ms };
        var writer: std.Io.Writer = .fixed(&shown.buffer);
        // Text past the buffer is cut; what fits still says what went wrong.
        writer.print(format, args) catch {};
        shown.len = writer.end;
        self.transient_error = shown;
        app.shell.render_requests.request(.footer);
    }

    pub fn stream(self: *const State) types.StreamState {
        if (self.remote_stream.active) return self.remote_stream;
        return if (self.pending_prompt) |prompt| prompt.stream else .{};
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        const io = io_mod.getIo();
        if (self.refresh) |*future| future.cancel(io);
        if (self.discovery) |*future| future.cancel(io);
        if (self.usage_poll) |*future| future.cancel(io);
        if (self.usage_check) |*future| future.cancel(io);
        if (self.diff_read_task) |*future| future.cancel(io);
        if (self.diff_read) |read| read.destroy(alloc);
        var diffs = self.diffs.iterator();
        while (diffs.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            alloc.free(entry.value_ptr.*);
        }
        self.diffs.deinit(alloc);
        for (self.diffs_wanted.items) |id| alloc.free(id);
        self.diffs_wanted.deinit(alloc);
        self.usage_spinning.store(false, .release);
        if (self.usage_spinner) |*future| future.cancel(io);
        if (self.attached_thread) |id| alloc.free(id);
        if (self.pending_threads) |*snapshot| snapshot.deinit();
        if (self.threads) |*snapshot| snapshot.deinit();
        if (self.action) |*future| future.cancel(io);
        if (self.job) |job| destroyJob(job, alloc);
        if (self.stop_action) |*future| future.cancel(io);
        if (self.stop_job) |job| destroyJob(job, alloc);
        if (self.uncertain_send) |job| destroyJob(job, alloc);
        if (self.pending_projection) |*snapshot| snapshot.deinit();
        if (self.pending_catalog) |*snapshot| snapshot.deinit();
        if (self.projection) |*snapshot| snapshot.deinit();
        if (self.catalog) |*snapshot| snapshot.deinit();
        if (self.preferred) |preferred| preferred.deinit();
        freeIds(alloc, &self.displayed);
        freeIds(alloc, &self.summarized);
        freeIds(alloc, &self.tools);
        for (self.outgoing_follow_ups.items) |follow_up| alloc.free(follow_up.text);
        self.outgoing_follow_ups.deinit(alloc);
        self.live_reply.deinit(alloc);
        self.answers.deinit(alloc);
        self.rex.deinit();
        self.tab_title.deinit(alloc);
        freeIds(alloc, &self.panes);
        self.answers_request.deinit(alloc);
        self.* = .{};
    }

    pub fn tick(self: *State, app: anytype) !void {
        if (!self.active() or app.shell.render_requests.hasReason(.first_frame)) return;
        const io = io_mod.getIo();
        if (!self.rex_started) {
            self.rex_started = true;
            self.rex.init(app.alloc, .{
                .rex = .{
                    .rex_bin_dir = io_mod.getenv("REX_BIN_DIR"),
                    .rex_block = io_mod.getenv("REX_BLOCK"),
                    .rex_server = io_mod.getenv("REX_SERVER"),
                },
                .t3_url = io_mod.getenv("TX_T3_URL"),
            }, app.workspace_root);
            // Once per launch; a watcher pane shares its parent's session.
            const label = rex_workspace.sessionLabel(app.workspace_root);
            if (app.rex_session_rename_enabled and !self.config.?.watch and label.len != 0) _ = self.rex.send(.{ .name_session = label });
            // Rex's "Tx: Threads…" sets this for the tab it opens. The app
            // may not know the tab yet when the palette's action ends, so
            // the Tx running in it asks the app to show it.
            if (equal(io_mod.getenv("TX_T3_SHOW_TAB") orelse "", "1")) _ = self.rex.send(.show_tab);
        }
        if (self.transient_error) |shown| if (io_mod.milliTimestamp() >= shown.until_ms) {
            self.transient_error = null;
            app.shell.render_requests.request(.footer);
        };
        if (self.config.?.thread_id.len == 0 and !self.discovery_started) {
            self.discovery = try io.concurrent(discoverThreads, .{ self, app.alloc, io, self.config.? });
            self.discovery_started = true;
            app.shell.render_requests.request(.footer);
        }
        self.mutex.lockUncancelable(io);
        const projection = self.pending_projection;
        self.pending_projection = null;
        const catalog = self.pending_catalog;
        self.pending_catalog = null;
        const failure = self.connection_failure;
        const threads = self.pending_threads;
        self.pending_threads = null;
        const discovery_error = self.discovery_error;
        self.discovery_error = null;
        const usage_failure = self.usage_failure;
        self.usage_failure = null;
        const usage_read_done = self.usage_read_done;
        self.usage_read_done = false;
        self.mutex.unlock(io);

        if (usage_read_done) {
            if (self.usage_check) |*future| future.await(io);
            self.usage_check = null;
        }
        try self.turnUsageSpinner(app);
        try self.collectDiffs(app);
        const live_usage = self.usageWidget() == .on and !self.config.?.watch;
        if (!live_usage and self.usage_poll != null and self.usage_poll_repeats) {
            self.usage_poll.?.cancel(io);
            self.usage_poll = null;
        }
        if (live_usage and self.usage_poll == null) try self.startUsagePoll(app.alloc, true);

        if (threads != null or discovery_error != null) {
            if (self.discovery) |*future| future.await(io);
            self.discovery = null;
            app.shell.render_requests.request(.footer);
        }
        if (discovery_error) |err| {
            try report(app, "Couldn't load threads", err);
            try notice(app, "Use /threads and Tab to retry.", false);
        }
        if (threads) |snapshot| {
            if (self.threads) |*old| old.deinit();
            self.threads = snapshot;
        }
        if (self.refresh == null and self.config.?.thread_id.len != 0) {
            self.refresh = try io.concurrent(refreshLoop, .{ self, app.alloc, io, self.config.? });
            app.shell.render_requests.request(.footer);
        }

        if (catalog) |value| {
            if (self.catalog) |*old| old.deinit();
            self.catalog = value;
            if (self.follow_up == null) self.follow_up = value.follow_up;
            app.shell.render_requests.request(.footer);
        }
        // Only `/usage`'s own fresh read prints; a /widget poll may land first.
        if (self.usage_report_pending and usage_read_done) {
            self.usage_report_pending = false;
            self.stopUsageSpinner();
            if (catalog != null) {
                try self.writeUsage(app);
            } else if (usage_failure) |err| {
                try self.dropUsagePanel(app);
                try report(app, "Couldn't read usage limits from T3", err);
            }
        }
        if (projection) |value| {
            self.mutex.lockUncancelable(io);
            var previous = self.projection;
            self.projection = value;
            self.mutex.unlock(io);
            defer if (previous) |*old| old.deinit();
            try self.renderMessages(app, value, if (previous) |old| old.value else .null);
            try self.syncRex(app.alloc, value.value);
            const settled = isSettled(field(value.value, "thread"));
            if (settled and !self.thread_settled and !self.settlement_pending) {
                try notice(app, if (self.rex.available())
                    "This thread is settled. Send a message to continue it, or /settle to close this tab."
                else
                    "This thread is settled. Send a message to continue it, or /settle to open a fresh chat.", false);
            }
            self.thread_settled = settled;
            app.shell.render_requests.request(.footer);
        }
        if (failure != self.last_reported_failure) {
            self.last_reported_failure = failure;
            app.shell.render_requests.request(.footer);
            if (failure) |err| try report(app, "Lost the T3 connection", err);
        }

        if (self.stop_job) |job| {
            if (job.done.load(.acquire)) {
                if (self.stop_action) |*future| future.await(io);
                self.stop_action = null;
                self.stop_job = null;
                defer destroyJob(job, app.alloc);
                if (job.failure) |err| try report(app, "Could not stop the turn", err);
                app.shell.render_requests.request(.footer);
            }
        }
        if (self.job) |job| {
            if (!job.done.load(.acquire)) return;
            if (self.action) |*future| future.await(io);
            self.action = null;
            self.job = null;
            const stop_requested = self.stop_after_ack;
            self.stop_after_ack = false;
            var retained = false;
            defer if (!retained) destroyJob(job, app.alloc);
            if (job.created_thread or job.failure == null) {
                if (job.model_to_remember) |model| {
                    const arena = try app.alloc.create(std.heap.ArenaAllocator);
                    errdefer app.alloc.destroy(arena);
                    arena.* = .init(app.alloc);
                    errdefer arena.deinit();
                    const selection = try copySelection(arena.allocator(), model);
                    if (self.preferred) |previous| previous.deinit();
                    self.preferred = .{ .value = selection, .arena = arena };
                }
                if (job.preference_failure) |err| try report(app, "Couldn't save the model choice", err);
            }
            if (job.created_thread) {
                try self.attach(app.alloc, &job.message_id);
                try self.presentReply(app, "");
                if (job.action.create.prompt == null) self.pending_prompt = null;
            }
            if (job.failure) |err| {
                if (job.action == .unsettle) {
                    self.send_after_unsettle = false;
                    try report(app, "Could not unsettle the thread. Your message is still in the composer", err);
                    app.shell.render_requests.request(.footer);
                    return;
                }
                if (job.action == .settle) {
                    self.settlement_pending = false;
                    try report(app, "Could not settle the thread", err);
                    app.shell.render_requests.request(.footer);
                    return;
                }
                if (job.action == .send or (job.action == .create and job.action.create.prompt != null)) {
                    const follow_up = job.action == .send and job.action.send.follow_up;
                    const id = if (job.action == .send) &job.message_id else &job.prompt_id;
                    const observed = self.messageObserved(id);
                    if (follow_up) {
                        self.removeFollowUp(app.alloc, id);
                    } else self.pending_prompt = null;
                    if (!observed) {
                        const draft = if (job.action == .send) job.action.send.text else job.action.create.prompt.?;
                        if (app.input_runtime.edit_state.input.items.len == 0) {
                            try app.input_runtime.insertionState().insertSlice(app.alloc, draft, .clear);
                        } else {
                            const safe = try text_utils.dupeTerminalSafeText(app.alloc, draft);
                            defer app.alloc.free(safe);
                            const body = try app.alloc.print("Delivery could not be confirmed for:\n{s}", .{safe});
                            defer app.alloc.free(body);
                            try notice(app, body, true);
                        }
                    }
                    app.shell.render_requests.request(.footer);
                }
                if (job.created_thread and job.action == .create) {
                    if (job.action.create.prompt) |prompt| {
                        job.action = .{ .send = .{ .text = prompt, .mode = .start } };
                        job.command_id = job.prompt_id;
                        job.message_id = job.prompt_id;
                    }
                }
                if (job.action == .send and err != error.T3CommandRejected and !self.messageObserved(&job.message_id)) {
                    if (self.uncertain_send) |previous| destroyJob(previous, app.alloc);
                    self.uncertain_send = job;
                    retained = true;
                }
                try report(app, "Couldn't send to T3", err);
                if (stop_requested and self.config.?.thread_id.len != 0 and self.stop_job == null) try self.startAction(app.alloc, .stop);
                return;
            }
            if (job.action == .follow_up_preference) {
                self.follow_up = job.action.follow_up_preference;
                try notice(app, if (self.follow_up.? == .queue) "Follow-ups queue after the current turn." else "Follow-ups steer the current turn.", false);
            }
            if (job.action == .unsettle) {
                self.thread_settled = false;
                if (self.send_after_unsettle) {
                    self.send_after_unsettle = false;
                    // The draft is still in the composer; send it now.
                    _ = try self.submit(app);
                } else {
                    try notice(app, "Thread unsettled. You can continue the conversation.", false);
                }
            }
            if (job.action == .settle) {
                try self.finishSettlement(app);
                return;
            }
            if (stop_requested and self.config.?.thread_id.len != 0 and self.stop_job == null) try self.startAction(app.alloc, .stop);
            app.shell.render_requests.request(.footer);
        }
        try self.advanceFollowUps(app);
        try self.advanceSettlement(app);
    }

    fn attach(self: *State, alloc: Allocator, id: []const u8) !void {
        const next = if (id.len == 0) null else try alloc.dupe(u8, id);
        const io = io_mod.getIo();
        if (self.refresh) |*future| future.cancel(io);
        self.refresh = null;
        if (self.config.?.thread_id.len != 0) {
            for (self.outgoing_follow_ups.items) |follow_up| alloc.free(follow_up.text);
            self.outgoing_follow_ups.clearRetainingCapacity();
        }
        self.remote_stream = .{};
        self.thread_settled = false;
        self.send_after_unsettle = false;
        self.mutex.lockUncancelable(io);
        var previous_projection = self.projection;
        defer if (previous_projection) |*previous| previous.deinit();
        self.projection = null;
        if (self.attached_thread) |previous| alloc.free(previous);
        self.attached_thread = next;
        self.config.?.thread_id = next orelse "";
        self.settled_before_exit = false;
        self.created_thread_for_exit = null;
        if (self.pending_projection) |*previous| previous.deinit();
        self.pending_projection = null;
        self.connection_failure = null;
        self.mutex.unlock(io);
        self.last_reported_failure = null;
        if (self.uncertain_send) |previous| destroyJob(previous, alloc);
        self.uncertain_send = null;
    }

    pub fn requestExit(self: *State, app: anytype) bool {
        if (!self.active()) return false;
        app.should_exit = true;
        return true;
    }

    pub fn settleOnClose(context: *anyopaque) void {
        const self: *State = @ptrCast(@alignCast(context));
        const io = io_mod.getIo();
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const target = self.copyExitTarget(arena.allocator(), io) catch |err| {
            reportExitSettlementFailure(err);
            return;
        } orelse return;
        const alloc = arena.allocator();
        rememberModelOnExit(io, alloc, target);
        const settle_target: t3.exit_settle.Target = .{
            .thread_id = target.config.thread_id,
            .origin = target.config.origin,
            .token_file = target.config.token_file,
        };
        // A closed pane kills this process before a settle can finish here,
        // so a detached process settles the thread instead.
        t3.exit_settle.spawnDetached(alloc, io, settle_target) catch |err| {
            debug_trace.logf("t3", "detached settle not started err={s}; settling before exit", .{@errorName(err)});
            settleBeforeDeadline(io, alloc, settle_target) catch |settle_err| reportExitSettlementFailure(settle_err);
        };
    }

    fn copyExitTarget(self: *State, alloc: Allocator, io: std.Io) !?ExitTarget {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var config = self.config orelse return null;
        if (config.watch or self.settled_before_exit) return null;
        const thread_id = if (config.thread_id.len != 0)
            config.thread_id
        else if (self.created_thread_for_exit) |*id|
            id
        else
            return null;
        config.thread_id = try alloc.dupe(u8, thread_id);
        return .{ .config = config, .model = self.copyProjectedSelection(alloc) };
    }

    fn advanceSettlement(self: *State, app: anytype) !void {
        if (!self.settlement_pending or self.job != null or self.stop_job != null or self.stream().active) return;
        if (self.config.?.thread_id.len == 0 or self.thread_settled) {
            try self.finishSettlement(app);
            return;
        }
        try self.startAction(app.alloc, .settle);
    }

    fn finishSettlement(self: *State, app: anytype) !void {
        if (!self.settlement_pending) return;
        self.settlement_pending = false;
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        self.settled_before_exit = true;
        self.mutex.unlock(io);
        // In Rex, /settle closes the thread's tab; closing the pane ends Tx.
        // The fresh composer below stays in case Rex can't close it.
        _ = self.rex.send(.close_tab);
        try self.attach(app.alloc, "");
        self.discovery_started = self.discovery != null;
        self.pending_prompt = null;
        self.live_reply.clearRetainingCapacity();
        freeIds(app.alloc, &self.displayed);
        freeIds(app.alloc, &self.summarized);
        freeIds(app.alloc, &self.tools);
        try app.clearT3Transcript();
    }

    pub fn picker(self: *State, input: []const u8, cwd: []const u8, skills: []const Skill) ?Picker {
        // A changed query starts a new list, so a highlight left from an
        // earlier one never picks the wrong row.
        const input_hash = std.hash.Wyhash.hash(0, input);
        if (input_hash != self.picker_input_hash) {
            self.picker_input_hash = input_hash;
            self.picker_index = 0;
            self.picker_window_start = 0;
        }
        var view = self.buildPicker(input, cwd, skills) orelse return null;
        view.window_start = list_window.updateEdgeStart(self.picker_window_start, view.count, view.index, list_window.default_max_picker_rows);
        return view;
    }

    /// The request the active run waits on, unless Tx already sent its answer.
    fn pendingRequest(self: *const State) ?t3.requests.Pending {
        const snapshot = self.projection orelse return null;
        if (self.job) |job| if (job.action == .approve or job.action == .answer) return null;
        return t3.requests.pending(snapshot.value);
    }

    fn answeredSoFar(self: *const State, request_id: []const u8) usize {
        return if (equal(self.answers_request.items, request_id)) self.answered else 0;
    }

    fn requestPicker(self: *const State, request: t3.requests.Pending) ?Picker {
        switch (request.kind) {
            .approval => {
                var view: Picker = .{ .kind = .approval, .prefix = "" };
                var buf: [8]t3.requests.Choice = undefined;
                for (t3.requests.choices(request, &buf)) |choice| view.add(@tagName(choice.decision), choice.label, "");
                return view;
            },
            .user_input => {
                const questions = request.questions();
                const next = self.answeredSoFar(request.id);
                if (next >= questions.len) return null;
                var view: Picker = .{ .kind = .question, .prefix = "" };
                for (array(field(questions[next], "options")), 0..) |option, index| {
                    if (index == option_ids.len) break;
                    view.add(option_ids[index], string(field(option, "label")), "");
                }
                return if (view.count == 0) null else view;
            },
        }
    }

    fn buildPicker(self: *State, input: []const u8, cwd: []const u8, skills: []const Skill) ?Picker {
        if (!self.active()) return null;
        if (input.len == 0) {
            const request = self.pendingRequest() orelse return null;
            var view = self.requestPicker(request) orelse return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        const command_end = std.mem.indexOfScalar(u8, input, ' ') orelse {
            if (input.len == 0 or input[0] != '/') return null;
            var view: Picker = .{ .kind = .commands, .prefix = "" };
            const attached = self.config.?.thread_id.len != 0;
            for (commandOrder(self.commandUsage())) |position| {
                const command = commands[position];
                if (equal(command, "/threads") and attached) continue;
                if (!attached and for (thread_only_commands) |only| {
                    if (equal(command, only)) break true;
                } else false) continue;
                if (std.mem.startsWith(u8, command, input)) view.add(command, command, "");
            }
            // Skills follow the commands: names that start with the query,
            // then names that only contain it.
            view.skill_start = view.count;
            self.skill_label_text.len = 0;
            const query = input[1..];
            for ([_]bool{ true, false }) |prefix_pass| {
                for (skills) |skill| {
                    const starts = std.ascii.startsWithIgnoreCase(skill.name, query);
                    if (starts != prefix_pass) continue;
                    if (!starts and std.ascii.findIgnoreCase(skill.name, query) == null) continue;
                    view.addSkill(skill, &self.skill_label_text);
                }
            }
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        };
        const name = input[0..command_end];
        const argument = input[command_end + 1 ..];
        if (equal(name, "/followup")) {
            var view: Picker = .{ .kind = .follow_up, .prefix = input[0 .. command_end + 1] };
            const current = self.followUpMode();
            view.add(@tagName(current), if (current == .queue) "Queue (current)" else "Steer (current)", argument);
            view.add(if (current == .queue) "steer" else "queue", if (current == .queue) "Steer" else "Queue", argument);
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        if (equal(name, "/errors")) {
            var view: Picker = .{ .kind = .error_notices, .prefix = input[0 .. command_end + 1] };
            const current = self.errorNotices();
            view.add(@tagName(current), if (current == .on) "Show T3 errors (current)" else "Hide T3 errors (current)", argument);
            view.add(if (current == .on) "off" else "on", if (current == .on) "Hide T3 errors" else "Show T3 errors", argument);
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        if (equal(name, "/widget")) {
            var view: Picker = .{ .kind = .usage_widget, .prefix = input[0 .. command_end + 1] };
            const current = self.usageWidget();
            view.add(@tagName(current), if (current == .on) "Show usage in the footer (current)" else "Hide usage in the footer (current)", argument);
            view.add(if (current == .on) "off" else "on", if (current == .on) "Hide usage in the footer" else "Show usage in the footer", argument);
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        if (equal(name, "/mode")) {
            var view: Picker = .{ .kind = .modes, .prefix = input[0 .. command_end + 1] };
            const current = field(field(if (self.projection) |snapshot| snapshot.value else .null, "thread"), "runtimeMode");
            const active_mode = t3.RuntimeMode.parse(string(current)) orelse self.runtime_mode;
            inline for (comptime std.enums.values(t3.RuntimeMode)) |mode| {
                const label = switch (mode) {
                    .@"approval-required" => "Ask before every action",
                    .@"auto-accept-edits" => "Accept edits, ask before commands",
                    .auto => "Let the provider decide",
                    .@"full-access" => "Never ask",
                };
                view.add(@tagName(mode), if (mode == active_mode) label ++ " (current)" else label, argument);
            }
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        if (equal(name, "/threads") and self.config.?.thread_id.len == 0) {
            const threads = self.threads orelse return null;
            var view: Picker = .{ .kind = .threads, .prefix = input[0 .. command_end + 1] };
            // Threads from this workspace's project only; every project when T3 has none for it.
            const project_id = string(field(self.workspaceProject(cwd), "id"));
            for (array(field(threads.value, "threads"))) |thread| {
                if (!isThreadAvailable(thread)) continue;
                // Subagent threads show in their parent thread, not here.
                if (isSubagentThread(thread)) continue;
                if (project_id.len != 0 and !equal(string(field(thread, "projectId")), project_id)) continue;
                view.add(string(field(thread, "id")), threadLabel(thread), argument);
            }
            if (view.count == 0) return null;
            view.index = self.picker_index % view.count;
            return view;
        }
        const config = self.catalog orelse return null;
        const projection = if (self.projection) |snapshot| snapshot.value else .null;
        const is_model = equal(name, "/model") or equal(name, "/new");
        const model_group_end = if (is_model) std.mem.indexOfScalar(u8, argument, ' ') else null;
        const model_end = if (model_group_end) |end| std.mem.indexOfScalar(u8, argument[end + 1 ..], ' ') else null;
        const kind: Picker.Kind = if (equal(name, "/provider") or equal(name, "/providers")) .providers else if (equal(name, "/effort")) .effort else if (model_end != null) .model_effort else if (model_group_end != null) .models else if (is_model) .model_providers else return null;
        const prefix_end = if (model_group_end) |end|
            command_end + 2 + end + (if (model_end) |finish| finish + 1 else @as(usize, 0))
        else
            command_end + 1;
        const query = input[prefix_end..];
        var view: Picker = .{ .kind = kind, .prefix = input[0..prefix_end] };
        const thread = field(projection, "thread");
        const current = field(thread, "modelSelection");
        const project_id = if (thread == .null) string(field(self.workspaceProject(cwd), "id")) else string(field(thread, "projectId"));
        const catalog: t3.Catalog = .{ .config = config.value, .project_id = project_id, .cwd = cwd };
        for (catalog.providers()) |entry| {
            const provider = catalog.provider(entry) orelse continue;
            if (!provider.available) continue;
            switch (kind) {
                .threads, .commands, .follow_up, .error_notices, .usage_widget, .modes, .approval, .question => unreachable,
                .providers, .model_providers => view.add(provider.id, provider.label, query),
                .models => {
                    if (!equal(provider.id, argument[0..model_group_end.?])) continue;
                    for (provider.models) |details| {
                        const model = provider.model(details) orelse continue;
                        view.add(model.id, model.label, query);
                    }
                },
                .model_effort => {
                    const group_end = model_group_end.?;
                    if (!equal(provider.id, argument[0..group_end])) continue;
                    const model_id = argument[group_end + 1 ..][0..model_end.?];
                    for (provider.models) |details| {
                        const model = provider.model(details) orelse continue;
                        if (!equal(model.id, model_id)) continue;
                        addThinkingChoices(&view, model.reasoning() orelse continue, query);
                    }
                },
                .effort => {
                    if (!equal(provider.id, string(field(current, "instanceId")))) continue;
                    for (provider.models) |details| {
                        const model = provider.model(details) orelse continue;
                        if (!equal(model.id, string(field(current, "model")))) continue;
                        addThinkingChoices(&view, model.reasoning() orelse continue, query);
                    }
                },
            }
        }
        if (view.count == 0) return null;
        view.index = self.picker_index % view.count;
        return view;
    }

    pub fn movePicker(self: *State, app: anytype, delta: i32) bool {
        const view = self.picker(app.input_runtime.edit_state.input.items, app.workspace_root, appSkills(app)) orelse return false;
        self.picker_index = @intCast(@mod(@as(i64, @intCast(view.index)) + delta, @as(i64, @intCast(view.count))));
        self.picker_window_start = list_window.updateEdgeStart(view.window_start, view.count, self.picker_index, list_window.default_max_picker_rows);
        app.shell.render_requests.request(.footer);
        return true;
    }

    fn hasArguments(command: []const u8) bool {
        return equal(command, "/threads") or equal(command, "/provider") or
            equal(command, "/providers") or equal(command, "/model") or equal(command, "/new") or equal(command, "/effort") or equal(command, "/followup") or equal(command, "/errors") or equal(command, "/widget") or
            equal(command, "/mode") or equal(command, "/rename");
    }

    fn expandCommand(self: *State, app: anytype, command: []const u8) !void {
        // A command without arguments counts once it runs, not here.
        if (hasArguments(command)) self.recordCommand(app.alloc, command);
        const suffix: []const u8 = if (hasArguments(command)) " " else "";
        const replacement = try app.alloc.print("{s}{s}", .{ command, suffix });
        defer app.alloc.free(replacement);
        clearComposer(app);
        try app.input_runtime.insertionState().insertSlice(app.alloc, replacement, .clear);
        self.picker_index = 0;
        if (equal(command, "/threads") and self.threads == null and self.discovery == null) {
            self.discovery_started = false;
        }
    }

    /// Replaces the composer with a chip for skill `name`, which goes out as
    /// `/name` when sent.
    fn chooseSkill(self: *State, app: anytype, name: []const u8) !void {
        const skill = for (appSkills(app)) |skill| {
            if (equal(skill.name, name)) break skill;
        } else return;
        clearComposer(app);
        try app.input_runtime.skillBindingState().bindSkillToken(app.alloc, 0, 0, skill.name, skill.path, null);
        self.picker_index = 0;
        app.shell.render_requests.request(.footer);
    }

    pub fn openPicker(self: *State, app: anytype) !bool {
        if (!self.active()) return false;
        const text = app.input_runtime.edit_state.input.items;
        if (hasArguments(text)) {
            try self.expandCommand(app, text);
            return true;
        }
        const view = self.picker(text, app.workspace_root, appSkills(app)) orelse return false;
        if (view.kind != .commands) return false;
        if (view.isSkill(view.index)) {
            try self.chooseSkill(app, view.ids[view.index]);
            return true;
        }
        try self.expandCommand(app, view.ids[view.index]);
        return true;
    }

    pub fn stopActive(self: *State, app: anytype) !bool {
        if (!self.active()) return false;
        if (!self.stream().active) return false;
        if (self.stop_after_ack or self.stop_job != null) return true;
        if (self.config.?.thread_id.len == 0 or (self.job != null and !self.remote_stream.active)) {
            // A stop sent before the initial dispatch is accepted could miss the run.
            self.stop_after_ack = true;
        } else {
            try self.startAction(app.alloc, .stop);
        }
        app.playCancelSound();
        app.shell.render_requests.request(.footer);
        return true;
    }

    /// True when the attached thread owns Enter.
    pub fn submit(self: *State, app: anytype) !bool {
        if (!self.active()) return false;
        const draft = app.input_runtime.edit_state.input.items;
        // Collapsed paste placeholders expand back to the text the user pasted.
        const expanded = try pasted_blocks.expand(app.alloc, draft, app.input_runtime.entities.pasted_blocks.items);
        defer if (expanded.owned) app.alloc.free(expanded.text);
        // A skill chip leading the draft goes out as the provider's `/name`.
        const chip_text = try leadingSkillAsSlash(app, draft, expanded.text);
        defer if (chip_text) |owned| app.alloc.free(owned);
        const text = chip_text orelse expanded.text;
        const images = try composerImages(app.alloc, app.t3PendingImages());
        defer app.alloc.free(images);
        const trimmed = std.mem.trim(u8, text, " \t\r\n");
        if (equal(trimmed, "/quit")) {
            if (!self.requestExit(app)) return false;
            clearComposer(app);
            return true;
        }
        if (equal(trimmed, "/help")) return false;
        const command_end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        if (equal(trimmed[0..command_end], "/sound")) return false;
        if (self.config.?.watch) {
            if (trimmed.len != 0) try notice(app, "This pane only shows a subagent's work and closes when it finishes. Write to the agent in the thread's pane.", false);
            return true;
        }
        if (equal(trimmed, "/threads") and self.config.?.thread_id.len != 0) {
            // The list attaches a thread to a fresh composer only.
            try notice(app, "Use /new or /settle for a fresh composer, then /threads to pick a thread.", false);
            return true;
        }
        if (equal(trimmed, "/new") and self.rex.available()) {
            // In Rex every thread gets its own tab.
            if (self.rex.send(.{ .open_tab = "" })) {
                clearComposer(app);
            } else {
                try notice(app, "Rex did not take the new tab. Try /new again.", true);
            }
            return true;
        }
        if (self.pendingRequest()) |request| {
            if (trimmed.len == 0) {
                const view = self.picker(text, app.workspace_root, appSkills(app)) orelse return true;
                try self.respond(app, request, view.ids[view.index], view.labels[view.index]);
                return true;
            }
            if (request.kind == .user_input and trimmed[0] != '/' and images.len == 0) {
                try self.respond(app, request, "", trimmed);
                clearComposer(app);
                return true;
            }
        }
        if (trimmed.len == 0) return true;
        if (equal(trimmed, "/stop")) {
            if (!try self.stopActive(app)) try notice(app, "No active T3 turn.", false);
            clearComposer(app);
            return true;
        }
        // Local to Tx, so it works while T3 runs a turn.
        if (equal(trimmed, "/usage")) {
            try self.requestUsage(app);
            clearComposer(app);
            return true;
        }
        if (equal(trimmed, "/clear")) {
            try self.clearScreen(app);
            clearComposer(app);
            return true;
        }
        // Local to Tx: leaf opens beside it, whatever T3 is doing.
        if (leaf.parse(trimmed)) |parsed| {
            app.recordT3SentText(trimmed);
            try self.openLeaf(app, trimmed[0..command_end], parsed);
            clearComposer(app);
            return true;
        }
        if (self.settlement_pending) {
            try notice(app, "Waiting to settle the T3 thread. Your draft is still in the composer.", false);
            return true;
        }
        const busy = self.stream().active or if (self.job) |job|
            job.action == .send or (job.action == .create and job.action.create.prompt != null)
        else
            false;
        // `/name …` naming a skill is a message for the provider. A bare
        // `/name` still goes through the picker, which turns it into a chip.
        const runs_skill = chip_text != null or (invokedSkill(appSkills(app), trimmed) != null and
            std.mem.indexOfAny(u8, text, " \t\r\n") != null);
        const slash_command = trimmed[0] == '/' and !runs_skill;
        if (self.stop_job != null or (self.job != null and (slash_command or !busy))) {
            try notice(app, "Waiting for T3 to acknowledge the previous command.", true);
            return true;
        }
        if (slash_command) {
            if (std.mem.indexOfAny(u8, text, " \t") == null and hasArguments(trimmed)) {
                try self.expandCommand(app, trimmed);
                return true;
            }
            if (self.picker(text, app.workspace_root, appSkills(app))) |view| {
                if (view.kind == .commands and view.isSkill(view.index)) {
                    try self.chooseSkill(app, view.ids[view.index]);
                    return true;
                } else if (view.kind == .commands) {
                    const command = view.ids[view.index];
                    if (hasArguments(command) or !equal(command, trimmed)) {
                        try self.expandCommand(app, command);
                        return true;
                    }
                    self.recordCommand(app.alloc, command);
                } else if (view.kind == .threads) {
                    try self.attach(app.alloc, view.ids[view.index]);
                    clearComposer(app);
                    return true;
                }
                const choice = try app.alloc.print("{s}{s}{s}", .{
                    view.prefix, view.ids[view.index], if (view.kind == .model_providers) " " else "",
                });
                defer app.alloc.free(choice);
                self.picker_index = 0;
                if (view.kind == .model_providers) {
                    clearComposer(app);
                    try app.input_runtime.insertionState().insertSlice(app.alloc, choice, .clear);
                } else {
                    app.recordT3SentText(choice);
                    try self.submitSlash(app, choice);
                }
                return true;
            }
            app.recordT3SentText(trimmed);
            try self.submitSlash(app, trimmed);
            return true;
        }
        if (busy and !self.thread_settled) {
            if (images.len != 0) {
                try notice(app, "Images can only go with a new turn. Send them once T3 finishes, or /stop first. Your draft is still in the composer.", false);
                return true;
            }
            try self.enqueueFollowUp(app, text);
            return true;
        }
        if (self.projection == null) {
            if (self.config.?.thread_id.len != 0) {
                try notice(app, "Loading the T3 thread. Your draft is still in the composer.", false);
                return true;
            }
            const selected = self.defaultModel(app.workspace_root) orelse {
                const message = if (self.discovery != null or !self.discovery_started)
                    "Connecting to T3. Your draft is still in the composer."
                else
                    "No T3 model is available for this workspace. Your draft is still in the composer.";
                try notice(app, message, false);
                return true;
            };
            try self.createThread(app, selected, text, images);
            try self.presentSubmittedPrompt(app, self.job.?.prompt_id, text, images);
            return true;
        }
        if (self.thread_settled) {
            // Sending reopens the thread: unsettle first, then send the
            // composer once T3 confirms (see `send_after_unsettle`).
            if (self.job != null) {
                try notice(app, "Waiting for T3 to acknowledge the previous command.", true);
                return true;
            }
            self.send_after_unsettle = true;
            try self.startAction(app.alloc, .unsettle);
            app.shell.render_requests.request(.footer);
            return true;
        }
        try self.startAction(app.alloc, .{ .send = .{
            .text = text,
            .mode = .start,
            .first_message = self.projection.?.messages.len == 0,
            .images = images,
        } });
        try self.presentSubmittedPrompt(app, self.job.?.message_id, text, images);
        return true;
    }

    /// Answers the pending request with a picked choice, or with typed text
    /// when `choice` is empty. A multi-question request is sent once every
    /// question has an answer.
    fn respond(self: *State, app: anytype, request: t3.requests.Pending, choice: []const u8, label: []const u8) !void {
        if (self.job != null or self.stop_job != null) {
            try notice(app, "Waiting for T3 to acknowledge the previous command.", true);
            return;
        }
        self.picker_index = 0;
        switch (request.kind) {
            .approval => {
                const decision = std.meta.stringToEnum(t3.ApprovalDecision, choice) orelse return;
                try self.startAction(app.alloc, .{ .approve = .{ .request_id = request.id, .decision = decision } });
                try notice(app, label, false);
            },
            .user_input => {
                const questions = request.questions();
                const next = self.answeredSoFar(request.id);
                if (next >= questions.len) return;
                if (next == 0) {
                    self.answers.clearRetainingCapacity();
                    self.answers_request.clearRetainingCapacity();
                    try self.answers_request.appendSlice(app.alloc, request.id);
                }
                const member = try std.fmt.allocPrint(app.alloc, "{s}{f}:{f}", .{
                    if (next == 0) "" else ",",
                    std.json.fmt(string(field(questions[next], "id")), .{}),
                    std.json.fmt(label, .{}),
                });
                defer app.alloc.free(member);
                try self.answers.appendSlice(app.alloc, member);
                self.answered = next + 1;
                const asked = string(field(questions[next], "question"));
                const shown = try std.fmt.allocPrint(app.alloc, "{s} → {s}", .{ if (asked.len != 0) asked else "Answer", label });
                defer app.alloc.free(shown);
                try notice(app, shown, false);
                if (self.answered < questions.len) {
                    app.shell.render_requests.request(.footer);
                    return;
                }
                const answers_json = try std.fmt.allocPrint(app.alloc, "{{{s}}}", .{self.answers.items});
                defer app.alloc.free(answers_json);
                self.answers.clearRetainingCapacity();
                self.answered = 0;
                self.answers_request.clearRetainingCapacity();
                try self.startAction(app.alloc, .{ .answer = .{ .request_id = request.id, .answers_json = answers_json } });
            },
        }
        app.playInteractionSound();
        app.shell.render_requests.request(.footer);
    }

    /// The /errors choice, read from the profile the first time it's needed.
    fn errorNotices(self: *State) ErrorNotices {
        if (self.error_notices) |choice| return choice;
        // An unreadable choice shows errors, so nothing is hidden by mistake.
        var buffer: [3 * std.Io.Dir.max_path_bytes]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const choice = t3.preference.loadErrorNotices(fixed.allocator()) catch .on;
        self.error_notices = choice;
        return choice;
    }

    /// The command counts, read from the profile the first time they're needed.
    fn commandUsage(self: *State) CommandUsage {
        if (self.command_usage) |usage| return usage;
        var usage: CommandUsage = @splat(0);
        var buffer: [3 * std.Io.Dir.max_path_bytes + 4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        // Unreadable counts keep the default order; nothing else depends on them.
        t3.preference.loadCommandUsage(fixed.allocator(), &commands, &usage) catch |err| {
            debug_trace.logf("t3", "command usage unreadable err={s}", .{@errorName(err)});
            usage = @splat(0);
        };
        self.command_usage = usage;
        return usage;
    }

    /// Counts a run of `command`, one of `commands`, so the picker lists
    /// the most used first. Skills are not counted.
    fn recordCommand(self: *State, alloc: Allocator, command: []const u8) void {
        const position = for (commands, 0..) |known, index| {
            if (equal(known, command)) break index;
        } else return;
        var usage = self.commandUsage();
        usage[position] +|= 1;
        self.command_usage = usage;
        t3.preference.saveCommandUsage(alloc, &commands, &usage) catch |err| {
            debug_trace.logf("t3", "command usage not saved err={s}", .{@errorName(err)});
        };
    }

    /// The /widget choice, read from the profile the first time it's needed.
    fn usageWidget(self: *State) UsageWidget {
        if (self.usage_widget) |choice| return choice;
        // An unreadable choice hides the meter, the default.
        var buffer: [3 * std.Io.Dir.max_path_bytes]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const choice = t3.preference.loadUsageWidget(fixed.allocator()) catch .off;
        self.usage_widget = choice;
        return choice;
    }

    /// The catalog entry for provider `instance_id`, if loaded.
    fn providerEntry(self: *const State, instance_id: []const u8) ?Value {
        const snapshot = self.catalog orelse return null;
        for (array(field(snapshot.value, "providers"))) |entry| {
            if (equal(string(field(entry, "instanceId")), instance_id)) return entry;
        }
        return null;
    }

    /// The footer's meters for `instance_id`: none while /widget is off or
    /// T3 reports no limits for it.
    fn usageMeter(self: *const State, instance_id: []const u8) t3.usage_limits.Windows {
        if ((self.usage_widget orelse .off) == .off) return .{};
        const entry = self.providerEntry(instance_id) orelse return .{};
        const parsed = t3.usage_limits.parse(entry) orelse return .{};
        return switch (parsed.limits) {
            .windows => |windows| windows,
            .unavailable => .{},
        };
    }

    /// The provider of the thread's model, or of the model a fresh composer
    /// would use.
    fn selectedInstance(self: *const State, cwd: []const u8) ?[]const u8 {
        if (self.config.?.thread_id.len != 0) {
            const thread = field(if (self.projection) |snapshot| snapshot.value else .null, "thread");
            const instance = string(field(field(thread, "modelSelection"), "instanceId"));
            return if (instance.len != 0) instance else null;
        }
        return if (self.defaultModel(cwd)) |model| model.instanceId else null;
    }

    fn startUsagePoll(self: *State, alloc: Allocator, repeat: bool) !void {
        self.usage_poll = try io_mod.getIo().concurrent(pollUsage, .{ self, alloc, io_mod.getIo(), self.config.?, repeat });
        self.usage_poll_repeats = repeat;
    }

    /// `/usage`: has T3 check the limits again, shows a spinner panel
    /// meanwhile, then draws the limits in its place.
    fn requestUsage(self: *State, app: anytype) !void {
        self.usage_report_pending = true;
        // A refresh redraws the panel at the tail; a new /usage starts one.
        if (self.usage_panel != .refreshing) self.usage_panel = .none;
        try self.startUsageSpinner(app);
        if (self.usage_check == null) {
            self.usage_check = try io_mod.getIo().concurrent(pollUsage, .{ self, app.alloc, io_mod.getIo(), self.config.?, false });
        }
    }

    /// `r` with nothing typed: checks again while the `/usage` panel is
    /// still the last thing in the transcript.
    pub fn refreshUsagePanel(self: *State, app: anytype) !bool {
        if (!self.active() or self.usage_panel != .shown) return false;
        if (!self.panelAtTail(app)) {
            self.usage_panel = .none;
            return false;
        }
        self.usage_panel = .refreshing;
        try self.requestUsage(app);
        return true;
    }

    fn panelAtTail(self: *const State, app: anytype) bool {
        const entry = self.usage_panel_entry orelse return false;
        return app.shell.replaceableEntryId() == entry;
    }

    const spinner_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };
    const spinner_frame_ms = 80;

    fn startUsageSpinner(self: *State, app: anytype) !void {
        self.usage_spinner_shown = std.math.maxInt(usize);
        try self.turnUsageSpinner(app);
        if (self.usage_spinner != null) return;
        self.usage_spinning.store(true, .release);
        self.usage_spinner = try io_mod.getIo().concurrent(tickUsageSpinner, .{ &self.usage_spinning, io_mod.getIo() });
    }

    fn stopUsageSpinner(self: *State) void {
        self.usage_spinning.store(false, .release);
        if (self.usage_spinner) |*future| future.cancel(io_mod.getIo());
        self.usage_spinner = null;
    }

    /// Draws the spinner's current frame into the panel at the tail.
    fn turnUsageSpinner(self: *State, app: anytype) !void {
        if (!self.usage_report_pending) return;
        const now: u64 = @intCast(@max(io_mod.milliTimestamp(), 0));
        const frame = (now / spinner_frame_ms) % spinner_frames.len;
        if (frame == self.usage_spinner_shown) return;
        self.usage_spinner_shown = frame;
        const text = try app.alloc.print("{s}{s} Checking usage with T3…{s}\n\n", .{ ui_render.skillStyle(), spinner_frames[frame], ui_render.reset_style });
        defer app.alloc.free(text);
        try self.drawUsagePanel(app, text);
    }

    /// Redraws the panel in place while it is the transcript's tail, and
    /// appends a new one otherwise.
    fn drawUsagePanel(self: *State, app: anytype, text: []const u8) !void {
        if (self.usage_panel != .none and self.panelAtTail(app) and
            try app.replaceTrailingTranscriptLine(text)) return;
        self.usage_panel_entry = try app.appendReplaceableTranscriptLine(text);
        if (self.usage_panel == .none) self.usage_panel = .refreshing;
    }

    /// `/clear`: wipes the screen and draws the thread again from T3, so
    /// what Tx printed on its own, such as `/usage` panels, goes and the
    /// conversation stays.
    fn clearScreen(self: *State, app: anytype) !void {
        // A reply still streaming would be drawn twice.
        if (self.stream().active) {
            try notice(app, "Use /clear once the turn ends.", false);
            return;
        }
        freeIds(app.alloc, &self.displayed);
        freeIds(app.alloc, &self.summarized);
        freeIds(app.alloc, &self.tools);
        self.live_reply.clearRetainingCapacity();
        try app.clearT3Transcript();
        if (self.projection) |snapshot| try self.renderMessages(app, snapshot, .null);
    }

    fn openLeaf(self: *State, app: anytype, command: []const u8, parsed: leaf.Parsed) !void {
        const view = switch (parsed) {
            .usage => |usage| return notice(app, usage, true),
            .view => |view| view,
        };
        self.recordCommand(app.alloc, command);
        var buf: [leaf.max_argv][]const u8 = undefined;
        if (self.rex.send(.{ .open_beside = leaf.argv(view, &buf) })) {
            if (view.opensChecks()) try notice(app, "Opening this branch's pull request in leaf. Press 5 there for Checks.", false);
            return;
        }
        var text: std.Io.Writer.Allocating = .init(app.alloc);
        defer text.deinit();
        try text.writer.writeAll("Run `");
        try leaf.writeCommand(view, &text.writer);
        try text.writer.writeAll(if (view.opensChecks()) "` in another terminal, then press 5 for Checks." else "` in another terminal.");
        try notice(app, text.written(), false);
    }

    fn writeUsage(self: *State, app: anytype) !void {
        const instance = self.selectedInstance(app.workspace_root) orelse {
            try self.dropUsagePanel(app);
            try notice(app, "Pick a model with /model to see its provider's usage.", false);
            return;
        };
        const entry = self.providerEntry(instance) orelse {
            try self.dropUsagePanel(app);
            try notice(app, "T3 didn't list the selected provider. Try /usage again.", false);
            return;
        };
        const name = string(field(entry, "displayName"));
        const text = try ui_render.formatUsagePanel(
            app.alloc,
            if (name.len != 0) name else instance,
            string(field(field(entry, "auth"), "label")),
            t3.usage_limits.parse(entry),
            io_mod.milliTimestamp(),
        );
        defer app.alloc.free(text);
        const body = std.mem.trimEnd(u8, text, "\n");
        const panel = try app.alloc.print("{s}\n{s}  r to refresh{s}\n\n", .{ body, ui_render.dim_style, ui_render.reset_style });
        defer app.alloc.free(panel);
        try self.drawUsagePanel(app, panel);
        self.usage_panel = .shown;
    }

    /// Clears the spinner panel when no limits come to fill it.
    fn dropUsagePanel(self: *State, app: anytype) !void {
        if (self.usage_panel != .none and self.panelAtTail(app)) {
            const text = try app.alloc.print("{s}  usage unavailable{s}\n\n", .{ ui_render.dim_style, ui_render.reset_style });
            defer app.alloc.free(text);
            _ = try app.replaceTrailingTranscriptLine(text);
        }
        self.usage_panel = .none;
    }

    /// Whether to draw a T3 `error` item or `system_notice`. With /errors off
    /// only `info` notices show; T3 treats a notice with no level as a warning.
    fn showsServerNotice(self: *State, kind: []const u8, item: Value) bool {
        const info = equal(kind, "system_notice") and equal(string(field(item, "level")), "info");
        return info or self.errorNotices() == .on;
    }

    fn followUpMode(self: *const State) FollowUp {
        if (self.follow_up) |mode| return mode;
        const config = if (self.catalog) |catalog| catalog.value else .null;
        return FollowUp.parseName(string(field(field(config, "settings"), "followUpBehavior"))) orelse .steer;
    }

    fn enqueueFollowUp(self: *State, app: anytype, text: []const u8) !void {
        if (self.outgoing_follow_ups.items.len == max_follow_ups) {
            try notice(app, "Too many follow-ups are awaiting T3. Your draft is still in the composer.", true);
            return;
        }
        try self.outgoing_follow_ups.ensureUnusedCapacity(app.alloc, 1);
        self.outgoing_follow_ups.appendAssumeCapacity(.{
            .text = try app.alloc.dupe(u8, text),
            .mode = self.followUpMode(),
        });
        app.recordT3SentText(text);
        clearComposer(app);
        app.playInteractionSound();
    }

    fn advanceFollowUps(self: *State, app: anytype) !void {
        if (self.job != null or self.stop_job != null or self.config.?.thread_id.len == 0 or self.thread_settled) return;
        for (self.outgoing_follow_ups.items) |*follow_up| {
            if (follow_up.message_id != null) continue;
            try self.startAction(app.alloc, .{ .send = .{
                .text = follow_up.text,
                .mode = if (follow_up.mode == .queue) .queue else .steer,
                .follow_up = true,
            } });
            follow_up.message_id = self.job.?.message_id;
            return;
        }
    }

    fn messageObserved(self: *const State, id: []const u8) bool {
        const projection = self.projection orelse return false;
        for (projection.messages) |view| {
            if (equal(string(field(view.value, "id")), id)) return true;
        }
        return false;
    }

    fn removeFollowUp(self: *State, alloc: Allocator, id: []const u8) void {
        for (self.outgoing_follow_ups.items, 0..) |follow_up, index| {
            const sent = follow_up.message_id orelse continue;
            if (!equal(&sent, id)) continue;
            alloc.free(self.outgoing_follow_ups.orderedRemove(index).text);
            return;
        }
    }

    pub fn followUpPreviews(self: *const State, alloc: Allocator) ![][]u8 {
        var rows: std.ArrayList([]u8) = .empty;
        errdefer {
            for (rows.items) |row| alloc.free(row);
            rows.deinit(alloc);
        }
        var count: usize = 0;
        if (self.projection) |projection| {
            for (projection.messages) |view| {
                const mode: FollowUp = switch (view.visibility) {
                    .queued => .queue,
                    .steering => .steer,
                    else => continue,
                };
                count += 1;
                if (rows.items.len < max_follow_up_previews) {
                    try appendFollowUpPreview(alloc, &rows, mode, string(field(view.value, "text")));
                }
            }
        }
        for (self.outgoing_follow_ups.items) |follow_up| {
            count += 1;
            if (rows.items.len < max_follow_up_previews) {
                try appendFollowUpPreview(alloc, &rows, follow_up.mode, follow_up.text);
            }
        }
        if (count > rows.items.len) {
            try rows.ensureUnusedCapacity(alloc, 1);
            rows.appendAssumeCapacity(try alloc.print("+{d} more follow-ups", .{count - rows.items.len}));
        }
        return rows.toOwnedSlice(alloc);
    }

    fn presentSubmittedPrompt(self: *State, app: anytype, id: [32]u8, text: []const u8, images: []const ImageRef) !void {
        self.pending_prompt = .{
            .id = id,
            .stream = .{
                .active = true,
                .turn_started_ms = io_mod.milliTimestamp(),
                .token_progress = .{ .input_tokens = token_estimate.textTokens(text), .input_exact = false },
            },
        };
        // The action owns the submitted text and images after the composer is cleared.
        var shown: std.Io.Writer.Allocating = .init(app.alloc);
        defer shown.deinit();
        try shown.writer.writeAll(text);
        // An image the terminal can show draws as a thumbnail; any other
        // is named under the text.
        var previews: std.ArrayList(types.ImageAttachment) = .empty;
        defer {
            for (previews.items) |image| types.freeImageAttachment(app.alloc, image);
            previews.deinit(app.alloc);
        }
        for (images) |image| {
            const attachment = try ownedImageAttachment(app.alloc, image);
            if (!image_preview.shows(attachment)) {
                types.freeImageAttachment(app.alloc, attachment);
                try shown.writer.print("\n[Image: {s}]", .{std.fs.path.basename(image.path)});
                continue;
            }
            previews.append(app.alloc, attachment) catch |err| {
                types.freeImageAttachment(app.alloc, attachment);
                return err;
            };
        }
        try self.writeMessage(app, &id, "user", shown.written(), previews.items);
        app.recordT3SentText(text);
        clearComposer(app);
        app.clearT3ComposerAttachments();
        app.playInteractionSound();
    }

    fn submitSlash(self: *State, app: anytype, text: []const u8) !void {
        if (equal(text, "/threads") and self.config.?.thread_id.len == 0) {
            if (self.discovery == null) {
                if (self.threads) |*snapshot| snapshot.deinit();
                self.threads = null;
                self.discovery_started = false;
            }
            return;
        }
        const split = std.mem.indexOfAny(u8, text, " \t") orelse text.len;
        const name = text[0..split];
        const argument = std.mem.trim(u8, text[split..], " \t");
        if (equal(name, "/followup")) {
            const mode = FollowUp.parseName(argument) orelse {
                try notice(app, "Use /followup queue or /followup steer.", false);
                return;
            };
            try self.startAction(app.alloc, .{ .follow_up_preference = mode });
            clearComposer(app);
            return;
        }
        if (equal(name, "/errors")) {
            const choice = ErrorNotices.parseName(argument) orelse {
                try notice(app, "Use /errors on or /errors off.", false);
                return;
            };
            self.error_notices = choice;
            t3.preference.saveErrorNotices(app.alloc, choice) catch |err| {
                try report(app, "Couldn't save the /errors choice (it applies until Tx exits)", err);
            };
            try notice(app, if (choice == .on) "T3 errors and warnings show in the transcript." else "T3 errors and warnings are hidden. Use /errors on to show them.", false);
            clearComposer(app);
            return;
        }
        if (equal(name, "/widget")) {
            const choice = UsageWidget.parseName(argument) orelse {
                try notice(app, "Use /widget on or /widget off.", false);
                return;
            };
            self.usage_widget = choice;
            t3.preference.saveUsageWidget(app.alloc, choice) catch |err| {
                try report(app, "Couldn't save the /widget choice (it applies until Tx exits)", err);
            };
            if (choice == .off) try notice(app, "Usage meters are hidden. Use /widget on to show them.", false);
            app.shell.render_requests.request(.footer);
            clearComposer(app);
            return;
        }
        if (equal(name, "/fast")) {
            try self.toggleFast(app);
            clearComposer(app);
            return;
        }
        if (equal(name, "/settle") or equal(name, "/unsettle")) {
            if (argument.len != 0) {
                try notice(app, "Use /settle or /unsettle with no arguments.", true);
                return;
            }
            if (self.config.?.thread_id.len == 0) {
                try notice(app, "Open a T3 thread before changing its settled state.", false);
                clearComposer(app);
                return;
            }
            if (equal(name, "/settle")) {
                self.settlement_pending = true;
                try self.advanceSettlement(app);
            } else if (self.thread_settled) {
                try self.startAction(app.alloc, .unsettle);
            } else {
                try notice(app, if (self.projection == null) "Loading the T3 thread." else "This thread is already active.", false);
            }
            clearComposer(app);
            return;
        }
        if (equal(name, "/mode")) {
            const mode = t3.RuntimeMode.parse(argument) orelse {
                try notice(app, "Use /mode approval-required, auto-accept-edits, auto, or full-access.", true);
                return;
            };
            self.runtime_mode = mode;
            if (self.config.?.thread_id.len != 0) try self.startAction(app.alloc, .{ .runtime_mode = mode });
            const body = try app.alloc.print("Runtime mode: {s}", .{@tagName(mode)});
            defer app.alloc.free(body);
            try notice(app, body, false);
            clearComposer(app);
            return;
        }
        if (equal(name, "/plan") or equal(name, "/rename") or equal(name, "/archive") or equal(name, "/agents")) {
            if (self.config.?.thread_id.len == 0 or self.projection == null) {
                try notice(app, "Open a T3 thread first.", false);
                clearComposer(app);
                return;
            }
            const thread = field(self.projection.?.value, "thread");
            if (equal(name, "/plan")) {
                const planning = equal(string(field(thread, "interactionMode")), "plan");
                const next: t3.InteractionMode = if (argument.len != 0) t3.InteractionMode.parse(argument) orelse {
                    try notice(app, "Use /plan, /plan plan, or /plan default.", true);
                    return;
                } else if (planning) .default else .plan;
                try self.startAction(app.alloc, .{ .interaction_mode = next });
                try notice(app, if (next == .plan) "Plan mode on: the agent proposes a plan before editing." else "Plan mode off.", false);
            } else if (equal(name, "/rename")) {
                if (argument.len == 0) {
                    try notice(app, "Use /rename <title>.", true);
                    return;
                }
                try self.startAction(app.alloc, .{ .rename = argument });
            } else if (equal(name, "/archive")) {
                try self.startAction(app.alloc, .archive);
                try notice(app, "Archived this thread. Use /new to start another.", false);
            } else {
                var out: std.Io.Writer.Allocating = .init(app.alloc);
                defer out.deinit();
                for (array(field(self.projection.?.value, "subagents"))) |entry| {
                    try out.writer.print("{s}{f} · {f}", .{
                        if (out.written().len == 0) "" else "\n",
                        text_utils.terminalSafe(string(field(entry, "status"))),
                        text_utils.terminalSafe(firstText(entry, &.{ "title", "prompt" })),
                    });
                }
                try notice(app, if (out.written().len == 0) "No subagents in this thread." else out.written(), false);
            }
            clearComposer(app);
            return;
        }
        if (!equal(name, "/provider") and !equal(name, "/providers") and !equal(name, "/model") and !equal(name, "/new") and !equal(name, "/effort")) {
            try notice(app, "That command is unavailable in T3 mode. Type / to see available commands.", true);
            return;
        }
        const config = self.catalog orelse {
            try notice(app, "Loading providers from T3.", false);
            return;
        };
        const thread = field(if (self.projection) |snapshot| snapshot.value else .null, "thread");
        const selection = field(thread, "modelSelection");
        const current_instance = string(field(selection, "instanceId"));
        const current_model = string(field(selection, "model"));
        const project_id = if (thread == .null) string(field(self.workspaceProject(app.workspace_root), "id")) else string(field(thread, "projectId"));
        const catalog: t3.Catalog = .{ .config = config.value, .project_id = project_id, .cwd = app.workspace_root };
        var output: std.Io.Writer.Allocating = .init(app.alloc);
        defer output.deinit();
        const out = &output.writer;
        const providers_only = equal(name, "/provider") or equal(name, "/providers");
        const effort_only = equal(name, "/effort");

        for (catalog.providers()) |entry| {
            const provider = catalog.provider(entry) orelse continue;
            if (effort_only and !equal(provider.id, current_instance)) continue;
            if (!effort_only and argument.len == 0) {
                if (output.written().len != 0) try out.writeByte('\n');
                try out.print("{f} ({f}){s}", .{
                    text_utils.terminalSafe(provider.label), text_utils.terminalSafe(provider.id),
                    if (provider.available) "" else " · unavailable",
                });
            }
            for (provider.models) |model_details| {
                const model = provider.model(model_details) orelse continue;
                if (providers_only and equal(provider.id, argument) and provider.available) {
                    const next = try app.alloc.print("/model {s} ", .{provider.id});
                    defer app.alloc.free(next);
                    clearComposer(app);
                    try app.input_runtime.insertionState().insertSlice(app.alloc, next, .clear);
                    return;
                }
                if (providers_only) continue;
                if (effort_only) {
                    if (!equal(model.id, current_model)) continue;
                    const option = model.reasoning() orelse continue;
                    for (array(field(option, "options"))) |choice| {
                        const choice_id = string(field(choice, "id"));
                        if (choice_id.len == 0) continue;
                        if (equal(choice_id, argument) and provider.available) {
                            var options: std.ArrayList(t3.ModelSelection.Option) = .empty;
                            defer options.deinit(app.alloc);
                            const id = string(field(option, "id"));
                            for (array(field(selection, "options"))) |old| {
                                const old_id = string(field(old, "id"));
                                const value = field(old, "value");
                                if (old_id.len != 0 and !equal(old_id, id) and (value == .string or value == .bool))
                                    try options.append(app.alloc, .{ .id = old_id, .value = value });
                            }
                            try options.append(app.alloc, .{ .id = id, .value = .{ .string = choice_id } });
                            try self.startAction(app.alloc, .{ .selection = .{ .instanceId = provider.id, .model = model.id, .options = options.items } });
                            clearComposer(app);
                            return;
                        }
                        if (argument.len == 0) try out.print("{s}{f}", .{ if (output.written().len == 0) "" else "\n", text_utils.terminalSafe(choice_id) });
                    }
                    continue;
                }
                if (argument.len == 0) {
                    try out.print("\n  {f} / {f}", .{ text_utils.terminalSafe(provider.id), text_utils.terminalSafe(model.id) });
                } else {
                    const divider = std.mem.indexOfScalar(u8, argument, ' ') orelse continue;
                    const model_and_effort = std.mem.trimStart(u8, argument[divider..], " ");
                    const model_end = std.mem.indexOfScalar(u8, model_and_effort, ' ') orelse model_and_effort.len;
                    if (equal(provider.id, argument[0..divider]) and equal(model.id, model_and_effort[0..model_end]) and provider.available) {
                        return self.chooseModel(app, name, provider.id, model, std.mem.trim(u8, model_and_effort[model_end..], " "));
                    }
                }
            }
        }

        if (output.written().len == 0) {
            try notice(app, "No matching T3 choice. Use /provider, /model, or /effort to list the server's choices.", true);
            return;
        }
        try out.writeAll(if (providers_only) "\nUse /provider <instance>." else if (effort_only) "\nUse /effort <level>." else "\nUse /model <instance> <model>.");
        try notice(app, output.written(), false);
        clearComposer(app);
    }

    /// Turns the selected model's fast mode on or off: on the thread when
    /// one is open, otherwise for the next thread this composer starts.
    fn toggleFast(self: *State, app: anytype) !void {
        const snapshot = self.catalog orelse {
            try notice(app, "Loading providers from T3.", false);
            return;
        };
        const thread = field(if (self.projection) |projection| projection.value else .null, "thread");
        const attached = self.config.?.thread_id.len != 0;
        if (attached and thread == .null) {
            try notice(app, "Loading the T3 thread.", false);
            return;
        }
        var current: t3.ModelSelection = undefined;
        var options: std.ArrayList(t3.ModelSelection.Option) = .empty;
        defer options.deinit(app.alloc);
        if (attached) {
            const selection = field(thread, "modelSelection");
            current = .{ .instanceId = string(field(selection, "instanceId")), .model = string(field(selection, "model")) };
            for (array(field(selection, "options"))) |old| {
                const id = string(field(old, "id"));
                const value = field(old, "value");
                if (id.len != 0 and (value == .string or value == .bool)) try options.append(app.alloc, .{ .id = id, .value = value });
            }
        } else {
            current = self.defaultModel(app.workspace_root) orelse {
                try notice(app, "No T3 model is available for this workspace.", false);
                return;
            };
            try options.appendSlice(app.alloc, current.options);
        }
        const project_id = if (thread == .null) string(field(self.workspaceProject(app.workspace_root), "id")) else string(field(thread, "projectId"));
        const catalog: t3.Catalog = .{ .config = snapshot.value, .project_id = project_id, .cwd = app.workspace_root };
        const model = findModel(catalog, current.instanceId, current.model);
        const switch_ = (if (model) |details| details.fast() else null) orelse {
            self.showTransientError(app, "{f} has no fast mode", .{text_utils.terminalSafe(if (current.model.len != 0) current.model else "This model")});
            return;
        };
        const next = switch_.toggled(selectedOption(options.items, switch_.option_id));
        for (options.items, 0..) |option, index| {
            if (!equal(option.id, switch_.option_id)) continue;
            _ = options.orderedRemove(index);
            break;
        }
        try options.append(app.alloc, .{ .id = switch_.option_id, .value = next });
        const selection: t3.ModelSelection = .{ .instanceId = current.instanceId, .model = current.model, .options = options.items };
        if (attached) {
            try self.startAction(app.alloc, .{ .selection = selection });
        } else {
            const arena = try app.alloc.create(std.heap.ArenaAllocator);
            errdefer app.alloc.destroy(arena);
            arena.* = .init(app.alloc);
            errdefer arena.deinit();
            const copy = try copySelection(arena.allocator(), selection);
            if (self.preferred) |previous| previous.deinit();
            self.preferred = .{ .value = copy, .arena = arena };
        }
        app.shell.render_requests.request(.footer);
    }

    fn defaultModel(self: *const State, cwd: []const u8) ?t3.ModelSelection {
        const snapshot = self.catalog orelse return null;
        const project = self.workspaceProject(cwd);
        const preferred = field(project, "defaultModelSelection");
        const remembered = if (self.preferred) |saved| saved.value else if (self.threads) |threads| threads.last_model else null;
        const catalog: t3.Catalog = .{ .config = snapshot.value, .project_id = string(field(project, "id")), .cwd = cwd };
        var first: ?t3.ModelSelection = null;
        var project_default: ?t3.ModelSelection = null;
        for (catalog.providers()) |entry| {
            const provider = catalog.provider(entry) orelse continue;
            if (!provider.available) continue;
            for (provider.models) |details| {
                const model = provider.model(details) orelse continue;
                const selection: t3.ModelSelection = .{ .instanceId = provider.id, .model = model.id };
                if (remembered) |saved| {
                    if (equal(provider.id, saved.instanceId) and equal(model.id, saved.model)) return saved;
                }
                if (equal(provider.id, string(field(preferred, "instanceId"))) and equal(model.id, string(field(preferred, "model")))) project_default = selection;
                if (first == null) first = selection;
            }
        }
        return project_default orelse first;
    }

    fn workspaceProject(self: *const State, cwd: []const u8) Value {
        return if (self.threads) |snapshot| projectInWorkspace(snapshot.value, cwd) else .null;
    }

    fn createThread(self: *State, app: anytype, model: t3.ModelSelection, prompt: ?[]const u8, images: []const ImageRef) !void {
        const project = field(if (self.projection) |snapshot| snapshot.value else .null, "thread");
        const active_project = string(field(project, "projectId"));
        const project_id = if (active_project.len != 0) active_project else string(field(self.workspaceProject(app.workspace_root), "id"));
        try self.startAction(app.alloc, .{ .create = .{
            .project_id = project_id,
            .workspace = app.workspace_root,
            .model = model,
            .prompt = prompt,
            .images = images,
            .runtime_mode = self.runtime_mode,
        } });
    }

    fn chooseModel(self: *State, app: anytype, command: []const u8, instance: []const u8, model: t3.Model, effort: []const u8) !void {
        var selection: t3.ModelSelection = .{ .instanceId = instance, .model = model.id };
        var options: [1]t3.ModelSelection.Option = undefined;
        if (model.reasoning()) |descriptor| {
            const choices = array(field(descriptor, "options"));
            if (choices.len != 0 and effort.len == 0) {
                const next = try app.alloc.print("{s} {s} {s} ", .{ command, instance, model.id });
                defer app.alloc.free(next);
                clearComposer(app);
                try app.input_runtime.insertionState().insertSlice(app.alloc, next, .clear);
                return;
            }
            if (effort.len != 0) {
                for (choices) |choice| {
                    if (equal(string(field(choice, "id")), effort)) break;
                } else {
                    try notice(app, "Choose a thinking level offered by this model.", true);
                    return;
                }
                options[0] = .{ .id = string(field(descriptor, "id")), .value = .{ .string = effort } };
                selection.options = &options;
            }
        } else if (effort.len != 0) {
            try notice(app, "This model has no thinking-level choices.", false);
            return;
        }
        if (equal(command, "/new") or self.config.?.thread_id.len == 0) {
            for (self.outgoing_follow_ups.items) |follow_up| {
                if (follow_up.message_id != null) continue;
                try notice(app, "Waiting for T3 to receive your follow-ups.", false);
                return;
            }
            try self.createThread(app, selection, null, &.{});
        } else {
            try self.startAction(app.alloc, .{ .selection = selection });
        }
        clearComposer(app);
    }

    fn renderMessages(self: *State, app: anytype, snapshot: Snapshot, previous: Value) !void {
        const projection = snapshot.value;
        const messages = snapshot.messages;
        const runs = array(field(projection, "runs"));
        const pending = self.pending_prompt;
        if (pending) |prompt| {
            if (self.messageObserved(&prompt.id)) self.pending_prompt = null;
            for (runs) |run| {
                if (!equal(string(field(run, "userMessageId")), &prompt.id)) continue;
                self.pending_prompt = null;
                break;
            }
        }
        for (messages) |view| {
            if (equal(string(field(view.value, "role")), "user")) self.removeFollowUp(app.alloc, string(field(view.value, "id")));
        }
        var partial: []const u8 = "";
        var running_tool: ?types.ToolActivityKind = null;
        var current_run: []const u8 = "";
        for (snapshot.items) |item| {
            const run_id = string(field(item, "runId"));
            if (!equal(run_id, current_run)) {
                if (current_run.len != 0) try self.finishRun(app, projection, current_run);
                current_run = run_id;
            }
            const kind = string(field(item, "type"));
            const id = string(field(item, "id"));
            if (equal(kind, "user_message")) {
                const message_id = string(field(item, "messageId"));
                const visibility = snapshot.visibility.get(message_id) orelse .transcript;
                switch (visibility) {
                    .queued, .steering, .hidden => continue,
                    .transcript, .steered => {},
                }
                const text = try userText(app.alloc, item, visibility == .steered);
                defer app.alloc.free(text);
                try self.writeMessage(app, message_id, "user", text, &.{});
            } else if (equal(kind, "assistant_message")) {
                const text = string(field(item, "text"));
                if (t3.turn.isStreaming(item)) {
                    partial = text;
                    continue;
                }
                // A new reply replaces the live tail before it lands in history.
                if (partial.len != 0) partial = "";
                try self.writeMessage(app, string(field(item, "messageId")), "assistant", text, &.{});
            } else if (try t3.activity.tool(app.alloc, item)) |row| {
                defer app.alloc.free(row.arguments_json);
                try self.applyTool(app, id, run_id, row);
                if (row.state == .running) running_tool = row.kind;
            } else if (equal(kind, "error")) {
                if (self.showsServerNotice(kind, item)) try self.noticeOnce(app, id, firstText(item, &.{ "message", "text", "title" }), true);
            } else if (equal(kind, "system_notice")) {
                if (self.showsServerNotice(kind, item)) try self.noticeOnce(app, id, firstText(item, &.{ "message", "text", "title" }), false);
            } else if (equal(kind, "handoff")) {
                const body = try app.alloc.print("Switched to {s}", .{string(field(item, "toModel"))});
                defer app.alloc.free(body);
                try self.noticeOnce(app, id, body, false);
            } else if (equal(kind, "approval_request") or equal(kind, "user_input_request")) {
                try self.announceRequest(app, projection, item);
            } else if (equal(kind, "compaction") and t3.activity.itemState(item) == .completed) {
                try self.noticeOnce(app, id, "Context compacted", false);
            } else if (equal(kind, "proposed_plan") and t3.activity.itemState(item) != .running) {
                const plan = firstText(item, &.{ "planMarkdown", "markdown", "text", "explanation" });
                if (plan.len != 0) {
                    const body = try app.alloc.print("**Proposed plan**\n\n{s}", .{plan});
                    defer app.alloc.free(body);
                    try self.writeMessage(app, id, "assistant", body, &.{});
                }
            }
        }
        for (array(field(projection, "subagents"))) |entry| {
            const row = try t3.activity.subagent(app.alloc, entry);
            defer app.alloc.free(row.arguments_json);
            try self.applyTool(app, string(field(entry, "id")), string(field(entry, "runId")), row);
            if (row.state == .running) running_tool = .subagent;
        }
        if (current_run.len != 0) try self.finishRun(app, projection, current_run);
        const active_run = t3.turn.activeRun(projection);
        self.remote_stream = if (active_run == .null) .{} else .{
            .active = true,
            .phase = if (running_tool) |tool| (if (tool == .subagent) .waiting_for_subagent else .running) else if (partial.len == 0) .thinking else .generating,
            .last_activity_kind = running_tool,
            .turn_started_ms = t3.turn.startedAt(active_run) orelse if (self.remote_stream.active) self.remote_stream.turn_started_ms else io_mod.milliTimestamp(),
            .token_progress = t3.turn.progress(projection, active_run),
        };
        try self.presentReply(app, partial);
        if (t3.turn.newOutcome(projection, previous, if (pending) |prompt| &prompt.id else "")) |outcome| {
            app.noteT3TurnFinished(outcome);
        }
    }

    /// `images` are a user message's thumbnails; the card keeps its own copy.
    fn writeMessage(self: *State, app: anytype, id: []const u8, role: []const u8, text: []const u8, images: []types.ImageAttachment) !void {
        if (id.len == 0 or text.len == 0 or self.displayed.contains(id) or self.displayed.count() == max_displayed_messages) return;
        try self.displayed.ensureUnusedCapacity(app.alloc, 1);
        const owned = try app.alloc.dupe(u8, id);
        errdefer app.alloc.free(owned);
        const safe = try text_utils.dupeTerminalSafeText(app.alloc, text);
        defer app.alloc.free(safe);
        if (equal(role, "user")) {
            const prior = self.displayed.count() != 0;
            if (invokedSkill(appSkills(app), safe)) |skill| {
                // A prompt that runs a skill says so above its card, and its
                // `/name` draws in the skill purple.
                try app.writeDomainNotice(.{ .topic = "Invoked skill", .body = skill.name, .tone = .skill }, true);
                const tokens = [_]registered_entities.SkillTokenSpan{.{
                    .raw_start = 0,
                    .raw_end = skill.name.len + 1,
                    .name = safe[0 .. skill.name.len + 1],
                    .path = skill.path,
                }};
                try app.writeUserPromptCardWithSpacingAndSkillTokens(.{ .text = safe, .images = images }, prior, &tokens);
            } else {
                try app.writeUserPromptCardWithSpacing(.{ .text = safe, .images = images }, prior);
            }
        } else {
            try app.writeT3AssistantText(safe);
        }
        self.displayed.putAssumeCapacity(owned, {});
    }

    /// Starts or finishes the tool row for a T3 item. Each row starts once
    /// and finishes once, however many snapshots repeat the item.
    fn applyTool(self: *State, app: anytype, id: []const u8, run_id: []const u8, row: t3.activity.Tool) !void {
        if (id.len == 0) return;
        const lifecycle_id: types.ToolLifecycleId = .{ .turn_id = t3.activity.turnId(run_id), .call_id = id };
        const known = self.tools.getPtr(id);
        if (known == null) {
            if (self.tools.count() == max_displayed_messages) return;
            try self.tools.ensureUnusedCapacity(app.alloc, 1);
            const owned = try app.alloc.dupe(u8, id);
            errdefer app.alloc.free(owned);
            try app.applyT3ToolLifecycle(.{ .authoritative_started = .{
                .id = lifecycle_id,
                .reconciles_provisional_call_id = null,
                .tool_name = row.name,
                .activity_kind = row.kind,
                .arguments_json = row.arguments_json,
            } });
            self.tools.putAssumeCapacity(owned, .running);
            var running = row;
            running.state = .running;
            const status = try running.phrase(app.alloc, app.workspace_root);
            defer app.alloc.free(status);
            try app.applyT3ToolLifecycle(.{ .progress = .{ .id = lifecycle_id, .text = status } });
        }
        const state = self.tools.getPtr(id) orelse return;
        if (row.state == .running or state.* != .running) return;
        const summary = try row.phrase(app.alloc, app.workspace_root);
        defer app.alloc.free(summary);
        try app.applyT3ToolLifecycle(.{ .terminal = .{
            .id = lifecycle_id,
            .outcome = .{ .kind = t3.activity.outcome(row.state), .summary = summary },
            .result = row.result,
        } });
        state.* = row.state;
        if (row.kind != .edit or row.state != .completed) return;
        self.saw_edit = true;
        if (self.inlineDiffs() == .on) try self.showDiff(app, id);
    }

    /// `i` with nothing typed, once the thread has edited a file: shows or
    /// hides each edit's diff under its row.
    pub fn toggleDiffs(self: *State, app: anytype) !bool {
        if (!self.active() or !self.saw_edit) return false;
        // Redrawing now would draw the streaming reply twice (see `clearScreen`).
        if (self.stream().active) {
            try notice(app, "Press i once the turn ends.", false);
            return true;
        }
        const choice: InlineDiffs = if (self.inlineDiffs() == .on) .off else .on;
        self.inline_diffs = choice;
        t3.preference.saveInlineDiffs(app.alloc, choice) catch |err| {
            try report(app, "Couldn't save the diff choice (it applies until Tx exits)", err);
        };
        try self.clearScreen(app);
        return true;
    }

    /// The `i` choice, read from the profile the first time it's needed.
    fn inlineDiffs(self: *State) InlineDiffs {
        if (self.inline_diffs) |choice| return choice;
        // An unreadable choice hides diffs, the default.
        var buffer: [3 * std.Io.Dir.max_path_bytes]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const choice = t3.preference.loadInlineDiffs(fixed.allocator()) catch .off;
        self.inline_diffs = choice;
        return choice;
    }

    /// Draws the diff of edit `id` under its row, or asks T3 for it.
    fn showDiff(self: *State, app: anytype, id: []const u8) !void {
        if (self.diffs.get(id)) |diff| return app.writeT3Diff(diff);
        for (self.diffs_wanted.items) |wanted| {
            if (equal(wanted, id)) return;
        }
        if (self.diffs_wanted.items.len == max_displayed_messages) return;
        try self.diffs_wanted.ensureUnusedCapacity(app.alloc, 1);
        self.diffs_wanted.appendAssumeCapacity(try app.alloc.dupe(u8, id));
    }

    /// Keeps the diffs a read brought back, redraws once no turn streams,
    /// and starts the next read.
    fn collectDiffs(self: *State, app: anytype) !void {
        const io = io_mod.getIo();
        if (self.diff_read) |read| {
            if (!read.done.load(.acquire)) return;
            if (self.diff_read_task) |*future| future.await(io);
            self.diff_read_task = null;
            self.diff_read = null;
            defer read.destroy(app.alloc);
            for (read.ids, read.diffs) |*id, *slot| {
                const diff = slot.* orelse continue;
                if (self.diffs.count() == max_displayed_messages) break;
                const entry = try self.diffs.getOrPut(app.alloc, id.*);
                if (entry.found_existing) continue;
                entry.value_ptr.* = diff;
                id.* = &.{};
                slot.* = null;
                self.diffs_stale = true;
            }
            if (read.failure) |err| try report(app, "T3 diffs", err);
        }
        if (self.diffs_stale and self.inlineDiffs() == .on and !self.stream().active) {
            self.diffs_stale = false;
            try self.clearScreen(app);
        }
        if (self.diff_read != null or self.diffs_wanted.items.len == 0) return;
        const read = try DiffRead.create(app.alloc, try self.diffs_wanted.toOwnedSlice(app.alloc));
        errdefer read.destroy(app.alloc);
        self.diff_read_task = try io.concurrent(readDiffs, .{ read, app.alloc, io, self.config.? });
        self.diff_read = read;
    }

    /// Closes a finished run's tool group and writes its summary once.
    fn finishRun(self: *State, app: anytype, projection: Value, run_id: []const u8) !void {
        if (self.summarized.contains(run_id) or self.summarized.count() == max_displayed_messages) return;
        for (array(field(projection, "runs"))) |run| {
            if (!equal(string(field(run, "id")), run_id)) continue;
            const result = t3.turn.outcome(projection, run) orelse return;
            try app.applyT3ToolLifecycle(.{ .turn_finished = .{ .turn_id = t3.activity.turnId(run_id), .outcome = result } });
            if (t3.turn.summary(projection, run)) |summary| {
                try self.writeSummary(app, run_id, summary);
            } else {
                try self.summarized.ensureUnusedCapacity(app.alloc, 1);
                self.summarized.putAssumeCapacity(try app.alloc.dupe(u8, run_id), {});
            }
            return;
        }
    }

    /// Names this Rex tab after the thread and gives each running subagent a
    /// pane that closes when it finishes. Queues work; never waits on Rex.
    fn syncRex(self: *State, alloc: Allocator, projection: Value) !void {
        if (!self.rex.available() or self.config.?.watch) return;
        const title = string(field(field(projection, "thread"), "title"));
        if (title.len != 0 and !equal(title, "New thread") and !equal(title, self.tab_title.items)) {
            if (self.rex.send(.{ .name_tab = title })) {
                self.tab_title.clearRetainingCapacity();
                try self.tab_title.appendSlice(alloc, title);
            }
        }
        for (array(field(projection, "subagents"))) |entry| {
            const id = string(field(entry, "id"));
            const child = string(field(entry, "childThreadId"));
            if (id.len == 0 or child.len == 0) continue;
            const running = t3.activity.itemState(entry) == .running;
            if (self.panes.getPtr(id)) |open| {
                if (open.* and !running) {
                    _ = self.rex.send(.{ .close_pane = id });
                    open.* = false;
                }
                continue;
            }
            if (!running or self.panes.count() == max_displayed_messages) continue;
            try self.panes.ensureUnusedCapacity(alloc, 1);
            if (!self.rex.send(.{ .open_pane = .{ .key = id, .thread_id = child } })) continue;
            self.panes.putAssumeCapacity(try alloc.dupe(u8, id), true);
        }
    }

    /// Shows a request the run is waiting on, once, with how to answer it.
    fn announceRequest(self: *State, app: anytype, projection: Value, item: Value) !void {
        const request_id = string(field(item, "requestId"));
        const request = t3.requests.pending(projection) orelse return;
        if (!equal(request.id, request_id)) return;
        var body: std.Io.Writer.Allocating = .init(app.alloc);
        defer body.deinit();
        switch (request.kind) {
            .approval => {
                try body.writer.print("Approval needed: {s}", .{request.prompt()});
                const reason = request.reason();
                if (reason.len != 0) try body.writer.print("\n{s}", .{reason});
                try body.writer.writeAll("\nPick a choice below and press Enter.");
            },
            .user_input => {
                try body.writer.writeAll("The agent has a question:");
                for (request.questions()) |question| {
                    const header = string(field(question, "header"));
                    if (header.len != 0) try body.writer.print("\n{s}:", .{header});
                    try body.writer.print("\n{s}", .{string(field(question, "question"))});
                }
                try body.writer.writeAll("\nPick an option below, or type your own answer and press Enter.");
            },
        }
        const was_shown = self.displayed.contains(request_id);
        try self.noticeOnce(app, request_id, body.written(), false);
        if (!was_shown and self.displayed.contains(request_id)) {
            app.playInteractionSound();
            app.shell.render_requests.request(.footer);
        }
    }

    fn noticeOnce(self: *State, app: anytype, id: []const u8, body: []const u8, failure: bool) !void {
        if (id.len == 0 or body.len == 0 or self.displayed.contains(id) or self.displayed.count() == max_displayed_messages) return;
        try self.displayed.ensureUnusedCapacity(app.alloc, 1);
        const owned = try app.alloc.dupe(u8, id);
        errdefer app.alloc.free(owned);
        const safe = try text_utils.dupeTerminalSafeText(app.alloc, body);
        defer app.alloc.free(safe);
        try notice(app, safe, failure);
        self.displayed.putAssumeCapacity(owned, {});
    }

    fn writeSummary(self: *State, app: anytype, run_id: []const u8, summary: types.TurnSummary) !void {
        try self.summarized.ensureUnusedCapacity(app.alloc, 1);
        const owned = try app.alloc.dupe(u8, run_id);
        errdefer app.alloc.free(owned);
        _ = try app.shell.appendTurnSummaryEntry(app.alloc, summary);
        self.summarized.putAssumeCapacity(owned, {});
    }

    fn presentReply(self: *State, app: anytype, text: []const u8) !void {
        if (equal(self.live_reply.items, text)) return;
        try self.live_reply.ensureTotalCapacity(app.alloc, text.len);
        try app.writeT3LiveReply(text);
        self.live_reply.clearRetainingCapacity();
        self.live_reply.appendSliceAssumeCapacity(text);
    }

    fn startAction(self: *State, alloc: Allocator, action: Action) !void {
        const job = try alloc.create(ActionJob);
        job.* = .{ .arena = .init(alloc), .action = undefined, .command_id = undefined, .message_id = undefined, .prompt_id = undefined };
        errdefer destroyJob(job, alloc);
        const io = io_mod.getIo();
        const retry = if (action == .send) self.uncertain_send else null;
        const retry_same_draft = if (retry) |previous| equal(previous.action.send.text, action.send.text) else false;
        job.command_id = if (retry_same_draft) retry.?.command_id else randomId(io);
        job.message_id = if (retry_same_draft) retry.?.message_id else randomId(io);
        job.prompt_id = randomId(io);
        const arena = job.arena.allocator();
        job.action = switch (action) {
            .send => |send| .{ .send = .{
                .text = try arena.dupe(u8, send.text),
                .mode = if (retry_same_draft) retry.?.action.send.mode else send.mode,
                .follow_up = send.follow_up,
                .first_message = send.first_message,
                .images = try copyImages(arena, send.images),
            } },
            .follow_up_preference => |mode| .{ .follow_up_preference = mode },
            .selection => |selection| .{ .selection = try copySelection(arena, selection) },
            .create => |create| .{ .create = .{
                .project_id = try arena.dupe(u8, create.project_id),
                .workspace = try arena.dupe(u8, create.workspace),
                .model = try copySelection(arena, create.model),
                .prompt = if (create.prompt) |prompt| try arena.dupe(u8, prompt) else null,
                .images = try copyImages(arena, create.images),
                .runtime_mode = create.runtime_mode,
            } },
            .approve => |approve| .{ .approve = .{ .request_id = try arena.dupe(u8, approve.request_id), .decision = approve.decision } },
            .answer => |answer| .{ .answer = .{ .request_id = try arena.dupe(u8, answer.request_id), .answers_json = try arena.dupe(u8, answer.answers_json) } },
            .rename => |title| .{ .rename = try arena.dupe(u8, title) },
            .archive => .archive,
            .runtime_mode => |mode| .{ .runtime_mode = mode },
            .interaction_mode => |mode| .{ .interaction_mode = mode },
            .stop_subagent => |stop| .{ .stop_subagent = .{ .run_id = try arena.dupe(u8, stop.run_id), .subagent_id = try arena.dupe(u8, stop.subagent_id) } },
            .stop => .stop,
            .settle => .settle,
            .unsettle => .unsettle,
        };
        if (action == .send or action == .settle) job.model_to_remember = self.copyProjectedSelection(arena);
        var config = self.config.?;
        config.thread_id = try arena.dupe(u8, config.thread_id);
        const future = try io.concurrent(runAction, .{ self, job, io, config });
        if (action == .stop) {
            self.stop_action = future;
            self.stop_job = job;
        } else {
            self.action = future;
            self.job = job;
        }
        if (retry) |previous| {
            destroyJob(previous, alloc);
            self.uncertain_send = null;
        }
    }

    fn copyProjectedSelection(self: *const State, arena: Allocator) ?t3.ModelSelection {
        const snapshot = self.projection orelse return null;
        const selection = field(field(snapshot.value, "thread"), "modelSelection");
        if (selection == .null) return null;
        // A changed selection schema cannot block a command to the thread.
        const model = std.json.parseFromValueLeaky(t3.ModelSelection, arena, selection, .{ .ignore_unknown_fields = true }) catch return null;
        return copySelection(arena, model) catch null;
    }
};

fn settleBeforeDeadline(io: std.Io, alloc: Allocator, target: t3.exit_settle.Target) !void {
    const Event = union(enum) { settled: anyerror!void, timeout: std.Io.Cancelable!void };
    var events: [2]Event = undefined;
    var select: std.Io.Select(Event) = .init(io, &events);
    defer while (select.cancel()) |_| {};
    try select.concurrent(.timeout, std.Io.sleep, .{ io, exit_settle_timeout, .awake });
    try select.concurrent(.settled, settleHere, .{ io, alloc, target });
    switch (try select.await()) {
        .settled => |result| try result,
        .timeout => |result| {
            try result;
            return error.T3SettlementTimedOut;
        },
    }
}

test "T3 exit settles owned threads and skips watcher panes and settled threads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    var state: State = .{ .config = .{ .thread_id = "thread-1", .origin = "", .token_file = "" } };
    const target = (try state.copyExitTarget(alloc, io)).?;
    try std.testing.expectEqualStrings("thread-1", target.config.thread_id);

    state.config.?.watch = true;
    try std.testing.expect((try state.copyExitTarget(alloc, io)) == null);
    state.config.?.watch = false;
    state.settled_before_exit = true;
    try std.testing.expect((try state.copyExitTarget(alloc, io)) == null);

    state.config.?.thread_id = "";
    state.settled_before_exit = false;
    state.created_thread_for_exit = @splat('a');
    const created = (try state.copyExitTarget(alloc, io)).?;
    try std.testing.expectEqualStrings(&state.created_thread_for_exit.?, created.config.thread_id);
}

fn settleHere(io: std.Io, alloc: Allocator, target: t3.exit_settle.Target) anyerror!void {
    return t3.exit_settle.settle(alloc, io, target);
}

/// Saves the thread's model as the next new thread's default. It reads
/// only the saved connection, so it never waits on T3.
fn rememberModelOnExit(io: std.Io, alloc: Allocator, target: ExitTarget) void {
    const model = target.model orelse return;
    var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    const endpoint = connection.readExisting(alloc, &client, target.config.origin, target.config.token_file) catch |err| {
        debug_trace.logf("t3", "model preference on exit skipped err={s}", .{@errorName(err)});
        return;
    };
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    t3.preference.save(alloc, endpoint.origin, model) catch |err| {
        debug_trace.logf("t3", "model preference on exit failed err={s}", .{@errorName(err)});
    };
}

fn reportExitSettlementFailure(err: anyerror) void {
    debug_trace.logf("t3", "thread settlement on exit failed err={s}", .{@errorName(err)});
    std.Io.File.stderr().writeStreamingAll(io_mod.getIo(), "tx: Could not settle the T3 thread before exit.\n") catch {
        // On terminal hangup stderr can already be closed.
    };
}

fn refreshLoop(self: *State, alloc: Allocator, io: std.Io, config: Config) void {
    while (true) {
        followThread(self, alloc, io, config) catch |err| {
            if (err == error.Canceled) return;
            self.mutex.lockUncancelable(io);
            self.connection_failure = err;
            self.mutex.unlock(io);
            shell_runtime.wakeLoop();
        };
        io.sleep(reconnect_delay, .awake) catch return;
    }
}

fn followThread(self: *State, alloc: Allocator, io: std.Io, config: Config) !void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(scratch.allocator(), &client, config.origin, config.token_file);
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    const session: t3.Session = .{ .client = &client, .endpoint = endpoint, .thread_id = config.thread_id };

    {
        const catalog = try readCatalog(alloc, &client, endpoint);
        self.mutex.lockUncancelable(io);
        if (self.pending_catalog) |*previous| previous.deinit();
        self.pending_catalog = catalog;
        self.mutex.unlock(io);
        shell_runtime.wakeLoop();
    }

    var updates = try session.subscribe(null);
    defer updates.deinit();
    var received_projection = false;
    while (true) {
        var event_arena = std.heap.ArenaAllocator.init(alloc);
        defer event_arena.deinit();
        const reply = (updates.next(event_arena.allocator(), subscription_idle) catch |err| {
            if (received_projection and err == error.T3ReplyTimedOut) return;
            return err;
        }) orelse break;
        switch (reply) {
            .events => |events| {
                for (events) |event| {
                    const kind = string(field(event, "kind"));
                    if (equal(kind, "snapshot") or equal(kind, "event")) break;
                } else continue;
                var projection: Snapshot = .{ .arena = .init(alloc) };
                errdefer projection.deinit();
                projection.value = try session.projection(projection.arena.allocator());
                try projection.index();
                received_projection = true;
                self.mutex.lockUncancelable(io);
                if (self.pending_projection) |*previous| previous.deinit();
                self.pending_projection = projection;
                self.connection_failure = null;
                self.mutex.unlock(io);
                shell_runtime.wakeLoop();
            },
            .result => break,
            .rejected => return error.T3ThreadSubscriptionRejected,
        }
    }
    if (!received_projection) return error.MissingT3ThreadSnapshot;
}

/// Has T3 check its providers' usage limits, then reads the catalog: once
/// for `/usage`, or every `usage_poll_interval` for `/widget`.
fn pollUsage(self: *State, alloc: Allocator, io: std.Io, config: Config, repeat: bool) void {
    while (true) {
        const result = fetchCatalog(alloc, io, config);
        self.mutex.lockUncancelable(io);
        if (result) |catalog| {
            if (self.pending_catalog) |*previous| previous.deinit();
            self.pending_catalog = catalog;
        } else |err| {
            if (err == error.Canceled) {
                self.mutex.unlock(io);
                return;
            }
            self.usage_failure = err;
        }
        if (!repeat) self.usage_read_done = true;
        self.mutex.unlock(io);
        shell_runtime.wakeLoop();
        if (!repeat) return;
        io.sleep(usage_poll_interval, .awake) catch return;
    }
}

/// Has T3 check its providers' usage limits, then reads the catalog.
fn fetchCatalog(alloc: Allocator, io: std.Io, config: Config) !Snapshot {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(scratch.allocator(), &client, config.origin, config.token_file);
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    _ = try t3.call(&client, endpoint, scratch.allocator(), .refresh_providers, @as(struct { omitProviders: bool }, .{ .omitProviders = true }));
    return readCatalog(alloc, &client, endpoint);
}

fn copySelection(alloc: Allocator, selection: t3.ModelSelection) !t3.ModelSelection {
    const options = try alloc.alloc(t3.ModelSelection.Option, selection.options.len);
    for (options, selection.options) |*destination, source| {
        destination.* = .{
            .id = try alloc.dupe(u8, source.id),
            .value = switch (source.value) {
                .string => |value| .{ .string = try alloc.dupe(u8, value) },
                .bool => source.value,
                else => return error.InvalidT3ModelOption,
            },
        };
    }
    return .{
        .instanceId = try alloc.dupe(u8, selection.instanceId),
        .model = try alloc.dupe(u8, selection.model),
        .options = options,
    };
}

fn findModel(catalog: t3.Catalog, instance_id: []const u8, model_id: []const u8) ?t3.Model {
    for (catalog.providers()) |entry| {
        const provider = catalog.provider(entry) orelse continue;
        if (!equal(provider.id, instance_id)) continue;
        for (provider.models) |details| {
            const model = provider.model(details) orelse continue;
            if (equal(model.id, model_id)) return model;
        }
        return null;
    }
    return null;
}

/// The value a selection gives option `id`, or null when it names none.
fn selectedOption(options: []const t3.ModelSelection.Option, id: []const u8) ?Value {
    for (options) |option| if (equal(option.id, id)) return option.value;
    return null;
}

/// As `selectedOption`, for a selection T3 projected as JSON.
fn projectedOption(selection: Value, id: []const u8) ?Value {
    for (array(field(selection, "options"))) |option| {
        if (equal(string(field(option, "id")), id)) return field(option, "value");
    }
    return null;
}

fn reasoningDescriptor(catalog: t3.Catalog, instance_id: []const u8, model_id: []const u8) ?Value {
    for (catalog.providers()) |entry| {
        const provider = catalog.provider(entry) orelse continue;
        if (!equal(provider.id, instance_id)) continue;
        for (provider.models) |details| {
            const model = provider.model(details) orelse continue;
            if (!equal(model.id, model_id)) continue;
            return model.reasoning();
        }
        break;
    }
    return null;
}

fn reasoningOptionId(descriptor: ?Value) []const u8 {
    const id = string(field(descriptor orelse .null, "id"));
    return if (id.len != 0) id else "reasoningEffort";
}

fn defaultEffort(descriptor: ?Value) ?ReasoningEffort {
    return ReasoningEffort.parseNamed(t3.reasoningDefault(descriptor orelse return null));
}

fn readCatalog(alloc: Allocator, client: *std.http.Client, endpoint: t3.Endpoint) !Snapshot {
    var catalog: Snapshot = .{ .arena = .init(alloc) };
    errdefer catalog.deinit();
    const arena = catalog.arena.allocator();
    catalog.value = try t3.call(client, endpoint, arena, .providers, @as(struct {}, .{}));
    catalog.follow_up = t3.preference.loadFollowUp(arena, endpoint.origin) catch |err| blk: {
        if (err == error.Canceled) return err;
        // A damaged preference cannot block provider discovery.
        break :blk null;
    };
    return catalog;
}

fn runAction(state: *State, job: *ActionJob, io: std.Io, config: Config) void {
    applyAction(state, job, io, config) catch |err| {
        job.failure = err;
    };
    job.done.store(true, .release);
    shell_runtime.wakeLoop();
}

fn applyAction(state: *State, job: *ActionJob, io: std.Io, config: Config) !void {
    const alloc = job.arena.allocator();
    var client: std.http.Client = .{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(alloc, &client, config.origin, config.token_file);
    const session: t3.Session = .{ .client = &client, .endpoint = endpoint, .thread_id = config.thread_id };
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    var remember: ?t3.ModelSelection = null;
    defer if (remember) |model| {
        job.model_to_remember = model;
        t3.preference.save(alloc, endpoint.origin, model) catch |err| {
            job.preference_failure = err;
        };
    };
    switch (job.action) {
        .send => |send| {
            const attachments = try uploadImages(alloc, session, &job.message_id, send.images);
            _ = try session.send(alloc, &job.command_id, &job.message_id, .{
                .text = send.text,
                .attachments = attachments,
                .mode = send.mode,
                .first_message = send.first_message,
            });
            remember = job.model_to_remember;
        },
        .approve => |approve| _ = try session.approve(alloc, &job.command_id, approve.request_id, approve.decision),
        .answer => |answer| {
            const answers = try std.json.parseFromSliceLeaky(Value, alloc, answer.answers_json, .{});
            _ = try session.answer(alloc, &job.command_id, answer.request_id, answers);
        },
        .rename => |title| _ = try session.rename(alloc, &job.command_id, title),
        .archive => _ = try session.archive(alloc, &job.command_id),
        .runtime_mode => |mode| _ = try session.setRuntimeMode(alloc, &job.command_id, mode),
        .interaction_mode => |mode| _ = try session.setInteractionMode(alloc, &job.command_id, mode),
        .stop_subagent => |stop| _ = try session.stopSubagent(alloc, &job.command_id, stop.run_id, stop.subagent_id),
        .follow_up_preference => |mode| try t3.preference.saveFollowUp(alloc, endpoint.origin, mode),
        .selection => |selection| {
            _ = try session.selectModel(alloc, &job.command_id, selection);
            remember = selection;
        },
        .create => |create| {
            var project_id = create.project_id;
            if (project_id.len == 0) {
                const new_project_id = try alloc.print("tx-{s}", .{&job.message_id});
                const create_project_id = try alloc.print("{s}-project", .{&job.command_id});
                _ = try t3.call(&client, endpoint, alloc, .project_mutation, .{
                    .type = "project.create",
                    .commandId = create_project_id,
                    .projectId = new_project_id,
                    .workspaceRoot = create.workspace,
                    .title = std.Io.Dir.path.basename(create.workspace),
                });
                project_id = new_project_id;
            }
            var new_session = session;
            new_session.thread_id = &job.message_id;
            _ = try new_session.create(alloc, &job.command_id, project_id, "New thread", create.model, create.runtime_mode);
            state.mutex.lockUncancelable(io);
            state.created_thread_for_exit = job.message_id;
            state.mutex.unlock(io);
            job.created_thread = true;
            remember = create.model;
            if (create.prompt) |prompt| {
                const attachments = try uploadImages(alloc, new_session, &job.prompt_id, create.images);
                _ = try new_session.send(alloc, &job.prompt_id, &job.prompt_id, .{
                    .text = prompt,
                    .attachments = attachments,
                    .mode = .start,
                    .first_message = true,
                });
            }
        },
        .stop => _ = try session.stop(alloc, &job.command_id),
        .settle => {
            _ = try session.settle(alloc, &job.command_id);
            remember = job.model_to_remember;
        },
        .unsettle => _ = try session.unsettle(alloc, &job.command_id),
    }
}

/// The largest image Tx uploads, matching what providers accept per image.
const max_image_bytes = 20 * 1024 * 1024;

/// Reads each image, stores it on the server for `message_id`, and returns
/// the attachment records the message references. Storage belongs to `alloc`.
fn uploadImages(alloc: Allocator, session: t3.Session, message_id: []const u8, images: []const ImageRef) ![]const Value {
    if (images.len == 0) return &.{};
    const io = session.client.io;
    const uploads = try alloc.alloc(t3.ImageUpload, images.len);
    for (images, uploads) |image, *upload| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, image.path, alloc, .limited(max_image_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.T3ImageTooLarge,
            else => return err,
        };
        const prefix = try std.fmt.allocPrint(alloc, "data:{s};base64,", .{image.media_type});
        const encoded_len = std.base64.standard.Encoder.calcSize(bytes.len);
        const data_url = try alloc.alloc(u8, prefix.len + encoded_len);
        @memcpy(data_url[0..prefix.len], prefix);
        _ = std.base64.standard.Encoder.encode(data_url[prefix.len..], bytes);
        upload.* = .{
            .name = std.Io.Dir.path.basename(image.path),
            .mimeType = image.media_type,
            .sizeBytes = bytes.len,
            .dataUrl = data_url,
        };
    }
    return session.persistAttachments(alloc, message_id, uploads);
}

/// Borrows the composer's pending images; the slice is valid until they are cleared.
fn composerImages(alloc: Allocator, pending: anytype) ![]const ImageRef {
    const refs = try alloc.alloc(ImageRef, pending.len);
    for (pending, refs) |image, *ref| ref.* = .{ .id = image.id, .path = image.path, .media_type = image.media_type };
    return refs;
}

/// The transcript's own copy of `image`, owned by the caller.
fn ownedImageAttachment(alloc: Allocator, image: ImageRef) !types.ImageAttachment {
    const path = try alloc.dupe(u8, image.path);
    errdefer alloc.free(path);
    return .{ .id = image.id, .path = path, .media_type = try alloc.dupe(u8, image.media_type) };
}

fn copyImages(alloc: Allocator, images: []const ImageRef) ![]const ImageRef {
    const copies = try alloc.alloc(ImageRef, images.len);
    for (images, copies) |image, *copy| copy.* = .{
        .id = image.id,
        .path = try alloc.dupe(u8, image.path),
        .media_type = try alloc.dupe(u8, image.media_type),
    };
    return copies;
}

fn randomId(io: std.Io) [32]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn isThreadAvailable(thread: Value) bool {
    const archived = field(thread, "archived");
    return !(archived == .bool and archived.bool) and field(thread, "archivedAt") == .null and
        field(thread, "deletedAt") == .null and string(field(thread, "id")).len != 0;
}

fn isSettled(thread: Value) bool {
    const override = string(field(thread, "settledOverride"));
    if (equal(override, "active")) return false;
    const settled = field(thread, "settled");
    return equal(override, "settled") or (settled == .bool and settled.bool) or string(field(thread, "settledAt")).len != 0;
}

fn projectInWorkspace(snapshot: Value, cwd: []const u8) Value {
    var best_root: usize = 0;
    var best: Value = .null;
    for (array(field(snapshot, "projects"))) |project| {
        const root = std.mem.trimEnd(u8, string(field(project, "workspaceRoot")), "/");
        if (root.len == 0 or root.len <= best_root or !std.mem.startsWith(u8, cwd, root)) continue;
        if (cwd.len != root.len and cwd[root.len] != '/') continue;
        best_root = root.len;
        best = project;
    }

    return best;
}

fn addThinkingChoices(view: *Picker, option: Value, query: []const u8) void {
    for (array(field(option, "options"))) |choice| {
        const id = string(field(choice, "id"));
        const label = string(field(choice, "label"));
        view.add(id, if (label.len == 0) id else label, query);
    }
}

fn discoverThreads(self: *State, alloc: Allocator, io: std.Io, config: Config) void {
    const result = readThreads(self, alloc, io, config);
    self.mutex.lockUncancelable(io);
    if (result) |snapshot| {
        self.pending_threads = snapshot;
    } else |err| {
        self.discovery_error = err;
    }
    self.mutex.unlock(io);
    shell_runtime.wakeLoop();
}

fn readThreads(self: *State, alloc: Allocator, io: std.Io, config: Config) !Snapshot {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(scratch.allocator(), &client, config.origin, config.token_file);
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    var exchange = try t3.Exchange.open(&client, endpoint, .threads, @as(struct {}, .{}));
    defer exchange.deinit();
    var snapshot: Snapshot = .{ .arena = .init(alloc) };
    errdefer snapshot.deinit();
    const reply = try exchange.next(snapshot.arena.allocator(), .fromSeconds(15)) orelse return error.MissingT3ThreadList;
    if (reply != .events) return error.MissingT3ThreadList;
    for (reply.events) |event| {
        snapshot.value = threadListSnapshot(event) orelse continue;
        try groupThreads(snapshot.arena.allocator(), snapshot.value);
        snapshot.last_model = t3.preference.load(snapshot.arena.allocator(), endpoint.origin) catch |err| blk: {
            if (err == error.Canceled) return err;
            // A broken preference cannot prevent opening a fresh composer.
            break :blk null;
        };
        if (readCatalog(alloc, &client, endpoint)) |catalog| {
            self.mutex.lockUncancelable(io);
            if (self.pending_catalog) |*previous| previous.deinit();
            self.pending_catalog = catalog;
            self.mutex.unlock(io);
        } else |err| {
            if (err == error.Canceled) return err;
            // The thread list remains usable when the provider catalog is temporarily unavailable.
        }
        return snapshot;
    }
    return error.MissingT3ThreadList;
}

fn threadListSnapshot(event: Value) ?Value {
    if (!equal(string(field(event, "kind")), "snapshot")) return null;
    if (field(event, "resolvedRepositoryIdentityRoots") == .array) return null;
    const snapshot = field(event, "snapshot");
    if (snapshot != .object) return null;
    const threads = field(snapshot, "threads");
    if (threads == .array) std.mem.sort(Value, threads.array.items, {}, newerThreadFirst);
    return snapshot;
}

fn newerThreadFirst(_: void, left: Value, right: Value) bool {
    // T3's fixed-width UTC timestamps sort chronologically as strings.
    return std.mem.order(u8, threadActivityTime(left), threadActivityTime(right)) == .gt;
}

fn threadActivityTime(thread: Value) []const u8 {
    const updated_at = string(field(thread, "updatedAt"));
    return if (updated_at.len != 0) updated_at else string(field(thread, "createdAt"));
}

fn destroyJob(job: *ActionJob, alloc: Allocator) void {
    job.arena.deinit();
    alloc.destroy(job);
}

/// A user message as the transcript shows it, with its attachments named.
/// Owned by the caller.
fn userText(alloc: Allocator, item: Value, steered: bool) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (steered) try out.writer.writeAll("Steered · ");
    try out.writer.writeAll(string(field(item, "text")));
    for (array(field(item, "attachments"))) |attachment| {
        const name = string(field(attachment, "name"));
        const kind = string(field(attachment, "type"));
        try out.writer.print("\n[{s}: {s}]", .{ if (equal(kind, "image")) "Image" else "File", if (name.len != 0) name else "attachment" });
    }
    return out.toOwnedSlice();
}

/// The first non-empty text field among `keys`.
fn firstText(item: Value, keys: []const []const u8) []const u8 {
    for (keys) |key| {
        const text = string(field(item, key));
        if (text.len != 0) return text;
    }
    return "";
}

/// Frees a map whose keys the map owns.
/// One background read of edit diffs. The task fills `diffs` and `failure`,
/// then sets `done`; the loop then owns it again.
const DiffRead = struct {
    ids: [][]u8,
    /// Parallel to `ids`; null where the read did not get that far.
    diffs: []?[]u8,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    /// Takes `ids`.
    fn create(alloc: Allocator, ids: [][]u8) !*DiffRead {
        errdefer {
            for (ids) |id| alloc.free(id);
            alloc.free(ids);
        }
        const diffs = try alloc.alloc(?[]u8, ids.len);
        errdefer alloc.free(diffs);
        @memset(diffs, null);
        const read = try alloc.create(DiffRead);
        read.* = .{ .ids = ids, .diffs = diffs };
        return read;
    }

    fn destroy(self: *DiffRead, alloc: Allocator) void {
        for (self.ids) |id| alloc.free(id);
        alloc.free(self.ids);
        for (self.diffs) |diff| if (diff) |text| alloc.free(text);
        alloc.free(self.diffs);
        alloc.destroy(self);
    }
};

/// A diff past this is cut; the transcript draws `diff.max_unified_rows` rows at most anyway (R3.7).
const max_diff_bytes = 256 * 1024;

fn readDiffs(read: *DiffRead, alloc: Allocator, io: std.Io, config: Config) void {
    fetchDiffs(read, alloc, io, config) catch |err| {
        read.failure = err;
    };
    read.done.store(true, .release);
    shell_runtime.wakeLoop();
}

fn fetchDiffs(read: *DiffRead, alloc: Allocator, io: std.Io, config: Config) !void {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var client: std.http.Client = .{ .allocator = alloc, .io = io };
    defer client.deinit();
    const endpoint = try connection.read(scratch.allocator(), &client, config.origin, config.token_file);
    defer if (endpoint.bearer) |token| std.crypto.secureZero(u8, @constCast(token));
    const session: t3.Session = .{ .client = &client, .endpoint = endpoint, .thread_id = config.thread_id };
    var replies = std.heap.ArenaAllocator.init(alloc);
    defer replies.deinit();
    for (read.ids, read.diffs) |id, *slot| {
        defer _ = replies.reset(.retain_capacity);
        const diff = t3.activity.editDiff(try session.turnItem(replies.allocator(), id));
        slot.* = try alloc.dupe(u8, diff[0..@min(diff.len, max_diff_bytes)]);
    }
}

fn freeIds(alloc: Allocator, ids: anytype) void {
    var keys = ids.keyIterator();
    while (keys.next()) |id| alloc.free(id.*);
    ids.deinit(alloc);
    ids.* = .empty;
}

fn appendFollowUpPreview(alloc: Allocator, rows: *std.ArrayList([]u8), mode: FollowUp, text: []const u8) !void {
    const prefix = if (mode == .queue) "Queued" else "Steering";
    const end = @min(text.len, max_follow_up_preview_bytes);
    var boundary = end;
    while (boundary != 0 and boundary < text.len and text[boundary] & 0xc0 == 0x80) boundary -= 1;
    try rows.ensureUnusedCapacity(alloc, 1);
    rows.appendAssumeCapacity(try alloc.print("{s} · {s}{s}", .{ prefix, text[0..boundary], if (boundary < text.len) "…" else "" }));
}

/// The skills Tx found, for the `/` picker; none in an app without them.
fn appSkills(app: anytype) []const Skill {
    if (comptime @hasField(@TypeOf(app.*), "skills")) return app.skills.items;
    return &.{};
}

/// The skill a message runs when it starts with `/name`.
fn invokedSkill(skills: []const Skill, text: []const u8) ?Skill {
    if (text.len < 2 or text[0] != '/') return null;
    const end = std.mem.indexOfAny(u8, text, " \t\r\n") orelse text.len;
    const name = text[1..end];
    for (skills) |skill| if (equal(skill.name, name)) return skill;
    return null;
}

/// `text` with the skill chip that starts `draft` written as `/name`, the
/// way providers run a skill; null when the draft does not start with one.
/// The chip comes before any paste, so it sits at the same offset in both.
fn leadingSkillAsSlash(app: anytype, draft: []const u8, text: []const u8) !?[]u8 {
    const tokens = app.input_runtime.entities.skill_tokens.items;
    if (tokens.len == 0) return null;
    const start = tokens[0].raw_start;
    if (std.mem.trim(u8, draft[0..start], " \t\r\n").len != 0) return null;
    if (start >= text.len or text[start] != '$') return null;
    const owned = try app.alloc.dupe(u8, text);
    owned[start] = '/';
    return owned;
}

fn clearComposer(app: anytype) void {
    app.input_runtime.inputResetState().clearCurrent(app.alloc);
    app.shell.render_requests.request(.footer);
}

fn notice(app: anytype, body: []const u8, failure: bool) !void {
    try app.writeDomainNotice(.{ .topic = "T3", .body = body, .tone = if (failure) .@"error" else .neutral }, true);
}

fn report(app: anytype, subject: []const u8, failure: anyerror) !void {
    const body = if (t3.failure.explain(failure)) |why|
        try app.alloc.print("{s}: {s}", .{ subject, why })
    else
        try app.alloc.print("{s}: unexpected error {s}.", .{ subject, @errorName(failure) });
    defer app.alloc.free(body);
    try notice(app, body, true);
}

fn field(value: Value, key: []const u8) Value {
    return if (value == .object) value.object.get(key) orelse .null else .null;
}

fn array(value: Value) []const Value {
    return if (value == .array) value.array.items else &.{};
}

fn string(value: Value) []const u8 {
    return if (value == .string) value.string else "";
}

fn equal(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Orders the list by group (needs input, working, done, settled;
/// newest first within a group) and gives each thread a `txLabel` that names
/// its group, for `/threads`. Labels live in `arena`, the snapshot's.
fn groupThreads(arena: Allocator, snapshot: Value) !void {
    const threads = field(snapshot, "threads");
    if (threads != .array) return;
    // Stable, so the newest-first order holds within a group.
    std.mem.sort(Value, threads.array.items, {}, groupBefore);
    for (threads.array.items) |*thread| {
        if (thread.* != .object) continue;
        const title = string(field(thread.*, "title"));
        const label = try std.fmt.allocPrint(arena, "{s} · {s}", .{ if (title.len != 0) title else "Untitled thread", t3.thread_group.of(thread.*).title() });
        try thread.object.put(arena, "txLabel", .{ .string = label });
    }
}

fn groupBefore(_: void, left: Value, right: Value) bool {
    return @backingInt(t3.thread_group.of(left)) < @backingInt(t3.thread_group.of(right));
}

fn threadLabel(thread: Value) []const u8 {
    const label = string(field(thread, "txLabel"));
    return if (label.len != 0) label else string(field(thread, "title"));
}

/// A thread a subagent runs in. T3 keeps the parent in `lineage`; its CLI
/// lists put `parentThreadId` at the top.
fn isSubagentThread(thread: Value) bool {
    return string(field(field(thread, "lineage"), "parentThreadId")).len != 0 or
        string(field(thread, "parentThreadId")).len != 0;
}

test "T3 pickers show an enabled provider that needs sign-in" {
    var state: State = .{ .initialized = true };
    state.config = .{ .origin = "", .token_file = "", .thread_id = "" };
    var snapshot: Snapshot = .{ .arena = .init(std.testing.allocator) };
    defer snapshot.deinit();
    snapshot.value = try std.json.parseFromSliceLeaky(Value, snapshot.arena.allocator(),
        \\{"providers":[{"instanceId":"claudeAgent","displayName":"Claude","enabled":true,"installed":true,"status":"error","auth":{"status":"unauthenticated"}},{"instanceId":"disabled","enabled":false,"installed":true,"auth":{"status":"unauthenticated"}}]}
    , .{});
    state.catalog = snapshot;
    for ([_][]const u8{ "/provider ", "/model " }) |input| {
        const view = state.picker(input, "/workspace", &.{}) orelse return error.MissingProvider;
        try std.testing.expectEqual(@as(usize, 1), view.count);
        try std.testing.expectEqualStrings("claudeAgent", view.ids[0]);
        try std.testing.expectEqualStrings("Claude · sign-in required", view.labels[0]);
    }
}
