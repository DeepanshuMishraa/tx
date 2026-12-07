//! The trust file, `~/.fx/hooks-trust.json`: the folders the person trusted, the hook files they approved with a
//! hash of each file's hooks, and the hooks they disabled for a workspace. `decide` is the one rule that says whether
//! the hooks of one hook file run (`tests/tla/hooks/FolderTrust.tla` NoRepoHookInUntrustedFolder and
//! NoHookFromChangedFile).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");

const trust_file_name = "hooks-trust.json";
const max_file_bytes = 1024 * 1024;
/// The most entries each list in the trust file may hold.
pub const max_entries = 4096;
/// How many random temp names `save` tries before it gives up.
const temp_attempts = 32;
/// The mode of the trust file, its temp file, its lock file, and the run log: only the owner
/// reads or writes them.
const private_file_mode = 0o600;
/// The mode bits that let the group or others write a file. A trust file that has any of them
/// is refused, and a profile hook file that has any of them is ignored, because someone else
/// could change what runs or what is trusted.
pub const group_or_other_write = 0o022;

const Sha256 = std.crypto.hash.sha2.Sha256;
/// The SHA-256 of a hook file's hooks (`hooksSha256`).
pub const Hash = [Sha256.digest_length]u8;
/// A hash as hex text: two characters for each byte.
const hex_length = 2 * Sha256.digest_length;
pub const HashHex = [hex_length]u8;

/// `~/.fx/hooks-trust.json`, or under `$FX_HOME`. The caller owns the result.
pub fn path(alloc: std.mem.Allocator, home: []const u8) ![]u8 {
    return profile_paths.rootPath(alloc, home, &.{trust_file_name});
}

/// Who owns a hook file, which decides whether its hooks also need the folder's trust. A file in the workspace is
/// repo content: anyone who can commit to the repo writes it. The person's own files live in their profile and home.
pub const Owner = enum { person, repo };

pub fn ownerOf(layer: hooks.config.Layer) Owner {
    return switch (layer) {
        .project, .claude_project => .repo,
        .profile, .workspace, .claude_user => .person,
    };
}

/// Whether the hooks of one hook file run now: approved and unchanged, never approved (or in a folder the person did
/// not trust), or changed since the person approved them.
pub const FileState = enum { runs, waits_for_trust, changed };

/// What one approval is for: a hook file, and, for the hooks that the profile file keeps for one workspace, that
/// workspace. Both strings are borrowed.
pub const Source = struct { path: []const u8, workspace: ?[]const u8 = null };

/// One approved hook source and the hash of its hooks when the person approved it. Owns its strings.
pub const Approval = struct { path: []u8, workspace: ?[]u8, hooks_sha256: HashHex };

/// One hook the person disabled for one workspace. Both strings are owned.
pub const Disabled = struct { workspace: []u8, id: []u8 };

/// An entry an older fx wrote when it trusted one hook by a digest. fx no longer decides by it, and keeps it on save
/// so that the older fx still finds its own data (R3.5). Owns its strings.
const LegacyEntry = struct { digest: HashHex, label: []u8, identity: ?[]u8, by_agent: bool };

