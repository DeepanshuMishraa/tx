//! Carries out one `plan.Step` for the Rex resume rule: the edits to Rex's
//! init.lua and tx.lua, tx's own state file, and every call to Rex. Rex is
//! reached only through `Rex`, so tests run with a fake and no process.

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const plan = @import("plan.zig");
const records = @import("records.zig");

pub const Outcome = enum { none, added, verified, removed, skipped, rolled_back };

/// Talks to Rex. Block 2b gives the real one (it runs the `rex` command); tests pass a fake.
pub const Rex = struct {
    ctx: *anyopaque,
    /// Rex's records answer for this terminal, written into `out`, or null on any failure.
    records: *const fn (ctx: *anyopaque, out: []u8) ?[]const u8,
    /// True when `rex config check <init_path>` exits 0.
    check: *const fn (ctx: *anyopaque, init_path: []const u8) bool,
    /// True when `rex config reload` exits 0.
    reload: *const fn (ctx: *anyopaque) bool,
    /// Waits `ms` milliseconds; false when the attempt was cancelled.
    pause: *const fn (ctx: *anyopaque, ms: u64) bool,
};

pub const Paths = struct {
    config_dir: []const u8, // Rex's config folder, absolute (holds init.lua)
    state_dir: []const u8, // tx's own folder for this feature: <tx home>/rex, absolute
    sessions_dir: []const u8, // real path of tx's sessions/v2 folder
    exe_path: ?[]const u8, // tx's own absolute path, or null
};

const record_wait_attempts: usize = 10;
const record_wait_ms: u64 = 200;
const max_small_file_bytes: usize = 64 * 1024;
const max_backup_suffix: usize = 100;

const trace_scope = "rex_rule";
const init_name = "init.lua";
const tx_lua_name = "tx.lua";
const lock_name = "lock";
const state_name = "state.json";
const backup_name_prefix = "init.lua.backup-";
const added_key = "added";
const gave_up_key = "gave_up";
const created_init_key = "created_init";
const owner_write_mode = 0o200;
const private_file_mode = std.Io.File.Permissions.fromMode(0o600);
const private_dir_mode = std.Io.File.Permissions.fromMode(0o700);

pub fn run(alloc: std.mem.Allocator, rex: Rex, paths: Paths, pid: u32, setting_on: bool) Outcome {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    return runInArena(arena.allocator(), rex, paths, pid, setting_on) catch |err| {
        return traced(.skipped, @errorName(err));
    };
}

fn runInArena(a: std.mem.Allocator, rex: Rex, paths: Paths, pid: u32, setting_on: bool) !Outcome {
    const io = io_mod.getIo();
    const files = try Files.init(a, paths);
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, paths.state_dir, private_dir_mode);

    // A FIFO or another non-regular lock file fails with DurablePathUnsafe at once; run() traces it as skipped.
    // A link is never followed, so a dangling link cannot create a file at its target.
    var lock_file = try io_mod.openRegularFileForAppendAbsolute(files.lock_path, .no_follow);
    defer lock_file.close(io);
    const locked = try lock_file.tryLock(io, .exclusive);
    if (!locked) return traced(.skipped, "lock busy");
    defer lock_file.unlock(io);

    const state = try readState(a, files.state_path);
    if (setting_on and contains(state.gave_up, files.config_dir)) {
        return traced(.skipped, "gave up on this config folder");
    }

    var record: plan.RecordState = .none;
    if (setting_on) {
        record = (try waitForRecord(a, rex, pid, isDecided)) orelse {
            return traced(.none, "cancelled while Rex answered");
        };
    }
    const observed = try observe(a, rex, files);
    const step = plan.decide(.{
        .setting_on = setting_on,
        .added_before = contains(state.added, files.config_dir),
        .record = record,
        .init = observed.init.state,
        .line = observed.init.line,
        .mentions_tx_rule = observed.init.mentions_tx_rule,
        .tx_lua = observed.tx_lua,
        .check_ok = observed.check_ok,
    });
    return switch (step) {
        .skip => |reason| traced(.skipped, @tagName(reason)),
        .add => addRule(a, rex, files, paths, pid, observed, state),
        .remove => removeRule(a, rex, files, observed, state),
    };
}

