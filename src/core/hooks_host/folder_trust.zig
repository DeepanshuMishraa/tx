//! The one step that trusts a folder's hooks: what it would turn on (`review`), recording exactly that (`apply`), and
//! taking a folder's trust back (`untrust`). `tx hook trust` and the TUI's `/trust` both call it, so the two record the
//! same thing (R1.4). The step lists every hook it turns on, and `apply` refuses when a listed file's hooks changed in
//! between, so the person trusts only what they were shown.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const loader = @import("loader.zig");
const command_lex = @import("../shell_command/command_lex.zig");
const text_utils = @import("../shared/text_utils.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// How long the step waits for another tx process to release the trust file. Past it, the step says the file is busy
/// and changes nothing.
pub const trust_lock_wait_ms: u32 = 3000;

/// One hook as the step lists it. Strings are owned by the review's arena.
pub const ListedHook = struct {
    id: []const u8,
    event: []const u8,
    /// Empty when the hook has no matcher.
    matcher: []const u8,
    command: []const u8,
};

/// One hook source the step approves, with every hook it holds. Strings are owned by the review's arena.
pub const ListedFile = struct {
    hook_file: loader.HookFile,
    /// The file's name as the person reads it (`loader.shownName`).
    shown: []const u8,
    hooks: []const ListedHook,
};

/// What one trust step would turn on in one workspace. Owns its memory; free it with deinit.
pub const Review = struct {
    arena: std.heap.ArenaAllocator,
    workspace_root: []const u8,
    /// Set when the folder itself must be recorded: it has repo hook files and the person has not trusted it.
    trust_folder: bool = false,
    /// The sources whose hooks do not run now, in file order: each must be approved with the hash listed here.
    files: []const ListedFile = &.{},
    /// Set when tx does not trust this folder as a whole. Then the step lists and records nothing.
    refusal: ?trust.FolderRefusal = null,
    /// Set when the trust file was refused. Then the step records nothing until the person fixes it.
    trust_refused: bool = false,

    pub fn deinit(self: *Review) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn isEmpty(self: *const Review) bool {
        return !self.trust_folder and self.files.len == 0;
    }
};

/// The command line a hook runs: the shell text, or the argv items joined by spaces, each quoted as a shell would
/// need it, so the list shows exactly what runs (R4.6). Allocated with `arena`, or borrowed from `command`.
pub fn commandText(arena: std.mem.Allocator, command: hooks.config.Command) std.mem.Allocator.Error![]const u8 {
    return switch (command) {
        .shell => |text| text,
        .argv => |items| blk: {
            var out: std.ArrayList(u8) = .empty;
            for (items, 0..) |item, index| {
                if (index > 0) try out.append(arena, ' ');
                try out.appendSlice(arena, try command_lex.quoteWord(arena, item));
            }
            break :blk out.items;
        },
    };
}

/// Reads the workspace's hook files and lists what one trust step turns on. The caller frees the review.
pub fn review(gpa: std.mem.Allocator, paths: loader.Paths) std.mem.Allocator.Error!Review {
    var result: Review = .{ .arena = .init(gpa), .workspace_root = &.{} };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();
    result.workspace_root = try arena.dupe(u8, paths.workspace_root);

    var snapshot = try loader.load(gpa, paths);
    defer snapshot.deinit(gpa);
    result.trust_refused = snapshot.trust_refused;
    result.refusal = try trust.resolvedFolderRefusal(arena, paths.workspace_root);
    if (result.trust_refused or result.refusal != null) return result;

    var files: collections.List(ListedFile) = .empty;
    var has_repo_file = false;
    for (snapshot.hook_files) |hook_file| {
        if (hook_file.owner() == .repo) has_repo_file = true;
        if (hook_file.state == .runs) continue;
        try files.append(arena, try listFile(arena, &snapshot, hook_file));
    }
    result.files = files.items;
    result.trust_folder = has_repo_file and !snapshot.folder_trusted;
    return result;
}

/// A copy of one source and its hooks, in `arena`.
fn listFile(arena: std.mem.Allocator, snapshot: *const loader.Snapshot, hook_file: loader.HookFile) std.mem.Allocator.Error!ListedFile {
    var copy = hook_file;
    copy.path = try arena.dupe(u8, hook_file.path);
    var listed: collections.List(ListedHook) = .empty;
    for (snapshot.files[hook_file.file_index].hooks) |*hook| {
        if (hook.layer != hook_file.layer) continue;
        try listed.append(arena, .{
            .id = try arena.dupe(u8, hook.id),
            .event = hook.event.fileName(),
            .matcher = try arena.dupe(u8, hook.matcher_text),
            .command = try arena.dupe(u8, try commandText(arena, hook.command)),
        });
    }
    return .{
        .hook_file = copy,
        .shown = try arena.dupe(u8, try loader.shownName(arena, hook_file.path, snapshot.workspace_root)),
        .hooks = listed.items,
    };
}

/// Neither step asks who runs it: each caller refuses tx's own agent (`AI_AGENT=tx`, `trust.refusedForAgent`) at its
/// own entry, before it reads a hook file, so each path has one check.
pub const ApplyError = std.mem.Allocator.Error || error{
    /// tx does not trust this folder as a whole, or the trust file was refused.
    TrustRefused,
    /// Another tx process held the trust file past `trust_lock_wait_ms`.
    TrustFileBusy,
    /// A listed file's hooks are not what the review listed any more.
    HooksChanged,
    /// The trust file could not be locked or saved; the trace names why.
    TrustFileNotSaved,
};

/// Records what `listed` lists: the folder, when it must be, and each listed source with the hash it was listed with.
/// Each file is read again first, under the trust file's lock, and a file whose hooks changed since the review refuses
/// the whole step (`tests/tla/hooks/FolderTrust.tla` NoHookFromChangedFile). Returns whether the trust file changed.
pub fn apply(gpa: std.mem.Allocator, home: []const u8, listed: *const Review) ApplyError!bool {
    if (listed.refusal != null or listed.trust_refused) return error.TrustRefused;
    const trust_file = try trust.path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);

    for (listed.files) |file| {
        const hook_file = file.hook_file;
        const now = (try loader.hooksSha256Now(gpa, hook_file.path, hook_file.file_layer, hook_file.layer, listed.workspace_root)) orelse return error.HooksChanged;
        if (!std.mem.eql(u8, &now, &hook_file.hooks_sha256)) return error.HooksChanged;
    }
    var changed = false;
    if (listed.trust_folder and try store.trustFolder(gpa, listed.workspace_root)) changed = true;
    for (listed.files) |file| {
        if (try store.approve(gpa, file.hook_file.source(listed.workspace_root), file.hook_file.hooks_sha256)) changed = true;
    }
    if (changed) try saveStore(gpa, trust_file, &store);
    return changed;
}