/// Everything the trust file holds. Owns its memory; free it with deinit.
pub const Store = struct {
    /// Real paths of the folders the person trusted.
    folders: collections.List([]u8) = .empty,
    approved: collections.List(Approval) = .empty,
    /// One entry per workspace and hook id.
    disabled: collections.List(Disabled) = .empty,
    legacy: collections.List(LegacyEntry) = .empty,

    pub fn deinit(self: *Store, alloc: std.mem.Allocator) void {
        for (self.folders.items) |folder| alloc.free(folder);
        self.folders.deinit(alloc);
        for (self.approved.items) |approval| freeApproval(alloc, approval);
        self.approved.deinit(alloc);
        for (self.disabled.items) |item| {
            alloc.free(item.workspace);
            alloc.free(item.id);
        }
        self.disabled.deinit(alloc);
        for (self.legacy.items) |entry| {
            alloc.free(entry.label);
            if (entry.identity) |text| alloc.free(text);
        }
        self.legacy.deinit(alloc);
        self.* = undefined;
    }

    pub fn isFolderTrusted(self: *const Store, folder: []const u8) bool {
        for (self.folders.items) |item| {
            if (std.mem.eql(u8, item, folder)) return true;
        }
        return false;
    }

    /// Records that the person trusted `folder`. Returns whether the store changed.
    pub fn trustFolder(self: *Store, alloc: std.mem.Allocator, folder: []const u8) std.mem.Allocator.Error!bool {
        if (self.isFolderTrusted(folder)) return false;
        const copy = try alloc.dupe(u8, folder);
        errdefer alloc.free(copy);
        try self.folders.append(alloc, copy);
        return true;
    }

    /// Forgets `folder` and the approvals of `repo_files`, the folder's own hook files. Returns whether the store changed.
    pub fn untrustFolder(self: *Store, alloc: std.mem.Allocator, folder: []const u8, repo_files: []const []const u8) bool {
        var changed = false;
        var index: usize = 0;
        while (index < self.folders.items.len) {
            if (std.mem.eql(u8, self.folders.items[index], folder)) {
                alloc.free(self.folders.orderedRemove(index));
                changed = true;
            } else index += 1;
        }
        for (repo_files) |file_path| {
            if (self.approvalIndex(.{ .path = file_path })) |found| {
                freeApproval(alloc, self.approved.orderedRemove(found));
                changed = true;
            }
        }
        return changed;
    }

    /// The hash the person approved for `source`, or null when they never approved it.
    pub fn approvalOf(self: *const Store, source: Source) ?HashHex {
        const index = self.approvalIndex(source) orelse return null;
        return self.approved.items[index].hooks_sha256;
    }

    /// Records `hooks_sha256` as the approved hash of `source`, in place of an earlier one. Returns whether the store
    /// changed.
    pub fn approve(self: *Store, alloc: std.mem.Allocator, source: Source, hooks_sha256: Hash) std.mem.Allocator.Error!bool {
        const text = hex(hooks_sha256);
        if (self.approvalIndex(source)) |index| {
            const entry = &self.approved.items[index];
            if (std.mem.eql(u8, &entry.hooks_sha256, &text)) return false;
            entry.hooks_sha256 = text;
            return true;
        }
        const path_copy = try alloc.dupe(u8, source.path);
        errdefer alloc.free(path_copy);
        const workspace_copy = if (source.workspace) |workspace| try alloc.dupe(u8, workspace) else null;
        errdefer if (workspace_copy) |copy| alloc.free(copy);
        try self.approved.append(alloc, .{ .path = path_copy, .workspace = workspace_copy, .hooks_sha256 = text });
        return true;
    }

    fn approvalIndex(self: *const Store, source: Source) ?usize {
        for (self.approved.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.path, source.path)) continue;
            if (!optionalEql(entry.workspace, source.workspace)) continue;
            return index;
        }
        return null;
    }

    /// Whether the person disabled hook `id` for `workspace_root`.
    pub fn isDisabled(self: *const Store, workspace_root: []const u8, id: []const u8) bool {
        return self.disabledIndex(workspace_root, id) != null;
    }

    /// Records or clears that the person disabled hook `id` for `workspace_root`. Recording it again keeps
    /// one entry, and clearing a hook that is not disabled does nothing.
    pub fn setDisabled(self: *Store, alloc: std.mem.Allocator, workspace_root: []const u8, id: []const u8, disabled: bool) std.mem.Allocator.Error!void {
        if (self.disabledIndex(workspace_root, id)) |index| {
            if (disabled) return;
            const removed = self.disabled.orderedRemove(index);
            alloc.free(removed.workspace);
            alloc.free(removed.id);
            return;
        }
        if (!disabled) return;
        const workspace = try alloc.dupe(u8, workspace_root);
        errdefer alloc.free(workspace);
        const hook_id = try alloc.dupe(u8, id);
        errdefer alloc.free(hook_id);
        try self.disabled.append(alloc, .{ .workspace = workspace, .id = hook_id });
    }

    fn disabledIndex(self: *const Store, workspace_root: []const u8, id: []const u8) ?usize {
        for (self.disabled.items, 0..) |item, index| {
            if (std.mem.eql(u8, item.workspace, workspace_root) and std.mem.eql(u8, item.id, id)) return index;
        }
        return null;
    }
};