/// The file paths tx touches, all absolute and owned by the run's arena.
const Files = struct {
    config_dir: []const u8,
    init_path: []const u8,
    tx_lua_path: []const u8,
    state_dir: []const u8,
    lock_path: []const u8,
    state_path: []const u8,

    fn init(a: std.mem.Allocator, paths: Paths) !Files {
        return .{
            .config_dir = paths.config_dir,
            .init_path = try std.Io.Dir.path.join(a, &.{ paths.config_dir, init_name }),
            .tx_lua_path = try std.Io.Dir.path.join(a, &.{ paths.config_dir, tx_lua_name }),
            .state_dir = paths.state_dir,
            .lock_path = try std.Io.Dir.path.join(a, &.{ paths.state_dir, lock_name }),
            .state_path = try std.Io.Dir.path.join(a, &.{ paths.state_dir, state_name }),
        };
    }
};

const State = struct {
    added: []const []const u8 = &.{},
    gave_up: []const []const u8 = &.{},
    /// Config folders whose init.lua tx created, so removing the rule may delete it.
    created_init: []const []const u8 = &.{},
};

fn readState(a: std.mem.Allocator, path: []const u8) !State {
    const bytes = switch (try readPlain(a, path, max_small_file_bytes)) {
        .file => |file| file.bytes,
        else => return .{},
    };
    return parseState(a, bytes);
}

/// A state file that does not parse counts as empty.
fn parseState(a: std.mem.Allocator, bytes: []const u8) !State {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    const object = switch (root) {
        .object => |object| object,
        else => return .{},
    };
    const added = (try stringList(a, object, added_key)) orelse return .{};
    const gave_up = (try stringList(a, object, gave_up_key)) orelse return .{};
    const created_init = (try stringList(a, object, created_init_key)) orelse return .{};
    return .{ .added = added, .gave_up = gave_up, .created_init = created_init };
}

fn stringList(a: std.mem.Allocator, object: std.json.ObjectMap, key: []const u8) !?[]const []const u8 {
    const value = object.get(key) orelse return &.{};
    const items = switch (value) {
        .array => |array| array.items,
        else => return null,
    };
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *slot| {
        slot.* = switch (item) {
            .string => |text| text,
            else => return null,
        };
    }
    return out;
}

fn saveState(a: std.mem.Allocator, path: []const u8, state: State) !void {
    var out: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(.{
        .added = state.added,
        .gave_up = state.gave_up,
        .created_init = state.created_init,
    }, .{}, &out.writer);
    try writeReplacingPrivate(a, path, out.written());
}

fn saveStateLogged(a: std.mem.Allocator, path: []const u8, state: State) void {
    saveState(a, path, state) catch |err| traceStep("save state.json", err);
}

fn contains(list: []const []const u8, entry: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, entry)) return true;
    }
    return false;
}

fn withEntry(a: std.mem.Allocator, list: []const []const u8, entry: []const u8) ![]const []const u8 {
    if (contains(list, entry)) return list;
    const next = try a.alloc([]const u8, list.len + 1);
    @memcpy(next[0..list.len], list);
    next[list.len] = entry;
    return next;
}

fn withoutEntry(a: std.mem.Allocator, list: []const []const u8, entry: []const u8) ![]const []const u8 {
    var next: std.ArrayList([]const u8) = .empty;
    for (list) |item| {
        if (!std.mem.eql(u8, item, entry)) try next.append(a, item);
    }
    return next.toOwnedSlice(a);
}

/// Waits for Rex's record to satisfy `stop`, up to `record_wait_attempts` reads.
/// Returns the last state read, or null when a pause was cancelled.
fn waitForRecord(
    a: std.mem.Allocator,
    rex: Rex,
    pid: u32,
    stop: *const fn (plan.RecordState) bool,
) !?plan.RecordState {
    var attempt: usize = 0;
    while (true) {
        attempt += 1;
        const state = try readRecord(a, rex, pid);
        if (stop(state) or attempt == record_wait_attempts) return state;
        if (!rex.pause(rex.ctx, record_wait_ms)) return null;
    }
}