/// Takes back the trust of `workspace_root`: forgets the folder and the approvals of its own hook files. The person's
/// own files keep their approvals. Returns whether the trust file changed.
pub fn untrust(gpa: std.mem.Allocator, home: []const u8, workspace_root: []const u8) ApplyError!bool {
    const trust_file = try trust.path(gpa, home);
    defer gpa.free(trust_file);
    const lock = try lockTrustFile(gpa, trust_file);
    defer lock.release();
    var store = try loadForChange(gpa, trust_file);
    defer store.deinit(gpa);

    var repo_files: [loader.repo_hook_files.len][]u8 = undefined;
    var made: usize = 0;
    defer for (repo_files[0..made]) |file_path| gpa.free(file_path);
    for (loader.repo_hook_files) |relative| {
        repo_files[made] = try std.Io.Dir.path.join(gpa, &.{ workspace_root, relative });
        made += 1;
    }
    const changed = store.untrustFolder(gpa, workspace_root, &repo_files);
    if (changed) try saveStore(gpa, trust_file, &store);
    return changed;
}

fn lockTrustFile(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!trust.WriteLock {
    return trust.lockWriters(gpa, trust_file, trust_lock_wait_ms) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TrustFileBusy => error.TrustFileBusy,
        else => {
            traceNotSaved("lock", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn loadForChange(gpa: std.mem.Allocator, trust_file: []const u8) ApplyError!trust.Store {
    return trust.load(gpa, trust_file) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.TrustRefused,
    };
}

fn saveStore(gpa: std.mem.Allocator, trust_file: []const u8, store: *const trust.Store) ApplyError!void {
    trust.save(gpa, trust_file, store) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            traceNotSaved("save", err);
            return error.TrustFileNotSaved;
        },
    };
}

fn traceNotSaved(step: []const u8, err: anyerror) void {
    debug_trace.logf("hooks", "the trust step could not {s} the trust file: {s}", .{ step, @errorName(err) });
}

/// Writes each listed source and its hooks, one hook to a line with its id first, as `/trust` and `tx hook trust`
/// print them. The id is what `tx hook disable` names, so a renamed hook shows its new id here:
///
///     .tx/hooks.json
///       guard  PreToolUse shell: ./guard.sh
///
/// Text from the files is made terminal-safe (R4.6).
pub fn writeListing(writer: *std.Io.Writer, files: []const ListedFile) std.Io.Writer.Error!void {
    for (files) |file| {
        try writer.print("  {f}\n", .{text_utils.terminalSafe(file.shown)});
        for (file.hooks) |hook| {
            try writer.print("    {f}  {s}", .{ text_utils.terminalSafe(hook.id), hook.event });
            if (hook.matcher.len > 0) try writer.print(" {f}", .{text_utils.terminalSafe(hook.matcher)});
            try writer.print(": {f}\n", .{text_utils.terminalSafe(hook.command)});
        }
    }
}

/// The words for a folder tx does not trust as a whole.
pub fn refusalText(refusal: trust.FolderRefusal) []const u8 {
    return switch (refusal) {
        .filesystem_root => "tx doesn't trust the filesystem root as a whole.",
        .parent_of_home => "tx doesn't trust a folder that holds your home folder as a whole.",
        .inside_profile => "tx doesn't trust a folder inside its profile as a whole.",
    };
}