fn freeApproval(alloc: std.mem.Allocator, approval: Approval) void {
    alloc.free(approval.path);
    if (approval.workspace) |workspace| alloc.free(workspace);
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    const left = a orelse return b == null;
    const right = b orelse return false;
    return std.mem.eql(u8, left, right);
}

/// Whether the hooks of one hook source run. A repo file's hooks need the folder's trust, and every file's hooks run
/// only while the hash the person approved is the hash of its hooks now. It reads nothing but its arguments, so every
/// check (at load, at each turn's refresh, and right before each hook starts) gives the same answer for the same facts.
pub fn decide(store: *const Store, owner: Owner, folder_trusted: bool, source: Source, hooks_sha256: Hash) FileState {
    if (owner == .repo and !folder_trusted) return .waits_for_trust;
    const approved = store.approvalOf(source) orelse return .waits_for_trust;
    const now = hex(hooks_sha256);
    return if (std.mem.eql(u8, &approved, &now)) .runs else .changed;
}

/// The hash of a hook file's hooks of `layer`: the id and the `hook.hash` of each, in file order. `hook.hash` leaves
/// the id out, since a hook with no id takes its id from it, so the id goes in here: `fx hook disable` names a hook by
/// its id, and a renamed hook must not slip past that. Each id is written after its length, so two hooks' ids cannot
/// run together. An edit elsewhere in the file, such as another setting in `.claude/settings.json`, leaves the hash as
/// it was, and any added, removed, renamed, or edited hook changes it.
pub fn hooksSha256(file_hooks: []const hooks.config.Hook, layer: hooks.config.Layer) Hash {
    var hasher = Sha256.init(.{});
    for (file_hooks) |*hook| {
        if (hook.layer != layer) continue;
        var id_len: [8]u8 = undefined;
        std.mem.writeInt(u64, &id_len, hook.id.len, .little);
        hasher.update(&id_len);
        hasher.update(hook.id);
        hasher.update(&hook.hash);
    }
    var out: Hash = undefined;
    hasher.final(&out);
    return out;
}

/// Why fx does not trust a folder as a whole: trusting the filesystem root, a parent of the home folder, or a folder
/// inside the profile would trust far more than one project.
pub const FolderRefusal = enum { filesystem_root, parent_of_home, inside_profile };

/// The refusal for `folder`, or null when the person may trust it. Every path is a real path; a trailing `/` is ignored.
pub fn folderRefusal(folder: []const u8, home: ?[]const u8, profile_root: ?[]const u8) ?FolderRefusal {
    const workspace = trimTrailingSlashes(folder);
    if (std.mem.eql(u8, workspace, "/")) return .filesystem_root;
    if (home) |home_path| {
        if (isStrictParent(workspace, trimTrailingSlashes(home_path))) return .parent_of_home;
    }
    if (profile_root) |profile| {
        if (isSameOrInside(trimTrailingSlashes(profile), workspace)) return .inside_profile;
    }
    return null;
}

/// `folderRefusal` with the home folder and the profile resolved to real paths, as the workspace root is.
pub fn resolvedFolderRefusal(alloc: std.mem.Allocator, folder: []const u8) std.mem.Allocator.Error!?FolderRefusal {
    const home = if (io_mod.homeDir()) |text| try realpathOrSelf(alloc, text) else null;
    defer if (home) |text| alloc.free(text);
    const raw_profile = (try profile_paths.activeRoot(alloc, home)) orelse return folderRefusal(folder, home, null);
    defer alloc.free(raw_profile);
    const profile = io_mod.realpathAlloc(alloc, raw_profile) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // A profile folder that does not exist yet resolves through its parent, so a symlinked home still matches.
        else => blk: {
            const parent = try realpathOrSelf(alloc, profile_paths.rootParent(home orelse ""));
            defer alloc.free(parent);
            break :blk try std.Io.Dir.path.join(alloc, &.{ parent, profile_paths.rootName() });
        },
    };
    defer alloc.free(profile);
    return folderRefusal(folder, home, profile);
}