fn readRecord(a: std.mem.Allocator, rex: Rex, pid: u32) !plan.RecordState {
    const buf = try a.alloc(u8, records.max_answer_bytes);
    const answer = rex.records(rex.ctx, buf) orelse return .none;
    return records.ownRecord(a, answer, pid);
}

fn isDecided(state: plan.RecordState) bool {
    return state != .none;
}

fn isTrusted(state: plan.RecordState) bool {
    return state == .trusted;
}

const InitView = struct {
    state: plan.InitState,
    /// init.lua's bytes when it is plain; null otherwise.
    bytes: ?[]const u8 = null,
    line: plan.LineState = .absent,
    mentions_tx_rule: bool = false,
};

const Observed = struct {
    init: InitView,
    tx_lua: plan.TxLuaState,
    check_ok: bool,
};

fn observe(a: std.mem.Allocator, rex: Rex, files: Files) !Observed {
    const init = try observeInit(a, files);
    return .{
        .init = init,
        .tx_lua = try observeTxLua(a, files.tx_lua_path),
        .check_ok = init.state != .plain or rex.check(rex.ctx, files.init_path),
    };
}

fn observeInit(a: std.mem.Allocator, files: Files) !InitView {
    switch (folderState(files.config_dir)) {
        .missing => return .{ .state = .missing },
        .not_folder => return .{ .state = .not_plain },
        .folder => {},
    }
    return switch (try readPlain(a, files.init_path, plan.max_init_bytes)) {
        .missing => .{ .state = .missing },
        .not_plain => .{ .state = .not_plain },
        .too_big => .{ .state = .too_big },
        .file => |file| plainInit(files.config_dir, file.permissions, file.bytes),
    };
}

fn plainInit(config_dir: []const u8, permissions: std.Io.File.Permissions, bytes: []const u8) InitView {
    if ((permissions.toMode() & owner_write_mode) == 0 or !writable(config_dir)) {
        return .{ .state = .read_only };
    }
    if (!plan.isText(bytes)) return .{ .state = .not_text };
    return .{
        .state = .plain,
        .bytes = bytes,
        .line = plan.scanLine(bytes),
        .mentions_tx_rule = plan.mentionsTxRule(bytes),
    };
}

fn observeTxLua(a: std.mem.Allocator, path: []const u8) !plan.TxLuaState {
    return (try readTxLuaNow(a, path)).state;
}

const TxLuaNow = struct {
    state: plan.TxLuaState,
    /// tx.lua's text when tx owns it, so an undo can put it back.
    own_bytes: ?[]const u8 = null,
};

fn readTxLuaNow(a: std.mem.Allocator, path: []const u8) !TxLuaNow {
    return switch (try readPlain(a, path, max_small_file_bytes)) {
        .missing => .{ .state = .missing },
        .not_plain => .{ .state = .not_plain },
        .too_big => .{ .state = .foreign },
        .file => |file| if (plan.isOurTxLua(file.bytes))
            .{ .state = .ours, .own_bytes = file.bytes }
        else
            .{ .state = .foreign },
    };
}

const Folder = enum { missing, folder, not_folder };

/// Looks at the path itself: a symlink to a folder is `.not_folder`.
fn folderState(path: []const u8) Folder {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), path, .{ .follow_symlinks = false }) catch |err| {
        return switch (err) {
            error.FileNotFound => .missing,
            else => .not_folder,
        };
    };
    return if (stat.kind == .directory) .folder else .not_folder;
}

fn writable(path: []const u8) bool {
    std.Io.Dir.cwd().access(io_mod.getIo(), path, .{ .write = true }) catch return false;
    return true;
}

const Plain = union(enum) {
    missing,
    not_plain,
    too_big,
    file: PlainFile,
};

const PlainFile = struct {
    permissions: std.Io.File.Permissions,
    bytes: []u8,
};

