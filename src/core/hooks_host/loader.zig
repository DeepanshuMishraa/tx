//! Reads every hook file for one workspace into a snapshot, decides for each file whether its hooks run
//! (`trust.decide`), and tells whether any file it read has changed since.

const std = @import("std");
const collections = @import("../shared/collections.zig");
const hooks = @import("../../hooks/hooks.zig");
const trust = @import("trust.zig");
const io_mod = @import("../shared/io.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const debug_trace = @import("../shared/debug_trace.zig");

const max_file_bytes = 1024 * 1024;

/// The repo's own hook files, relative to the workspace root. Their hooks need the folder's trust, and
/// `tx hook untrust` forgets their approvals.
const project_hook_file = ".tx/hooks.json";
const claude_project_files = [_][]const u8{ ".claude/settings.json", ".claude/settings.local.json" };
pub const repo_hook_files = [_][]const u8{project_hook_file} ++ claude_project_files;

/// Where to look. Borrowed for one call.
pub const Paths = struct {
    /// The user's home, or null when tx has none; then only the project file loads and nothing is trusted.
    home: ?[]const u8,
    workspace_root: []const u8,
};

/// What tx saw of one file, so a later check can tell whether it changed.
pub const Stamp = union(enum) {
    missing,
    present: struct { size: u64, mtime: i96, ctime: i96, inode: u64 },
};

/// One file the snapshot depends on. Owns `path`.
const Watched = struct { path: []u8, stamp: Stamp };

/// One problem tx found while loading. Owns its strings.
pub const Problem = struct { path: []u8, where: []u8, message: []u8 };

/// One hook source: the hooks that one file gives one layer. The profile file can be two sources, its own hooks and
/// the hooks it keeps for this workspace, so the person approves each one once. `path` is borrowed from the snapshot.
pub const HookFile = struct {
    path: []const u8,
    /// Index into `Snapshot.files`.
    file_index: usize,
    /// The layer the file is read as, which says how to parse it again.
    file_layer: hooks.config.Layer,
    /// The layer of this source's hooks: `file_layer`, or `workspace` for the profile file's hooks for this workspace.
    layer: hooks.config.Layer,
    hooks_sha256: trust.Hash,
    state: trust.FileState,

    pub fn owner(self: HookFile) trust.Owner {
        return trust.ownerOf(self.layer);
    }

    /// What the person's approval of this source is keyed by. Borrows from `self` and `workspace_root`.
    pub fn source(self: HookFile, workspace_root: []const u8) trust.Source {
        return .{ .path = self.path, .workspace = if (self.layer == .workspace) workspace_root else null };
    }
};

/// Everything tx read for one workspace. Owns its memory; free it with deinit.
pub const Snapshot = struct {
    /// The parsed files, in run order.
    files: []hooks.config.File = &.{},
    /// Every hook that may run, in run order, pointing into `files`.
    hooks: []*const hooks.config.Hook = &.{},
    /// Every hook source, in file order.
    hook_files: []HookFile = &.{},
    /// Parallel to `hooks`: the index in `hook_files` of each hook's source.
    hook_file_of: []usize = &.{},
    /// Parallel to `hooks`: whether the person disabled the hook for this workspace. A disabled hook never runs.
    disabled: []bool = &.{},
    /// Parallel to `hooks`: the path of the file each hook came from (borrowed from `watched`).
    sources: [][]const u8 = &.{},
    problems: []Problem = &.{},
    watched: []Watched = &.{},
    /// The workspace and home the files were read from. The check before each run reads the files again from them.
    workspace_root: []u8 = &.{},
    home: ?[]u8 = null,
    claude_settings: bool = false,
    /// Whether the person trusted this workspace's folder, so its repo files' hooks may run.
    folder_trusted: bool = false,
    /// Set when the trust file was refused. No hook runs then, whatever the trust rule or the disabled list.
    trust_refused: bool = false,

    /// Whether hook `index`'s source runs, waits for trust, or changed since the person approved it.
    pub fn stateOf(self: *const Snapshot, index: usize) trust.FileState {
        return self.hook_files[self.hook_file_of[index]].state;
    }

    pub fn deinit(self: *Snapshot, alloc: std.mem.Allocator) void {
        for (self.files) |*file| file.deinit(alloc);
        if (self.files.len > 0) alloc.free(self.files);
        if (self.hooks.len > 0) alloc.free(self.hooks);
        if (self.hook_files.len > 0) alloc.free(self.hook_files);
        if (self.hook_file_of.len > 0) alloc.free(self.hook_file_of);
        if (self.disabled.len > 0) alloc.free(self.disabled);
        if (self.workspace_root.len > 0) alloc.free(self.workspace_root);
        if (self.home) |text| alloc.free(text);
        if (self.sources.len > 0) alloc.free(self.sources);
        for (self.problems) |problem| {
            alloc.free(problem.path);
            alloc.free(problem.where);
            alloc.free(problem.message);
        }
        if (self.problems.len > 0) alloc.free(self.problems);
        for (self.watched) |entry| alloc.free(entry.path);
        if (self.watched.len > 0) alloc.free(self.watched);
        self.* = undefined;
    }

    /// The hooks to run. With `trust_required`, the hooks whose source runs, and those whose approved source changed,
    /// so the check right before each start can deny for them (`Runtime` TrustGate); a hook that waits for trust is
    /// left out. Otherwise all, as a person's `tx hook test` runs them. A refused trust file or a disabled hook runs
    /// nothing either way.
    /// The caller frees the returned slice (not the hooks).
    pub fn runnable(self: *const Snapshot, alloc: std.mem.Allocator, trust_required: bool) std.mem.Allocator.Error![]*const hooks.config.Hook {
        var list: collections.List(*const hooks.config.Hook) = .empty;
        errdefer list.deinit(alloc);
        for (self.hooks, 0..) |hook, index| {
            if (self.trust_refused or self.disabled[index]) continue;
            if (trust_required and self.stateOf(index) == .waits_for_trust) continue;
            try list.append(alloc, hook);
        }
        return list.toOwnedSlice(alloc);
    }

    /// How many enabled hooks are in `state`. Zero when the trust file was refused, since then nothing waits on trust.
    pub fn countInState(self: *const Snapshot, state: trust.FileState) usize {
        if (self.trust_refused) return 0;
        var count: usize = 0;
        for (self.disabled, 0..) |is_disabled, index| {
            if (!is_disabled and self.stateOf(index) == state) count += 1;
        }
        return count;
    }

    /// How many hooks the person disabled for this workspace.
    pub fn disabledCount(self: *const Snapshot) usize {
        var count: usize = 0;
        for (self.disabled) |is_disabled| {
            if (is_disabled) count += 1;
        }
        return count;
    }
};

/// How tx parses a file it reads as `file_layer`. The load and the check before each run parse the same way.
fn parseOptions(file_layer: hooks.config.Layer, workspace_root: []const u8) hooks.config.ParseOptions {
    return switch (file_layer) {
        .profile, .workspace => .{ .layer = .profile, .workspace_root = workspace_root },
        .project => .{ .layer = .project },
        .claude_user, .claude_project => .{ .layer = file_layer, .report_unknown_keys = false },
    };
}

/// Whether `a` and `b` name one file: equal strings, or paths that resolve to the same real path, as a symlink
/// makes them. A path that cannot be resolved names no file another path can share, so it is not the same.
fn samePath(alloc: std.mem.Allocator, a: []const u8, b: []const u8) std.mem.Allocator.Error!bool {
    if (std.mem.eql(u8, a, b)) return true;
    const real_a = io_mod.realpathAlloc(alloc, a) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer alloc.free(real_a);
    const real_b = io_mod.realpathAlloc(alloc, b) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    defer alloc.free(real_b);
    return std.mem.eql(u8, real_a, real_b);
}

/// Reads every hook file for `paths`. Only running out of memory is an error;
/// every other problem is a `Problem` in the snapshot.
pub fn load(alloc: std.mem.Allocator, paths: Paths) std.mem.Allocator.Error!Snapshot {
    var builder: Builder = .{ .alloc = alloc, .paths = paths };
    errdefer builder.deinit();

    const profile_path: ?[]u8 = if (paths.home) |home|
        try profile_paths.rootPath(alloc, home, &.{"hooks.json"})
    else
        null;
    defer if (profile_path) |text| alloc.free(text);

    const project_path = try std.Io.Dir.path.join(alloc, &.{ paths.workspace_root, project_hook_file });
    defer alloc.free(project_path);

    var profile_parsed = false;
    if (profile_path) |text| profile_parsed = try builder.readCandidate(text, .profile);
    const same_as_profile = if (profile_path) |text| try samePath(alloc, text, project_path) else false;
    if (!same_as_profile) {
        _ = try builder.readCandidate(project_path, .project);
    } else {
        // Loaded once, as the profile file. Its own path is still watched, so a symlink that is replaced by a
        // separate project file reloads the hooks.
        _ = try builder.watch(project_path, statStamp(project_path) orelse .missing);
    }

    if (profile_parsed and builder.claude_settings) {
        if (paths.home) |home| {
            const user_settings = try std.Io.Dir.path.join(alloc, &.{ home, ".claude/settings.json" });
            defer alloc.free(user_settings);
            _ = try builder.readCandidate(user_settings, .claude_user);

            for (claude_project_files) |relative| {
                const project_settings = try std.Io.Dir.path.join(alloc, &.{ paths.workspace_root, relative });
                defer alloc.free(project_settings);
                // A workspace that is the home folder has the same settings file in both layers: load it once.
                if (try samePath(alloc, user_settings, project_settings)) {
                    // Watched on its own path for the same reason as the project hooks.json above.
                    _ = try builder.watch(project_settings, statStamp(project_settings) orelse .missing);
                } else {
                    _ = try builder.readCandidate(project_settings, .claude_project);
                }
            }
        }
    }

    var store: trust.Store = .{};
    defer store.deinit(alloc);
    // A refused trust file stops every hook: its folders, approvals, and disabled list are unknown, and it may have
    // been tampered with.
    var trust_refused = false;
    if (paths.home) |home| {
        const trust_file = try trust.path(alloc, home);
        defer alloc.free(trust_file);
        _ = try builder.watch(trust_file, statStamp(trust_file) orelse .missing);

        if (trust.load(alloc, trust_file)) |loaded| {
            store = loaded;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TrustFileUnsafe => {
                trust_refused = true;
                try builder.problem(trust_file, "", "other users can write this file; tx runs no hook until you run chmod go-w on it");
            },
            error.TrustFileNotRegular => {
                trust_refused = true;
                try builder.problem(trust_file, "", "this is not a regular file; tx runs no hook until you replace it with a file");
            },
            error.TrustFileInvalid => {
                trust_refused = true;
                try builder.problem(trust_file, "", "is not a trust file tx wrote; tx runs no hook until you fix or remove it");
            },
            error.TrustFileUnreadable => {
                trust_refused = true;
                try builder.problem(trust_file, "", "could not read this file; tx runs no hook until it can");
            },
        }
    }

    try builder.collectSources();
    try builder.collectHooks();
    builder.folder_trusted = store.isFolderTrusted(paths.workspace_root);
    builder.markTrust(&store);
    try builder.markDisabled(&store);
    builder.trust_refused = trust_refused;
    if (trust_refused) debug_trace.logf("hooks", "the trust file is refused, so no hook runs for {s}", .{paths.workspace_root});

    debug_trace.logf("hooks", "loaded {d} hooks from {d} hook files for {s}: folder trusted={}, {d} problems", .{
        builder.hooks.items.len,
        builder.hook_files.items.len,
        paths.workspace_root,
        builder.folder_trusted,
        builder.problems.items.len,
    });

    return builder.finish();
}

/// The state of hook source `index` now, from its file and the trust file as they are on disk: the check right
/// before a hook starts (`tests/tla/hooks/FolderTrust.tla` CheckBeforeRun). A file whose hooks are not the snapshot's
/// any more, or that cannot be read now, counts as changed, and a refused trust file holds every hook.
pub fn stateNow(alloc: std.mem.Allocator, snapshot: *const Snapshot, index: usize) std.mem.Allocator.Error!trust.FileState {
    const hook_file = snapshot.hook_files[index];
    const now = (try hooksSha256Now(alloc, hook_file.path, hook_file.file_layer, hook_file.layer, snapshot.workspace_root)) orelse return .changed;
    // The snapshot's hooks are the ones that would start, so they must still be the file's hooks: an approval of the
    // file as it is now does not cover the older hooks this snapshot holds.
    if (!std.mem.eql(u8, &now, &hook_file.hooks_sha256)) return .changed;
    const home = snapshot.home orelse return .waits_for_trust;
    const trust_file = try trust.path(alloc, home);
    defer alloc.free(trust_file);
    var store = trust.load(alloc, trust_file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .waits_for_trust,
    };
    defer store.deinit(alloc);
    const folder_trusted = store.isFolderTrusted(snapshot.workspace_root);
    return trust.decide(&store, hook_file.owner(), folder_trusted, hook_file.source(snapshot.workspace_root), now);
}

/// The hash of the hooks of `layer` in the file at `file_path` as it is now, read as `file_layer`. Null when the file
/// cannot be read as a hook file.
pub fn hooksSha256Now(
    alloc: std.mem.Allocator,
    file_path: []const u8,
    file_layer: hooks.config.Layer,
    layer: hooks.config.Layer,
    workspace_root: []const u8,
) std.mem.Allocator.Error!?trust.Hash {
    const bytes = switch (try readHookFile(alloc, file_path, file_layer == .profile)) {
        .bytes => |bytes| bytes,
        .missing, .refused, .failed => return null,
    };
    defer alloc.free(bytes);
    var parsed = try hooks.config.parse(alloc, bytes, parseOptions(file_layer, workspace_root));
    defer parsed.deinit(alloc);
    return trust.hooksSha256(parsed.hooks, layer);
}

/// What reading one hook file gave: its bytes (the caller frees them), no file, a file tx refuses with the reason,
/// or a read that failed.
const ReadResult = union(enum) {
    bytes: []u8,
    missing,
    refused: []const u8,
    failed: anyerror,
};

/// Reads a hook file if it is a regular file of at most `max_file_bytes`. With `check_mode`, a file that the group
/// or others can write is refused, because someone else could change what runs.
fn readHookFile(alloc: std.mem.Allocator, file_path: []const u8, check_mode: bool) std.mem.Allocator.Error!ReadResult {
    const io = io_mod.getIo();
    const stat = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return .{ .failed = err },
    };
    if (stat.kind != .file) return .{ .refused = "is not a regular file" };
    if (stat.size > max_file_bytes) return .{ .refused = "is larger than 1 MiB; tx ignores it" };
    if (check_mode and stat.permissions.toMode() & trust.group_or_other_write != 0) {
        return .{ .refused = "other users can write this file; tx ignores it until you run chmod go-w on it" };
    }
    // The stat above is not enough: a file swapped for a FIFO after it can only be refused here, at once.
    var file = io_mod.openExistingReadOnlyRegularFile(std.Io.Dir.cwd(), file_path, .follow) catch |err| switch (err) {
        error.DurablePathUnsafe => return .{ .refused = "is not a regular file" },
        else => return .{ .failed = err },
    };
    defer file.close(io);
    const bytes = io_mod.readFileToEnd(alloc, &file, max_file_bytes + 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = err },
    };
    return .{ .bytes = bytes };
}