fn realpathOrSelf(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    return io_mod.realpathAlloc(alloc, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => alloc.dupe(u8, text),
    };
}

fn trimTrailingSlashes(text: []const u8) []const u8 {
    if (text.len == 0) return "";
    const trimmed = std.mem.trimEnd(u8, text, "/");
    return if (trimmed.len == 0) "/" else trimmed;
}

fn isSameOrInside(root: []const u8, candidate: []const u8) bool {
    if (root.len == 0 or candidate.len == 0) return false;
    if (std.mem.eql(u8, root, "/")) return candidate[0] == '/';
    if (std.mem.eql(u8, root, candidate)) return true;
    return candidate.len > root.len and std.mem.startsWith(u8, candidate, root) and candidate[root.len] == '/';
}

fn isStrictParent(parent: []const u8, child: []const u8) bool {
    if (std.mem.eql(u8, parent, child)) return false;
    return isSameOrInside(parent, child);
}

pub const LoadError = std.mem.Allocator.Error || error{ TrustFileUnsafe, TrustFileNotRegular, TrustFileInvalid, TrustFileUnreadable };

/// An open regular file, and the stat fx took of it after the open.
const OpenedRegular = struct { file: std.Io.File, stat: std.Io.File.Stat };

/// Why `openRegular` gave no file: the path is missing, is not a regular file, changed between
/// its stat and its open, or could not be read.
const OpenRegularError = error{ FileNotFound, NotRegular, Changed, Unreadable };

/// Opens `file_path` only when it is a regular file, and never waits on a FIFO, device, or
/// socket: a plain open of a FIFO that no writer has opened waits forever (review 6a, 6c).
/// fx stats the path and refuses anything that is not a regular file. The shared open
/// (`io_mod.openExistingReadOnlyRegularFile`) opens with O_NONBLOCK and checks the descriptor's
/// kind, so a path swapped for a FIFO after the stat opens at once. This adds the inode check:
/// a file swapped in between is refused, not read. The caller closes the file.
fn openRegular(file_path: []const u8) OpenRegularError!OpenedRegular {
    const io = io_mod.getIo();
    const before = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.Unreadable,
    };
    if (before.kind != .file) return error.NotRegular;

    // A symlink at the path is followed, as this open has always done.
    const file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), file_path, .follow) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        error.DurablePathUnsafe => return error.NotRegular,
        else => return error.Unreadable,
    };
    errdefer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.inode != before.inode) return error.Changed;
    return .{ .file = file, .stat = stat };
}

/// The refusal for a file that `openRegular` did not open, or null for a missing file, which is an
/// empty store. A file that changed while fx opened it is unreadable, not group-writable.
fn openRefusal(file_path: []const u8, err: OpenRegularError) ?LoadError {
    switch (err) {
        error.FileNotFound => return null,
        error.NotRegular => {
            debug_trace.logf("hooks", "refused to read {s}: it is not a regular file", .{file_path});
            return error.TrustFileNotRegular;
        },
        error.Changed => {
            debug_trace.logf("hooks", "refused to read {s}: it changed while fx opened it", .{file_path});
            return error.TrustFileUnreadable;
        },
        error.Unreadable => return error.TrustFileUnreadable,
    }
}

/// Reads the trust file. A missing file is an empty store. A file that group or others can
/// write is refused (TrustFileUnsafe), so another account cannot add trust. A file that
/// changes while fx opens it, or that cannot be read, is unreadable (TrustFileUnreadable).
/// A path that is not a regular file, such as a FIFO or a folder, is refused
/// (TrustFileNotRegular) without a read, so it never blocks fx.
pub fn load(alloc: std.mem.Allocator, file_path: []const u8) LoadError!Store {
    const opened = openRegular(file_path) catch |err| {
        const refusal = openRefusal(file_path, err) orelse return Store{};
        return refusal;
    };
    const io = io_mod.getIo();
    var file = opened.file;
    defer file.close(io);
    const stat = opened.stat;

    if (stat.permissions.toMode() & group_or_other_write != 0) {
        debug_trace.logf("hooks", "refused to read {s}: group or others can write it", .{file_path});
        return error.TrustFileUnsafe;
    }
    if (stat.size > max_file_bytes) return error.TrustFileInvalid;

    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch return error.TrustFileUnreadable;
    defer alloc.free(bytes);
    return parse(alloc, bytes);
}