/// Reads a regular file without following a symlink. Anything else, including a
/// read that fails, is `.not_plain`. Only an allocation failure is an error.
fn readPlain(a: std.mem.Allocator, path: []const u8, max_bytes: usize) !Plain {
    const io = io_mod.getIo();
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), path, .no_follow) catch |err| {
        return switch (err) {
            error.FileNotFound => .missing,
            else => .not_plain,
        };
    };
    defer file.close(io);
    const stat = file.stat(io) catch return .not_plain;
    if (stat.size > max_bytes) return .too_big;
    const bytes = io_mod.readFileToEnd(a, &file, max_bytes + 1) catch |err| {
        return switch (err) {
            error.StreamTooLong => .too_big,
            error.OutOfMemory => err,
            else => .not_plain,
        };
    };
    return .{ .file = .{ .permissions = stat.permissions, .bytes = bytes } };
}

/// Re-reads init.lua and compares it with what the run observed. `original` is
/// null when the file was missing.
fn initUnchanged(a: std.mem.Allocator, path: []const u8, original: ?[]const u8) !bool {
    return switch (try readPlain(a, path, plan.max_init_bytes)) {
        .missing => original == null,
        .file => |file| if (original) |bytes| std.mem.eql(u8, file.bytes, bytes) else false,
        .not_plain, .too_big => false,
    };
}

/// What the add path changed, so a rollback knows what to undo.
const Edit = struct {
    alloc: std.mem.Allocator,
    rex: Rex,
    files: Files,
    /// init.lua's bytes before tx touched it; null when the file was missing.
    original: ?[]const u8,
    tx_lua_created: bool = false,
    /// tx replaced its own tx.lua: `tx_lua_prior` is the text it held, `tx_lua_text` what tx wrote.
    tx_lua_replaced: bool = false,
    tx_lua_prior: []const u8 = &.{},
    tx_lua_text: []const u8 = &.{},
    init_written: bool = false,
    /// This attempt's backup of init.lua, if it made one.
    backup_path: ?[]const u8 = null,
};

fn addRule(
    a: std.mem.Allocator,
    rex: Rex,
    files: Files,
    paths: Paths,
    pid: u32,
    observed: Observed,
    state: State,
) Outcome {
    var edit: Edit = .{ .alloc = a, .rex = rex, .files = files, .original = observed.init.bytes };
    return addRuleEdits(&edit, paths, pid, observed, state) catch |err| {
        if (!edit.tx_lua_created and !edit.tx_lua_replaced and !edit.init_written) return traced(.skipped, @errorName(err));
        rollback(&edit);
        return traced(.rolled_back, @errorName(err));
    };
}

fn addRuleEdits(edit: *Edit, paths: Paths, pid: u32, observed: Observed, state: State) !Outcome {
    const a = edit.alloc;
    const files = edit.files;
    try std.Io.Dir.cwd().createDirPath(io_mod.getIo(), files.config_dir);
    // The person may have made their own tx.lua since tx looked, so look again before
    // writing: tx never writes over a file it does not own. tx's own old text is kept,
    // so an undo can put it back.
    const tx_lua_now = try readTxLuaNow(a, files.tx_lua_path);
    if (tx_lua_now.state != observed.tx_lua) {
        return traced(.skipped, "tx.lua changed while tx worked");
    }
    const text = try writeTxLua(a, files, paths);
    edit.tx_lua_created = observed.tx_lua == .missing;
    if (tx_lua_now.own_bytes) |prior| {
        edit.tx_lua_replaced = true;
        edit.tx_lua_prior = prior;
        edit.tx_lua_text = text;
    }
    if (edit.original) |bytes| edit.backup_path = try writeBackup(a, files.state_dir, bytes);

    const unchanged = try initUnchanged(a, files.init_path, edit.original);
    if (!unchanged) {
        if (edit.tx_lua_created) _ = deleteOwnTxLua(a, files.tx_lua_path, "undo tx.lua");
        _ = restoreTxLua(edit);
        // tx did not write init.lua, so this attempt's backup is not needed.
        if (edit.backup_path) |path| deleteIfPresent(path) catch |err| traceStep("delete backup", err);
        return traced(.skipped, "init.lua changed while tx worked");
    }

    const next = try withRuleLine(a, edit.original);
    if (!std.mem.eql(u8, next, edit.original orelse "")) {
        try io_mod.writeFileAtomic(a, files.init_path, next);
        edit.init_written = true;
    }

    if (!edit.rex.check(edit.rex.ctx, files.init_path)) {
        rollback(edit);
        try markGaveUp(a, files, state);
        return traced(.rolled_back, "rex config check failed after the edit");
    }
    if (!edit.rex.reload(edit.rex.ctx)) {
        rollback(edit);
        return traced(.rolled_back, "rex config reload failed");
    }

    // A cancel at exit keeps the rule in place, as after a crash; the next start checks it.
    const verdict = (try waitForRecord(a, edit.rex, pid, isTrusted)) orelse {
        return traced(.none, "cancelled while Rex verified the rule");
    };
    var next_state = state;
    switch (verdict) {
        .trusted => {
            next_state.added = try withEntry(a, state.added, files.config_dir);
            if (edit.original == null and edit.init_written) {
                next_state.created_init = try withEntry(a, state.created_init, files.config_dir);
            }
            saveStateLogged(a, files.state_path, next_state);
            if (edit.init_written) return traced(.added, "rule added");
            return traced(.verified, "rule already in place");
        },
        .none => {
            rollback(edit);
            return traced(.rolled_back, "Rex gave no answer for tx after reload");
        },
        .no_rule, .other => {
            rollback(edit);
            try markGaveUp(a, files, state);
            return traced(.rolled_back, "record not trusted after reload");
        },
    }
}