/// A hook file's name as the person reads it: a file in the workspace by its path there, such as `.tx/hooks.json`,
/// and any other file in full, with `~/.tx` for the default profile. Allocated with `arena`, or borrowed from
/// `file_path`.
pub fn shownName(arena: std.mem.Allocator, file_path: []const u8, workspace_root: []const u8) std.mem.Allocator.Error![]const u8 {
    if (file_path.len > workspace_root.len + 1 and std.mem.startsWith(u8, file_path, workspace_root) and file_path[workspace_root.len] == '/') {
        return file_path[workspace_root.len + 1 ..];
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    profile_paths.writeDisplayText(&out.writer, file_path) catch return error.OutOfMemory;
    return out.written();
}

/// Whether any watched file changed since `snapshot` was read. It only stats files.
pub fn changed(snapshot: *const Snapshot) bool {
    for (snapshot.watched) |entry| {
        const now = statStamp(entry.path) orelse return true;
        switch (entry.stamp) {
            .missing => if (now != .missing) return true,
            .present => |before| {
                const after = switch (now) {
                    .missing => return true,
                    .present => |value| value,
                };
                if (after.size != before.size or
                    after.mtime != before.mtime or
                    after.ctime != before.ctime or
                    after.inode != before.inode) return true;
            },
        }
    }
    return false;
}

/// One hook id and the file that claimed it.
const SeenId = struct { id: []const u8, path: []const u8 };

/// Collects the snapshot while the files are read, and owns it until finish.
const Builder = struct {
    alloc: std.mem.Allocator,
    paths: Paths,
    files: collections.List(hooks.config.File) = .empty,
    /// Parallel to `files`: the watched path each file came from.
    file_paths: collections.List([]const u8) = .empty,
    /// Parallel to `files`: the layer each file was read as.
    file_layers: collections.List(hooks.config.Layer) = .empty,
    hook_files: collections.List(HookFile) = .empty,
    hooks: collections.List(*const hooks.config.Hook) = .empty,
    hook_file_of: collections.List(usize) = .empty,
    /// Parallel to `hooks`: whether the person disabled each hook for this workspace.
    disabled: collections.List(bool) = .empty,
    sources: collections.List([]const u8) = .empty,
    problems: collections.List(Problem) = .empty,
    watched: collections.List(Watched) = .empty,
    claude_settings: bool = false,
    folder_trusted: bool = false,
    trust_refused: bool = false,

    fn deinit(self: *Builder) void {
        const alloc = self.alloc;
        for (self.files.items) |*file| file.deinit(alloc);
        self.files.deinit(alloc);
        self.file_paths.deinit(alloc);
        self.file_layers.deinit(alloc);
        self.hook_files.deinit(alloc);
        self.hooks.deinit(alloc);
        self.hook_file_of.deinit(alloc);
        self.disabled.deinit(alloc);
        self.sources.deinit(alloc);
        for (self.problems.items) |entry| {
            alloc.free(entry.path);
            alloc.free(entry.where);
            alloc.free(entry.message);
        }
        self.problems.deinit(alloc);
        for (self.watched.items) |entry| alloc.free(entry.path);
        self.watched.deinit(alloc);
    }

    fn finish(self: *Builder) std.mem.Allocator.Error!Snapshot {
        var snapshot = Snapshot{
            .claude_settings = self.claude_settings,
            .folder_trusted = self.folder_trusted,
            .trust_refused = self.trust_refused,
        };
        errdefer snapshot.deinit(self.alloc);
        snapshot.files = try self.files.toOwnedSlice(self.alloc);
        snapshot.hooks = try self.hooks.toOwnedSlice(self.alloc);
        snapshot.hook_files = try self.hook_files.toOwnedSlice(self.alloc);
        snapshot.hook_file_of = try self.hook_file_of.toOwnedSlice(self.alloc);
        snapshot.disabled = try self.disabled.toOwnedSlice(self.alloc);
        snapshot.sources = try self.sources.toOwnedSlice(self.alloc);
        snapshot.problems = try self.problems.toOwnedSlice(self.alloc);
        snapshot.watched = try self.watched.toOwnedSlice(self.alloc);
        snapshot.workspace_root = try self.alloc.dupe(u8, self.paths.workspace_root);
        snapshot.home = if (self.paths.home) |home| try self.alloc.dupe(u8, home) else null;
        // Borrowed paths only; the buffers have no owner after the file list is gone.
        self.file_paths.deinit(self.alloc);
        self.file_layers.deinit(self.alloc);
        return snapshot;
    }

    /// Records one candidate read as `file_layer`, and returns whether it parsed into a kept file.
    fn readCandidate(self: *Builder, file_path: []const u8, file_layer: hooks.config.Layer) std.mem.Allocator.Error!bool {
        const watched_path = try self.watch(file_path, statStamp(file_path) orelse .missing);
        const bytes = switch (try readHookFile(self.alloc, file_path, file_layer == .profile)) {
            .bytes => |bytes| bytes,
            .missing => return false,
            .refused => |message| {
                try self.problem(file_path, "", message);
                return false;
            },
            .failed => |err| {
                try self.problemFormat(file_path, "", "could not read this file: {s}", .{@errorName(err)});
                return false;
            },
        };
        defer self.alloc.free(bytes);

        var parsed = try hooks.config.parse(self.alloc, bytes, parseOptions(file_layer, self.paths.workspace_root));
        var kept = false;
        defer if (!kept) parsed.deinit(self.alloc);
        for (parsed.diagnostics) |diagnostic| {
            try self.problem(file_path, diagnostic.where, diagnostic.message);
        }
        // The problems hold their own copies now; drop the file's.
        for (parsed.diagnostics) |diagnostic| {
            self.alloc.free(diagnostic.where);
            self.alloc.free(diagnostic.message);
        }
        if (parsed.diagnostics.len > 0) self.alloc.free(parsed.diagnostics);
        parsed.diagnostics = &.{};
        if (parsed.claude_settings) self.claude_settings = true;
        try self.files.append(self.alloc, parsed);
        kept = true;
        try self.file_paths.append(self.alloc, watched_path);
        try self.file_layers.append(self.alloc, file_layer);
        return true;
    }

    /// Makes one hook source for each layer a file's hooks have, in the order the layers first appear, with the hash
    /// of that layer's hooks. Every parsed hook counts, even one skipped below for an id another file used.
    fn collectSources(self: *Builder) std.mem.Allocator.Error!void {
        for (self.files.items, 0..) |*file, file_index| {
            for (file.hooks) |*hook| {
                if (self.hookFileIndex(file_index, hook.layer) != null) continue;
                try self.hook_files.append(self.alloc, .{
                    .path = self.file_paths.items[file_index],
                    .file_index = file_index,
                    .file_layer = self.file_layers.items[file_index],
                    .layer = hook.layer,
                    .hooks_sha256 = trust.hooksSha256(file.hooks, hook.layer),
                    .state = .waits_for_trust,
                });
            }
        }
    }

    fn hookFileIndex(self: *const Builder, file_index: usize, layer: hooks.config.Layer) ?usize {
        for (self.hook_files.items, 0..) |hook_file, index| {
            if (hook_file.file_index == file_index and hook_file.layer == layer) return index;
        }
        return null;
    }

    /// Hooks whose id another file already used are skipped with a problem.
    fn collectHooks(self: *Builder) std.mem.Allocator.Error!void {
        var seen: collections.List(SeenId) = .empty;
        defer seen.deinit(self.alloc);

        for (self.files.items, 0..) |*file, file_index| {
            const file_path = self.file_paths.items[file_index];
            for (file.hooks) |*hook| {
                if (claimId(&seen, hook.id)) |earlier| {
                    try self.problemFormat(file_path, hook.where, "id \"{s}\" is also used in {s}; this hook is skipped", .{
                        hook.id,
                        earlier,
                    });
                    continue;
                }
                try seen.append(self.alloc, .{ .id = hook.id, .path = file_path });
                try self.hooks.append(self.alloc, hook);
                try self.sources.append(self.alloc, file_path);
                try self.hook_file_of.append(self.alloc, self.hookFileIndex(file_index, hook.layer).?);
            }
        }
    }

    /// Decides for every hook source whether its hooks run.
    fn markTrust(self: *Builder, store: *const trust.Store) void {
        for (self.hook_files.items) |*hook_file| {
            hook_file.state = trust.decide(store, hook_file.owner(), self.folder_trusted, hook_file.source(self.paths.workspace_root), hook_file.hooks_sha256);
        }
    }

    /// Records whether the person disabled each hook for this workspace. With no trust file read, nothing is disabled.
    fn markDisabled(self: *Builder, store: *const trust.Store) std.mem.Allocator.Error!void {
        for (self.hooks.items) |hook| {
            try self.disabled.append(self.alloc, store.isDisabled(self.paths.workspace_root, hook.id));
        }
    }

    /// Records one watched path once, and returns the stored copy of it.
    fn watch(self: *Builder, file_path: []const u8, stamp: Stamp) std.mem.Allocator.Error![]const u8 {
        for (self.watched.items) |entry| {
            if (std.mem.eql(u8, entry.path, file_path)) return entry.path;
        }
        const copy = try self.alloc.dupe(u8, file_path);
        errdefer self.alloc.free(copy);
        try self.watched.append(self.alloc, .{ .path = copy, .stamp = stamp });
        return copy;
    }

    fn problem(self: *Builder, file_path: []const u8, where: []const u8, message: []const u8) std.mem.Allocator.Error!void {
        const owned_path = try self.alloc.dupe(u8, file_path);
        errdefer self.alloc.free(owned_path);
        const owned_where = try self.alloc.dupe(u8, where);
        errdefer self.alloc.free(owned_where);
        const owned_message = try self.alloc.dupe(u8, message);
        errdefer self.alloc.free(owned_message);
        try self.problems.append(self.alloc, .{ .path = owned_path, .where = owned_where, .message = owned_message });
    }

    fn problemFormat(self: *Builder, file_path: []const u8, where: []const u8, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error!void {
        const message = try self.alloc.print(fmt, args);
        defer self.alloc.free(message);
        try self.problem(file_path, where, message);
    }
};

/// Claims `id` for a file, or returns the first file that already claimed it.
fn claimId(seen: *collections.List(SeenId), id: []const u8) ?[]const u8 {
    for (seen.items) |entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.path;
    }
    return null;
}

fn stampOf(stat: std.Io.File.Stat) Stamp {
    return .{ .present = .{
        .size = stat.size,
        .mtime = stat.mtime.nanoseconds,
        .ctime = stat.ctime.nanoseconds,
        .inode = @intCast(stat.inode),
    } };
}

/// The stamp of `file_path` now, or null when it cannot be read for a reason
/// other than being missing.
fn statStamp(file_path: []const u8) ?Stamp {
    const stat = io_mod.statFile(std.Io.Dir.cwd(), file_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return null,
    };
    return stampOf(stat);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: []u8,
    workspace: []u8,

    fn init(alloc: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io_mod.getIo(), "home");
        try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
        const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "home");
        errdefer alloc.free(home);
        const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
        return .{ .tmp = tmp, .home = home, .workspace = workspace };
    }

    fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        alloc.free(self.home);
        alloc.free(self.workspace);
        self.tmp.cleanup();
        self.* = undefined;
    }
};