/// Reads the bytes of a trust file into a store. Bytes that are not a trust file fx wrote are TrustFileInvalid.
pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) (std.mem.Allocator.Error || error{TrustFileInvalid})!Store {
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.TrustFileInvalid,
    };
    defer parsed.deinit();

    if (parsed.value != .object) return error.TrustFileInvalid;
    const root = parsed.value.object;
    const version = root.get("version") orelse return error.TrustFileInvalid;
    if (version != .integer or version.integer != 1) return error.TrustFileInvalid;

    var store = Store{};
    errdefer store.deinit(alloc);
    // Each list is optional: a file from before folder trust has no `folders` or `approved`, and one from before
    // disabled hooks has no `disabled`.
    if (try listOf(root, "trusted")) |items| for (items) |item| try readLegacyEntry(alloc, &store, item);
    if (try listOf(root, "folders")) |items| for (items) |item| {
        if (item != .string or item.string.len == 0) return error.TrustFileInvalid;
        _ = try store.trustFolder(alloc, item.string);
    };
    if (try listOf(root, "approved")) |items| for (items) |item| try readApproval(alloc, &store, item);
    if (try listOf(root, "disabled")) |items| for (items) |item| {
        if (item != .object) return error.TrustFileInvalid;
        const workspace = try stringField(item, "workspace");
        const id = try stringField(item, "id");
        try store.setDisabled(alloc, workspace, id, true);
    };
    return store;
}

/// The items of the list at `key`, or null when the file has none. A list of the wrong shape or past the cap is invalid.
fn listOf(root: std.json.ObjectMap, key: []const u8) error{TrustFileInvalid}!?[]const std.json.Value {
    const value = root.get(key) orelse return null;
    if (value != .array) return error.TrustFileInvalid;
    if (value.array.items.len > max_entries) return error.TrustFileInvalid;
    return value.array.items;
}

fn stringField(item: std.json.Value, key: []const u8) error{TrustFileInvalid}![]const u8 {
    const value = item.object.get(key) orelse return error.TrustFileInvalid;
    if (value != .string) return error.TrustFileInvalid;
    return value.string;
}

fn hashField(item: std.json.Value, key: []const u8) error{TrustFileInvalid}!HashHex {
    const text = try stringField(item, key);
    var bytes: Hash = undefined;
    if (!parseHex(text, &bytes)) return error.TrustFileInvalid;
    return hex(bytes);
}

fn readLegacyEntry(alloc: std.mem.Allocator, store: *Store, item: std.json.Value) (std.mem.Allocator.Error || error{TrustFileInvalid})!void {
    if (item != .object) return error.TrustFileInvalid;
    const digest = try hashField(item, "digest");
    const label = try stringField(item, "label");
    var identity: ?[]const u8 = null;
    if (item.object.get("identity")) |value| {
        if (value != .string) return error.TrustFileInvalid;
        identity = value.string;
    }
    var by_agent = false;
    if (item.object.get("by")) |value| {
        if (value != .string or !std.mem.eql(u8, value.string, "agent")) return error.TrustFileInvalid;
        by_agent = true;
    }
    const label_copy = try alloc.dupe(u8, label);
    errdefer alloc.free(label_copy);
    const identity_copy = if (identity) |text| try alloc.dupe(u8, text) else null;
    errdefer if (identity_copy) |text| alloc.free(text);
    try store.legacy.append(alloc, .{ .digest = digest, .label = label_copy, .identity = identity_copy, .by_agent = by_agent });
}