/// Records that Rex did not trust tx's rule, so later starts skip this config folder.
fn markGaveUp(a: std.mem.Allocator, files: Files, state: State) !void {
    var next_state = state;
    next_state.gave_up = try withEntry(a, state.gave_up, files.config_dir);
    saveStateLogged(a, files.state_path, next_state);
}

/// Undoes the add path's changes. Each step is best effort: the run has already failed.
/// init.lua is not restored from the backup, because the person may have edited it
/// during the attempt. Only tx's line is taken out of the text that is there now.
/// When the file steps all work, the attempt's backup goes too. A failed reload is
/// only logged, so it does not keep the backup.
fn rollback(edit: *Edit) void {
    var files_restored = true;
    if (edit.init_written) {
        const tx_created_init = edit.original == null;
        removeOwnLine(edit.alloc, edit.files.init_path, tx_created_init) catch |err| {
            traceStep("remove our line", err);
            files_restored = false;
        };
    }
    if (edit.tx_lua_created and !deleteOwnTxLua(edit.alloc, edit.files.tx_lua_path, "delete tx.lua")) {
        files_restored = false;
    }
    if (!restoreTxLua(edit)) files_restored = false;
    _ = reloadRex(edit.rex, "rollback");
    if (files_restored) {
        if (edit.backup_path) |path| deleteIfPresent(path) catch |err| traceStep("delete backup", err);
    }
}

/// Takes tx's line out of init.lua as it is now. Leaves the file alone when the
/// line is gone or the file is no longer plain text. An emptied file is deleted
/// only when tx created it; the person's own empty file stays.
fn removeOwnLine(a: std.mem.Allocator, init_path: []const u8, tx_created_init: bool) !void {
    const bytes = switch (try readPlain(a, init_path, plan.max_init_bytes)) {
        .file => |file| file.bytes,
        else => {
            debug_trace.logf(trace_scope, "rollback left init.lua alone: it is no longer plain text", .{});
            return;
        },
    };
    if (plan.scanLine(bytes) != .ours) {
        debug_trace.logf(trace_scope, "rollback left init.lua alone: tx's line is not there", .{});
        return;
    }
    const buf = try a.alloc(u8, bytes.len);
    const next = plan.removeLine(bytes, buf);
    if (next.len == 0 and tx_created_init) return deleteIfPresent(init_path);
    try io_mod.writeFileAtomic(a, init_path, next);
}

fn removeRule(a: std.mem.Allocator, rex: Rex, files: Files, observed: Observed, state: State) Outcome {
    const original = observed.init.bytes orelse return traced(.skipped, "init.lua is not plain");
    return removeRuleEdits(a, rex, files, original, observed.tx_lua, state) catch |err| {
        return traced(.skipped, @errorName(err));
    };
}

/// An error before the write leaves init.lua as it was. After the write, tx's line
/// stays removed, so nothing is put back.
fn removeRuleEdits(
    a: std.mem.Allocator,
    rex: Rex,
    files: Files,
    original: []const u8,
    tx_lua: plan.TxLuaState,
    state: State,
) !Outcome {
    // The removal keeps its backup: only a rollback deletes one.
    _ = try writeBackup(a, files.state_dir, original);
    const unchanged = try initUnchanged(a, files.init_path, original);
    if (!unchanged) return traced(.skipped, "init.lua changed while tx worked");

    const buf = try a.alloc(u8, original.len);
    const removed = plan.removeLine(original, buf);
    if (removed.len == 0 and contains(state.created_init, files.config_dir)) {
        // tx created the file and our line was all of it, so the file goes back to
        // missing. There is no file left to check.
        try deleteIfPresent(files.init_path);
    } else {
        try io_mod.writeFileAtomic(a, files.init_path, removed);
        if (!rex.check(rex.ctx, files.init_path)) {
            debug_trace.logf(trace_scope, "rex config check failed after the removal, tx's line stays removed", .{});
        }
    }

    if (tx_lua == .ours) _ = deleteOwnTxLua(a, files.tx_lua_path, "delete tx.lua");
    _ = reloadRex(rex, "after the removal");
    var next_state = state;
    next_state.added = try withoutEntry(a, state.added, files.config_dir);
    next_state.created_init = try withoutEntry(a, state.created_init, files.config_dir);
    saveStateLogged(a, files.state_path, next_state);
    return traced(.removed, "rule removed");
}

/// The rule's text for init.lua: the require line on a new file, else our line added.
fn withRuleLine(a: std.mem.Allocator, original: ?[]const u8) ![]const u8 {
    const text = original orelse return plan.require_line ++ "\n";
    const buf = try a.alloc(u8, plan.addedLen(text));
    return plan.addLine(text, buf);
}

/// Writes tx.lua and returns the text it wrote.
fn writeTxLua(a: std.mem.Allocator, files: Files, paths: Paths) ![]const u8 {
    const buf = try a.alloc(u8, max_small_file_bytes);
    const text = plan.txLua(buf, paths.exe_path, paths.sessions_dir) orelse return error.TxLuaTooLarge;
    try io_mod.writeFileAtomic(a, files.tx_lua_path, text);
    return text;
}

/// Puts back the tx.lua text that tx replaced, but only while the file still holds
/// the text this attempt wrote. Any other change since then stays. Returns false
/// only when the restore write fails.
fn restoreTxLua(edit: *Edit) bool {
    if (!edit.tx_lua_replaced) return true;
    const path = edit.files.tx_lua_path;
    const now = readPlain(edit.alloc, path, max_small_file_bytes) catch |err| {
        traceStep("read tx.lua for restore", err);
        return true;
    };
    const holds_our_text = switch (now) {
        .file => |file| std.mem.eql(u8, file.bytes, edit.tx_lua_text),
        else => false,
    };
    if (!holds_our_text) {
        debug_trace.logf(trace_scope, "kept tx.lua: changed since tx wrote it", .{});
        return true;
    }
    // The same writer as writeTxLua, so tx.lua keeps the mode it had.
    io_mod.writeFileAtomic(edit.alloc, path, edit.tx_lua_prior) catch |err| {
        traceStep("restore tx.lua", err);
        return false;
    };
    edit.tx_lua_replaced = false;
    return true;
}

/// Copies init.lua's bytes to a new, private file and returns its path.
fn writeBackup(a: std.mem.Allocator, state_dir: []const u8, bytes: []const u8) ![]const u8 {
    return writeBackupAt(a, state_dir, bytes, io_mod.milliTimestamp());
}