fn readApproval(alloc: std.mem.Allocator, store: *Store, item: std.json.Value) (std.mem.Allocator.Error || error{TrustFileInvalid})!void {
    if (item != .object) return error.TrustFileInvalid;
    const file_path = try stringField(item, "path");
    if (file_path.len == 0) return error.TrustFileInvalid;
    const text = try hashField(item, "hooks_sha256");
    var workspace: ?[]const u8 = null;
    if (item.object.get("workspace")) |value| {
        if (value != .string) return error.TrustFileInvalid;
        workspace = value.string;
    }
    var bytes: Hash = undefined;
    _ = parseHex(&text, &bytes);
    _ = try store.approve(alloc, .{ .path = file_path, .workspace = workspace }, bytes);
}

/// A held write lock on a trust file or a run log, from `lockWriters`. `release` ends it.
pub const WriteLock = struct {
    file: std.Io.File,

    pub fn release(self: WriteLock) void {
        self.file.close(io_mod.getIo());
    }
};

/// How long `lockWriters` waits between two tries for the lock.
const lock_retry_ms = 10;

/// Takes the exclusive lock that every writer of `file_path` holds from its read or
/// check through its rewrite, so two fx processes never lose each other's change or
/// rotate a log at once. The lock is the sibling `<file_path>.lock`, which is never
/// renamed. Readers take no lock, because a rename replaces the whole file.
///
/// It tries without blocking every `lock_retry_ms`, for up to `wait_ms`. When the lock is
/// still held then, it returns `error.TrustFileBusy`, so no caller waits on another
/// process for longer than it chose. A `wait_ms` of 0 makes exactly one try and no sleep:
/// the first failed try is already at the deadline.
///
/// The lock file must be a regular file. A FIFO or another special file fails with
/// `error.DurablePathUnsafe` at once, because the open never waits on it.
pub fn lockWriters(alloc: std.mem.Allocator, file_path: []const u8, wait_ms: u32) !WriteLock {
    const io = io_mod.getIo();
    if (std.Io.Dir.path.dirname(file_path)) |folder| {
        try std.Io.Dir.cwd().createDirPath(io, folder);
    }
    const lock_path = try fmt_rt.allocPrint(alloc, "{s}.lock", .{file_path});
    defer alloc.free(lock_path);
    const deadline = std.Io.Clock.awake.now(io).toMilliseconds() + @as(i64, wait_ms);
    while (true) {
        var file = try io_mod.openRegularFileForAppendAbsolute(lock_path, .follow);
        const locked = file.tryLock(io, .exclusive) catch |err| {
            file.close(io);
            return err;
        };
        if (locked) return .{ .file = file };
        file.close(io);
        if (std.Io.Clock.awake.now(io).toMilliseconds() >= deadline) return error.TrustFileBusy;
        // Another process holds this lock, so retry until the deadline.
        io_mod.sleep(lock_retry_ms * std.time.ns_per_ms);
    }
}

/// The temp file `save` writes first: a `<file_path>.tmp.<16 hex digits>` with a random name.
/// Each name is created exclusively, so a file or link planted at a name is skipped, never
/// written through. The names are random, so leftovers from interrupted saves never block one.
const Temp = struct { name: []u8, file: std.Io.File };

fn createTemp(alloc: std.mem.Allocator, io: std.Io, file_path: []const u8) !Temp {
    var attempt: usize = 0;
    while (attempt < temp_attempts) : (attempt += 1) {
        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const suffix = std.fmt.bytesToHex(random_bytes, .lower);
        const name = try fmt_rt.allocPrint(alloc, "{s}.tmp.{s}", .{ file_path, suffix });
        if (std.Io.Dir.createFileAbsolute(io, name, .{
            .exclusive = true,
            .permissions = std.Io.File.Permissions.fromMode(private_file_mode),
        })) |file| {
            return .{ .name = name, .file = file };
        } else |err| {
            alloc.free(name);
            if (err != error.PathAlreadyExists) return err;
        }
    }
    // A Zig error carries no text, so the folder goes to the debug trace; the caller shows the error name.
    const folder = std.Io.Dir.path.dirname(file_path) orelse file_path;
    debug_trace.logf("hooks", "could not save the trust file: no free temp name in {s} after {d} tries", .{ folder, temp_attempts });
    return error.NoFreeTempName;
}