/// Names the backup `init.lua.backup-<ms>`. A name already taken, such as by a
/// backup in the same millisecond, gets `-1`, `-2`, ... up to `max_backup_suffix`,
/// so a run never overwrites a backup.
fn writeBackupAt(a: std.mem.Allocator, state_dir: []const u8, bytes: []const u8, ms: i64) ![]const u8 {
    const io = io_mod.getIo();
    var suffix: usize = 0;
    while (suffix <= max_backup_suffix) : (suffix += 1) {
        const name = if (suffix == 0)
            try fmt_rt.allocPrint(a, "{s}{d}", .{ backup_name_prefix, ms })
        else
            try fmt_rt.allocPrint(a, "{s}{d}-{d}", .{ backup_name_prefix, ms, suffix });
        const path = try std.Io.Dir.path.join(a, &.{ state_dir, name });
        const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = private_file_mode }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        file.close(io);
        try io_mod.writeFileAtomic(a, path, bytes);
        return path;
    }
    return error.TooManyBackups;
}

/// Replaces a file that tx owns and keeps private. A missing file is first created
/// with mode 0o600, because the atomic write copies an existing file's mode. The
/// open never waits, and it never follows a link: a dangling link would otherwise
/// create a file at its target before the rename replaces the link. A FIFO or other
/// non-regular file fails here, before the rename.
fn writeReplacingPrivate(a: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    (try io_mod.openRegularFileForAppendAbsolute(path, .no_follow)).close(io_mod.getIo());
    try io_mod.writeFileAtomic(a, path, bytes);
}

/// Deletes tx.lua only while it is still tx's own. The person may have written
/// their own file over it since tx wrote or last read it. False when the delete failed.
fn deleteOwnTxLua(a: std.mem.Allocator, path: []const u8, step: []const u8) bool {
    const still_ours = (observeTxLua(a, path) catch .foreign) == .ours;
    if (!still_ours) {
        debug_trace.logf(trace_scope, "kept tx.lua: it is no longer tx's own step={s}", .{step});
        return true;
    }
    deleteIfPresent(path) catch |err| {
        traceStep(step, err);
        return false;
    };
    return true;
}

fn deleteIfPresent(path: []const u8) !void {
    std.Io.Dir.cwd().deleteFile(io_mod.getIo(), path) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
}

fn reloadRex(rex: Rex, why: []const u8) bool {
    const ok = rex.reload(rex.ctx);
    if (!ok) debug_trace.logf(trace_scope, "rex config reload failed why={s}", .{why});
    return ok;
}

fn traceStep(step: []const u8, err: anyerror) void {
    debug_trace.logf(trace_scope, "step failed step={s} error={s}", .{ step, @errorName(err) });
}

/// Traces the outcome and its reason. Never pass file contents or Rex's answer as a reason.
fn traced(outcome: Outcome, reason: []const u8) Outcome {
    debug_trace.logf(trace_scope, "outcome={s} reason={s}", .{ @tagName(outcome), reason });
    return outcome;
}

const testing = std.testing;
const user_line = "-- added by the user\n";
const foreign_tx_lua_text = "-- the person's own tx.lua\n";

const FakeRex = struct {
    pid: u32,
    /// Rex's answer about tx's record before and after a successful reload.
    before: plan.RecordState,
    after: plan.RecordState,
    check_mode: CheckMode = .always_ok,
    /// A user edit the next check makes to init.lua once it has read tx's line,
    /// or, for `append_line_before_edit`, while tx's line is not there yet.
    user_edit: UserEdit = .none,
    /// A path where the next check writes the person's own tx.lua, once.
    foreign_tx_lua_at: ?[]const u8 = null,
    /// The check call from which the person's file is written: the first one by default.
    foreign_tx_lua_on_check: usize = 1,
    null_answers: NullAnswers = .never,
    reload_ok: bool = true,
    /// Makes each pause after a successful reload report a cancel.
    pause_cancels_after_reload: bool = false,
    reloaded: bool = false,
    check_calls: usize = 0,
    reload_calls: usize = 0,
    pause_calls: usize = 0,

    const CheckMode = enum { always_ok, always_fail, fail_on_broken_text, fail_on_our_line, pass_first_check };
    const UserEdit = enum { none, append_line, append_line_before_edit, remove_our_line };
    /// When Rex gives no answer: never, always, or only after a successful reload.
    const NullAnswers = enum { never, always, after_reload };

    fn rex(self: *FakeRex) Rex {
        return .{
            .ctx = self,
            .records = recordsFn,
            .check = checkFn,
            .reload = reloadFn,
            .pause = pauseFn,
        };
    }

    fn from(ctx: *anyopaque) *FakeRex {
        return @ptrCast(@alignCast(ctx));
    }

    fn recordsFn(ctx: *anyopaque, out: []u8) ?[]const u8 {
        const self = from(ctx);
        const silent = switch (self.null_answers) {
            .never => false,
            .always => true,
            .after_reload => self.reloaded,
        };
        if (silent) return null;
        return answerJson(out, if (self.reloaded) self.after else self.before, self.pid);
    }

    fn checkFn(ctx: *anyopaque, init_path: []const u8) bool {
        const self = from(ctx);
        self.check_calls += 1;
        var buf: [16 * 1024]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io_mod.getIo(), init_path, &buf) catch return false;
        const verdict = switch (self.check_mode) {
            .always_ok => true,
            .always_fail => false,
            .fail_on_broken_text => std.mem.find(u8, text, "BROKEN") == null,
            .fail_on_our_line => std.mem.find(u8, text, plan.require_line) == null,
            .pass_first_check => self.check_calls == 1,
        };
        self.editDuringCheck(init_path, text);
        if (self.foreign_tx_lua_at) |path| {
            if (self.check_calls >= self.foreign_tx_lua_on_check) {
                writeTestFile(path, foreign_tx_lua_text) catch @panic("foreign tx.lua failed to write");
                self.foreign_tx_lua_at = null;
            }
        }
        return verdict;
    }

    /// Plays the user edit once, while the check runs. Most edits wait for a check
    /// that has read tx's line, so the verdict is about tx's text;
    /// `append_line_before_edit` plays in observe's check, before tx's edit.
    fn editDuringCheck(self: *FakeRex, init_path: []const u8, text: []const u8) void {
        if (self.user_edit == .none) return;
        const has_our_line = std.mem.find(u8, text, plan.require_line) != null;
        if (has_our_line == (self.user_edit == .append_line_before_edit)) return;
        var out: [16 * 1024]u8 = undefined;
        const edited: []const u8 = switch (self.user_edit) {
            .none => return,
            .append_line, .append_line_before_edit => fmt_rt.bufPrint(&out, "{s}{s}", .{ text, user_line }) catch @panic("user edit does not fit"),
            .remove_our_line => plan.removeLine(text, &out),
        };
        writeTestFile(init_path, edited) catch @panic("user edit failed to write");
        self.user_edit = .none;
    }

    fn reloadFn(ctx: *anyopaque) bool {
        const self = from(ctx);
        self.reload_calls += 1;
        if (!self.reload_ok) return false;
        self.reloaded = true;
        return true;
    }

    fn pauseFn(ctx: *anyopaque, _: u64) bool {
        const self = from(ctx);
        self.pause_calls += 1;
        return !(self.pause_cancels_after_reload and self.reloaded);
    }
};

fn answerJson(out: []u8, state: plan.RecordState, pid: u32) ?[]const u8 {
    const body = switch (state) {
        .none => return fmt_rt.bufPrint(out, "{{\"records\":[]}}", .{}) catch null,
        .trusted => "\"trusted\":true",
        .no_rule => "\"trusted\":false,\"untrusted_reason\":\"no_rule\"",
        .other => "\"trusted\":false,\"untrusted_reason\":\"command_changed\"",
    };
    return fmt_rt.bufPrint(out, "{{\"records\":[{{\"owner\":{{\"pid\":{d}}},{s}}}]}}", .{ pid, body }) catch null;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    paths: Paths,

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn alloc(self: *Fixture) std.mem.Allocator {
        return self.arena.allocator();
    }
};

fn writeTestFile(path: []const u8, bytes: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io_mod.getIo(), .{ .sub_path = path, .data = bytes });
}