/// Writes the store to a temp file with mode 0600 in the same folder, syncs it,
/// and renames it over `file_path`. The caller holds `lockWriters` for `file_path`.
pub fn save(alloc: std.mem.Allocator, file_path: []const u8, store: *const Store) !void {
    const io = io_mod.getIo();

    if (std.Io.Dir.path.dirname(file_path)) |folder| {
        try std.Io.Dir.cwd().createDirPath(io, folder);
    }

    const text = try render(alloc, store);
    defer alloc.free(text);

    const temp = try createTemp(alloc, io, file_path);
    defer alloc.free(temp.name);

    var cleanup = true;
    // Runs only when the rename did not. A temp file that a failed delete leaves behind is skipped by the next createTemp.
    defer if (cleanup) std.Io.Dir.deleteFileAbsolute(io, temp.name) catch {};

    {
        var file = temp.file;
        defer file.close(io);
        try file.writeStreamingAll(io, text);
        try file.sync(io);
    }

    try std.Io.Dir.renameAbsolute(temp.name, file_path, io);
    cleanup = false;
}

/// The store as the JSON text `save` writes. The caller owns the result.
pub fn render(alloc: std.mem.Allocator, store: *const Store) std.mem.Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer, .options = .{} };
    writeStore(&json, store) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return try out.toOwnedSlice();
}

fn writeStore(json: *std.json.Stringify, store: *const Store) std.Io.Writer.Error!void {
    try json.beginObject();
    try json.objectField("version");
    try json.write(@as(i64, 1));
    // An older fx requires this list, so it is always written, with the entries that fx read.
    try json.objectField("trusted");
    try json.beginArray();
    for (store.legacy.items) |entry| {
        try json.beginObject();
        try json.objectField("digest");
        try json.write(&entry.digest);
        try json.objectField("label");
        try json.write(entry.label);
        if (entry.identity) |identity| {
            try json.objectField("identity");
            try json.write(identity);
        }
        if (entry.by_agent) {
            try json.objectField("by");
            try json.write("agent");
        }
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("folders");
    try json.beginArray();
    for (store.folders.items) |folder| try json.write(folder);
    try json.endArray();
    try json.objectField("approved");
    try json.beginArray();
    for (store.approved.items) |approval| {
        try json.beginObject();
        try json.objectField("path");
        try json.write(approval.path);
        if (approval.workspace) |workspace| {
            try json.objectField("workspace");
            try json.write(workspace);
        }
        try json.objectField("hooks_sha256");
        try json.write(&approval.hooks_sha256);
        try json.endObject();
    }
    try json.endArray();
    try json.objectField("disabled");
    try json.beginArray();
    for (store.disabled.items) |item| {
        try json.beginObject();
        try json.objectField("workspace");
        try json.write(item.workspace);
        try json.objectField("id");
        try json.write(item.id);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn parseHex(text: []const u8, out: *Hash) bool {
    if (text.len != hex_length) return false;
    var index: usize = 0;
    while (index < Sha256.digest_length) : (index += 1) {
        const high = hexDigit(text[index * 2]) orelse return false;
        const low = hexDigit(text[index * 2 + 1]) orelse return false;
        out[index] = (high << 4) | low;
    }
    return true;
}

fn hexDigit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Whether `ai_agent`, the value of the AI_AGENT variable, means the caller is
/// fx's own agent, which may not give or take back trust.
pub fn refusedForAgent(ai_agent: ?[]const u8) bool {
    const value = ai_agent orelse return false;
    return std.mem.eql(u8, value, "fx");
}

/// Lowercase hex of a hash.
pub fn hex(value: Hash) HashHex {
    return std.fmt.bytesToHex(value, .lower);
}

/// A temp folder and the trust file path inside it, for one test.
const Fixture = struct {
    tmp: std.testing.TmpDir,
    file_path: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        return .{ .tmp = tmp, .file_path = try std.Io.Dir.path.join(alloc, &.{ root, trust_file_name }) };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.file_path);
        self.tmp.cleanup();
    }
};
