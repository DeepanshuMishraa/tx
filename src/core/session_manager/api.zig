//! The session manager: one append-only log per session, one owner for
//! session storage and the live-session lifecycle.
//!
//! This file (L4) is the only public root; fx imports it and nothing else.
//! A process creates one `Manager` with `init`, which does no disk I/O.
//! Thirteen operations cover every host (`tests/tla/session_manager/system-design.md`
//! "API"), plus `verify` and `rebuild` for doctor:
//!
//!   openNew  openResume  openFork  openImport        -> Session
//!   Session.append  Session.putBlob  Session.state  Session.read  Session.close
//!   read  getBlob  list  delete                       (by id, no lock)
//!
//! Every input is checked here; the levels below trust it. A Session is
//! safe to use from any thread, and each call on it is atomic relative to
//! the others. Index (catalog) failures never fail a session change: the
//! session data is already durable, and the failure is reported through
//! the diagnostics callback (`index_stale`).

const std = @import("std");
const schema = @import("schema.zig");
const storage = @import("storage.zig");
const fold = @import("fold.zig");
const log_mod = @import("log.zig");
const session_mod = @import("session.zig");
const catalog_mod = @import("catalog.zig");
const diag = @import("diag.zig");

pub const Role = schema.Role;
pub const Host = schema.Host;
pub const Outcome = schema.Outcome;
pub const SetKey = schema.SetKey;
pub const Body = schema.Body;
pub const Event = fold.Event;
pub const Piece = fold.Piece;
pub const State = fold.State;
pub const Child = fold.Child;
pub const Diagnostic = diag.Event;
const Diagnostics = diag.Sink;
pub const Page = session_mod.Page;
pub const Entry = session_mod.Entry;
pub const Cursor = session_mod.Cursor;
pub const From = session_mod.From;
pub const Direction = session_mod.Direction;
pub const ForkPoint = session_mod.ForkPoint;
const Verified = session_mod.Verified;
pub const VerifyOptions = session_mod.VerifyOptions;
pub const Stop = session_mod.Stop;
const LockStatus = session_mod.LockStatus;
pub const Summary = catalog_mod.Summary;
const ListPage = catalog_mod.Page;
pub const ListCursor = catalog_mod.Cursor;
pub const Filter = catalog_mod.Filter;
const Rebuilt = catalog_mod.Rebuilt;
const BlobHash = [schema.blob_hash_len]u8;
pub const max_blob_bytes = session_mod.max_blob_bytes;
pub const new_id_len = schema.new_id_len;
pub const newId = schema.newId;
pub const validId = schema.validId;
/// Largest `data` or `value` accepted in one event; the adapter moves
/// bodies above its own, smaller threshold into blobs.
const max_value_bytes: usize = log_mod.max_line_bytes - 64 * 1024;
const max_text_bytes = 4096;

/// An I/O failure with its OS cause when known, `Io` otherwise (D29).
pub const IoFault = storage.IoFault;
pub const OpenError = error{ InvalidArgument, NotFound, Busy, ChildSession, Corrupt, UnsupportedVersion, InvalidForkPoint, Exists, OutOfMemory } || storage.IoFault;
pub const AppendError = error{ InvalidArgument, InvalidTransition, SessionClosed, TooLarge, OutOfMemory } || storage.IoFault;
const CloseError = error{OutOfMemory} || storage.IoFault;
const ReadError = error{ InvalidArgument, NotFound, OutOfMemory } || storage.IoFault;
const SessionReadError = error{ InvalidArgument, SessionClosed, OutOfMemory } || storage.IoFault;
pub const BlobError = error{ InvalidArgument, NotFound, Corrupt, OutOfMemory } || storage.IoFault;
const ListError = error{ Busy, OutOfMemory } || storage.IoFault;
const DeleteError = error{ InvalidArgument, NotFound, Busy, OutOfMemory } || storage.IoFault;
const DiscardError = error{InvalidArgument} || storage.IoFault;
const VerifyError = error{ InvalidArgument, NotFound, OutOfMemory } || storage.IoFault;
const RebuildError = error{ Busy, OutOfMemory } || storage.IoFault;

const Backend = enum { posix };

const InitOptions = struct {
    /// The sessions root, `~/.fx/sessions/v2` in fx (D19); created on first
    /// use, with any missing parent folders, all `0700`.
    root: []const u8,
    backend: Backend = .posix,
    /// Called once for every repair or drop (D14).
    diagnostics: ?Diagnostics = null,
    /// How long an open waits for a session or index lock before Busy.
    lock_wait_ms: u64 = 2000,
    /// Snapshot distance (D7).
    snapshot_every_bytes: u64 = session_mod.default_snapshot_every_bytes,
    /// Index size past which an append rewrites the index with one line
    /// per id, once at least half its lines are stale.
    index_compact_bytes: u64 = 1 << 20,
    /// The item types that are messages; a session's `updated_ms` is the
    /// time of its newest one (D110). fx passes `user`, `assistant` and
    /// `steering`; the manager only compares names (D17). Must outlive the
    /// manager.
    message_types: []const []const u8 = &.{},
    /// The item types that mark a turn as continuing an earlier one; the
    /// list counts the earlier turn and not the one that continues it
    /// (D111). fx passes `turn_continued`. Must outlive the manager.
    continuation_types: []const []const u8 = &.{},
};

const NewOptions = struct {
    workspace: []const u8,
    host: Host,
    role: Role = .root,
    /// Required for a child session.
    parent: ?[]const u8 = null,
    /// A child's id, already named in its parent's `child_spawned` (D34); a
    /// root always gets a fresh one. A taken id fails the first turn's
    /// append and leaves the existing session as it was.
    id: ?[]const u8 = null,
};

const ResumeTarget = union(enum) {
    id: []const u8,
    /// The newest updated root session in the workspace (`--resume last`).
    last,
    /// The root session this host last worked in, in the workspace (`-c` is
    /// `.last_opened = .app`, D104).
    last_opened: Host,
};

pub const ResumeOptions = struct {
    target: ResumeTarget,
    workspace: []const u8,
    host: Host,
    parent: ?[]const u8 = null,
    /// How long this open waits for the session's writer lock before Busy;
    /// null uses the manager's `lock_wait_ms`. A picker passes 0 so a
    /// session open elsewhere shows as busy at once (D38).
    lock_wait_ms: ?u64 = null,
};

const ForkOptions = struct {
    source: []const u8,
    at: ForkPoint,
    workspace: []const u8,
    host: Host,
    /// The source's children the fork takes a copy of (D97).
    children: []const ChildCopy = &.{},
};

pub const ChildCopy = session_mod.ChildCopy;

const ImportOptions = struct {
    /// The v1 id, kept (D8).
    id: []const u8,
    workspace: []const u8,
    host: Host,
    role: Role = .root,
    parent: ?[]const u8 = null,
    created_ms: u64,
};

/// A saved session as `peek` reads it. Owns everything; free with `deinit`.
pub const Peeked = struct {
    role: Role,
    /// A child's parent; null for a root.
    parent: ?[]u8 = null,
    workspace: []u8,
    /// With `created_ms` and `updated_ms` set, as `Session.state` sets them.
    state: State,

    pub fn deinit(p: *Peeked, gpa: std.mem.Allocator) void {
        if (p.parent) |value| gpa.free(value);
        gpa.free(p.workspace);
        p.state.deinit(gpa);
        p.* = undefined;
    }
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    root_path: []u8,
    env: session_mod.Env,
    root_mutex: std.Io.Mutex = .init,
    root_open: bool = false,
    index_lock: catalog_mod.IndexLock = .{},

    /// No disk I/O happens here; the root opens on first use. `gpa` must be
    /// thread-safe when Sessions are used from several threads. The Manager
    /// must outlive every Session.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, options: InitOptions) error{ InvalidArgument, OutOfMemory }!*Manager {
        if (options.root.len == 0 or !std.unicode.utf8ValidateSlice(options.root)) return error.InvalidArgument;
        const m = try gpa.create(Manager);
        errdefer gpa.destroy(m);
        m.* = .{
            .gpa = gpa,
            .root_path = try gpa.dupe(u8, options.root),
            .env = .{
                .gpa = gpa,
                .s = .{ .io = io },
                .root = undefined,
                .options = .{
                    .lock_wait_ms = options.lock_wait_ms,
                    .snapshot_every_bytes = options.snapshot_every_bytes,
                    .index_compact_bytes = options.index_compact_bytes,
                    .message_types = options.message_types,
                    .continuation_types = options.continuation_types,
                },
                .diagnostics = options.diagnostics,
            },
        };
        return m;
    }

    /// Every Session must be closed and released first.
    pub fn deinit(m: *Manager) void {
        m.index_lock.close(m.env.s);
        if (m.root_open) m.env.s.closeDir(m.env.root);
        m.gpa.free(m.root_path);
        m.gpa.destroy(m);
    }

    /// Test and driver builds only: report internal steps to a tracer, and
    /// optionally plant a known bug the trace check must reject. Kept `pub`
    /// for the standalone trace driver and crash matrix outside this repo
    /// (`tests/tla/session_manager/trace/README.md`).
    pub fn setTracing(
        m: *Manager,
        observer: if (storage.hooks) session_mod.Observer else void,
        planted: if (storage.hooks) hooks.trace.Planted else void,
    ) void {
        if (storage.hooks) {
            m.env.observer = observer;
            m.env.planted = planted;
        }
    }

    /// Test and driver builds only: route storage through a fault injector.
    pub fn setFault(m: *Manager, fault: if (storage.hooks) *storage.Fault else void) void {
        if (storage.hooks) m.env.s.fault = fault;
    }

    fn ready(m: *Manager) storage.IoFault!void {
        const io = m.env.s.io;
        m.root_mutex.lockUncancelable(io);
        defer m.root_mutex.unlock(io);
        if (m.root_open) return;
        m.env.root = m.env.s.openRoot(m.root_path) catch |io_err| return storage.ioFault(io_err);
        m.root_open = true;
    }

    /// `ready` for calls that only find or read: a missing root is not
    /// created, so reading on a machine that never saved a session writes
    /// nothing. False means there is nothing to find.
    fn readyToRead(m: *Manager) storage.IoFault!bool {
        {
            const io = m.env.s.io;
            m.root_mutex.lockUncancelable(io);
            defer m.root_mutex.unlock(io);
            if (m.root_open) return true;
        }
        const present = m.env.s.rootExists(m.root_path) catch |io_err| return storage.ioFault(io_err);
        if (!present) return false;
        try ready(m);
        return true;
    }

    fn catalog(m: *Manager) catalog_mod.Catalog {
        return .{ .env = &m.env, .lock = &m.index_lock };
    }

    fn nowMs(m: *Manager) u64 {
        return std.math.cast(u64, std.Io.Timestamp.now(m.env.s.io, .real).toMilliseconds()) orelse 0;
    }

    /// Records an index failure that did not fail the session change.
    fn indexStale(m: *Manager, id: []const u8) void {
        diag.report(m.env.diagnostics, .{ .kind = .index_stale, .session_id = id });
    }

    // -- open -----------------------------------------------------------------

    /// A new session in memory. Nothing touches the disk until its first
    /// turn (D2).
    pub fn openNew(m: *Manager, options: NewOptions) OpenError!Session {
        try checkText(options.workspace);
        try checkRoleParent(options.role, options.parent);
        if (options.id) |id| {
            if (options.role != .child) return error.InvalidArgument;
            try checkId(id);
        }
        const inner = try session_mod.openNew(&m.env, .{
            .workspace = options.workspace,
            .host = options.host,
            .role = options.role,
            .parent = options.parent,
            .id = options.id,
        });
        return .{ .manager = m, .inner = inner };
    }

    /// Opens a saved session for writing: Busy if another process has it.
    pub fn openResume(m: *Manager, options: ResumeOptions) OpenError!Session {
        try checkText(options.workspace);
        if (options.parent) |p| try checkId(p);
        // Arguments are checked before the disk is asked anything.
        switch (options.target) {
            .id => |id| try checkId(id),
            .last, .last_opened => {},
        }
        if (!try readyToRead(m)) return error.NotFound;
        // An id resolved from the index is owned here.
        var resolved: ?[]u8 = null;
        defer if (resolved) |r| m.gpa.free(r);
        const id: []const u8 = switch (options.target) {
            .id => |id| id,
            .last, .last_opened => blk: {
                const target: catalog_mod.Target = switch (options.target) {
                    .last => .last,
                    .last_opened => |host| .{ .last_opened = host },
                    .id => unreachable,
                };
                resolved = (try m.resolve(options.workspace, target)) orelse return error.NotFound;
                break :blk resolved.?;
            },
        };
        const inner = session_mod.openResume(&m.env, .{
            .id = id,
            .workspace = options.workspace,
            .host = options.host,
            .parent = options.parent,
            .lock_wait_ms = options.lock_wait_ms,
        }) catch |err| return switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
        const session: Session = .{ .manager = m, .inner = inner, .resumed_by = options.host };
        // The repair may have moved the workspace or interrupted a turn, so
        // the whole entry is written, not only the open time (D42).
        session.updateIndex();
        return session;
    }

    fn resolve(m: *Manager, workspace: []const u8, target: catalog_mod.Target) OpenError!?[]u8 {
        return m.catalog().resolve(m.gpa, workspace, target) catch |err| switch (err) {
            error.Busy => error.Busy,
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// A new root session that starts as a copy of `source` up to a turn
    /// boundary (D5). The source is never changed, and may be damaged
    /// (`.last_good`, D15).
    pub fn openFork(m: *Manager, options: ForkOptions) OpenError!Session {
        try checkId(options.source);
        try checkText(options.workspace);
        for (options.children) |child| {
            try checkId(child.id);
            try checkText(child.work_id);
        }
        try ready(m);
        const forked = session_mod.openForkWithChildren(&m.env, .{
            .source = options.source,
            .at = options.at,
            .workspace = options.workspace,
            .host = options.host,
        }, options.children) catch |err| return switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.InvalidForkPoint, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
        defer m.gpa.free(forked.copies);
        // Each copy is whole on disk; closing it appends `closed`, and the
        // index lists it as its parent's child.
        for (forked.copies) |copy| (Session{ .manager = m, .inner = copy }).release();
        const session: Session = .{ .manager = m, .inner = forked.session };
        session.updateIndex();
        return session;
    }

    /// `source`'s state just past fork point `at`: which children it had
    /// then, and how each one's newest work stood (D97). The caller frees
    /// it with `deinit`.
    pub fn stateAt(m: *Manager, source: []const u8, at: ForkPoint) OpenError!State {
        try checkId(source);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.stateAt(&m.env, source, at) catch |err| switch (err) {
            error.NotFound, error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion, error.InvalidForkPoint, error.OutOfMemory => |e| e,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// The v1 conversion only (D8): a new session under an existing id,
    /// whose batches keep their original times (`Session.appendAt`). Exists
    /// if the id is taken now or was ever deleted.
    pub fn openImport(m: *Manager, options: ImportOptions) OpenError!Session {
        try checkId(options.id);
        try checkText(options.workspace);
        try checkRoleParent(options.role, options.parent);
        try ready(m);
        if (m.env.s.stat(m.env.root, options.id)) |_| return error.Exists else |err| switch (err) {
            error.NotFound => {},
            else => |io_err| return storage.ioFault(io_err),
        }
        const deleted = m.catalog().isDeleted(m.gpa, options.id) catch |err| return switch (err) {
            error.Busy => error.Busy,
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
        if (deleted) return error.Exists;
        const inner = try session_mod.openNew(&m.env, .{
            .workspace = options.workspace,
            .host = options.host,
            .role = options.role,
            .parent = options.parent,
            .id = options.id,
            .created_ms = options.created_ms,
            .import = true,
        });
        return .{ .manager = m, .inner = inner, .import = true };
    }

    /// The v1 conversion only (D59, D61): removes the staging an abandoned
    /// import of `id` left in `.tmp/{id}`, so nothing of it stays and the
    /// next import starts clean. A published session, even a child whose
    /// root never landed, is left alone: `tests/tla/session_manager/Catalog.tla` lets no removed
    /// id come back. The caller holds the v1 locks that keep any other
    /// import of `id` away.
    pub fn discardImport(m: *Manager, id: []const u8) DiscardError!void {
        try checkId(id);
        if (!try readyToRead(m)) return;
        try session_mod.discardStaging(&m.env, id);
    }

    // -- by id, without a lock ------------------------------------------------

    /// A page of lines: forward from `.start` or a cursor, or backward from
    /// `.end` or a cursor. The caller frees the page.
    pub fn read(m: *Manager, gpa: std.mem.Allocator, id: []const u8, from: From, direction: Direction, limit: usize) ReadError!Page {
        try checkId(id);
        if (limit == 0) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.readPage(&m.env, gpa, id, from, direction, limit);
    }

    /// A blob's bytes, checked against its hash. The caller frees them.
    /// A saved session's state, folded without its lock as the catalog
    /// reads it: line 1, the newest snapshot, then the tail (D37). A torn
    /// tail is left as it is, and a child needs no parent to be read.
    pub fn peek(m: *Manager, gpa: std.mem.Allocator, id: []const u8) OpenError!Peeked {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        var summary = try session_mod.readSummary(&m.env, id);
        defer summary.deinit(m.gpa);
        var state = try summary.state.clone(gpa);
        errdefer state.deinit(gpa);
        state.created_ms = summary.created_ms;
        state.updated_ms = summary.updated_ms;
        const workspace = try gpa.dupe(u8, summary.identity.workspace);
        errdefer gpa.free(workspace);
        return .{
            .role = summary.identity.role,
            .parent = if (summary.identity.parent) |parent| try gpa.dupe(u8, parent) else null,
            .workspace = workspace,
            .state = state,
        };
    }

    /// The session `host` last worked in, in `workspace`, from the index
    /// alone, as `openResume` picks it for `.last_opened` (D104). The caller
    /// frees it.
    pub fn lastOpened(m: *Manager, gpa: std.mem.Allocator, workspace: []const u8, host: Host) OpenError!?[]u8 {
        try checkText(workspace);
        if (!try readyToRead(m)) return null;
        const id = (try m.resolve(workspace, .{ .last_opened = host })) orelse return null;
        defer m.gpa.free(id);
        return try gpa.dupe(u8, id);
    }

    /// Whether another process has session `id` open for writing. When none
    /// has, this holds its lock for an instant (`session.zig` `isBusy`).
    pub fn isBusy(m: *Manager, id: []const u8) OpenError!bool {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.isBusy(&m.env, id);
    }

    /// Whether another process has session `id` open for writing, and its PID
    /// when recorded (`session.zig` `lockStatus`).
    pub fn lockStatus(m: *Manager, id: []const u8) OpenError!LockStatus {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.lockStatus(&m.env, id);
    }

    pub fn getBlob(m: *Manager, gpa: std.mem.Allocator, id: []const u8, hash: []const u8) BlobError![]u8 {
        try checkId(id);
        if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.readBlob(&m.env, gpa, id, hash);
    }

    /// The path of a durable blob of session `id`, for a tool that opens
    /// files by path, such as a web-fetch download (D49). The file is
    /// read-only; only `getBlob` checks its bytes. The caller frees it.
    pub fn blobPath(m: *Manager, gpa: std.mem.Allocator, id: []const u8, hash: []const u8) BlobError![]u8 {
        try checkId(id);
        if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        if (!try readyToRead(m)) return error.NotFound;
        try session_mod.blobExists(&m.env, id, hash);
        return std.Io.Dir.path.join(gpa, &.{ m.root_path, id, "blobs", hash });
    }

    /// Root sessions, newest first, from the index alone.
    pub fn list(m: *Manager, gpa: std.mem.Allocator, filter: Filter, cursor: ?ListCursor, limit: usize) ListError!ListPage {
        if (!try readyToRead(m)) return .{ .arena = .init(gpa), .items = &.{}, .next = null };
        return m.catalog().list(gpa, filter, cursor, @max(limit, 1));
    }

    /// Deletes a session and the children it owns. Busy if any is open.
    /// Order per session (`tests/tla/session_manager/Catalog.tla`): children first, then the
    /// rename to `.trash`, the index tombstone, and the purge. fx removes
    /// the matching terminal folders (D13).
    pub fn delete(m: *Manager, id: []const u8) DeleteError!void {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return m.deleteDepth(id, 0);
    }

    fn deleteDepth(m: *Manager, id: []const u8, depth: usize) DeleteError!void {
        const children = try session_mod.childrenOf(&m.env, id);
        defer {
            for (children) |c| m.gpa.free(c);
            m.gpa.free(children);
        }
        if (depth < 8) for (children) |child| {
            m.deleteDepth(child, depth + 1) catch |err| switch (err) {
                error.NotFound => {},
                else => return err,
            };
        };
        try session_mod.trashSession(&m.env, id);
        m.catalog().del(id, m.nowMs()) catch m.indexStale(id);
        try session_mod.purgeTrashed(&m.env, id);
    }

    /// Doctor: checks every line and snapshot of one session.
    pub fn verify(m: *Manager, id: []const u8) VerifyError!Verified {
        return m.verifyWith(id, .{});
    }

    /// Doctor: `verify`, with the blob check and the stop `options` choose.
    pub fn verifyWith(m: *Manager, id: []const u8, options: VerifyOptions) VerifyError!Verified {
        try checkId(id);
        if (!try readyToRead(m)) return error.NotFound;
        return session_mod.verifySession(&m.env, id, options) catch |err| switch (err) {
            error.NotFound, error.OutOfMemory => |e| e,
            error.Busy, error.ChildSession, error.Corrupt, error.UnsupportedVersion => error.Io,
            else => |io_err| storage.ioFault(io_err),
        };
    }

    /// Doctor: re-derives the index and sweeps leftovers.
    pub fn rebuild(m: *Manager) RebuildError!Rebuilt {
        try ready(m);
        return m.catalog().rebuild(m.gpa);
    }
};

pub const Session = struct {
    manager: *Manager,
    inner: *session_mod.Session,
    import: bool = false,
    /// The host that resumed the session; null when this handle created it.
    resumed_by: ?Host = null,

    pub fn id(s: Session) []const u8 {
        return s.inner.id();
    }

    /// Appends a batch and returns the seq of its last line. Returns after
    /// the fsync when the batch holds a durable-class event (D3).
    pub fn append(s: Session, events: []const Event) AppendError!u64 {
        if (s.import and s.inner.awaitsPublish()) return error.InvalidArgument;
        return s.appendChecked(events, null);
    }

    /// Import only, before `publishImport`: appends a batch stamped with its
    /// original time. It stays in memory until the publish (D59).
    pub fn appendAt(s: Session, events: []const Event, ts_ms: u64) AppendError!u64 {
        if (!s.import or !s.inner.awaitsPublish()) return error.InvalidArgument;
        return s.appendChecked(events, ts_ms);
    }

    /// Import only (D59): publishes every batch at once, then lists the
    /// session. A family publishes its children before its root. Until
    /// then nothing of the import is visible.
    pub fn publishImport(s: Session) AppendError!void {
        if (!s.import) return error.InvalidArgument;
        try s.manager.ready();
        try s.inner.publishImport();
        s.updateIndex();
    }

    fn appendChecked(s: Session, events: []const Event, ts_ms: ?u64) AppendError!u64 {
        // Only an import's original batches replay v1's interruptions.
        try checkEvents(s.manager.gpa, events, ts_ms != null);
        // The root opens on the first publish at the latest, and an append
        // that stays held in memory does no disk I/O at all (D2).
        if (!s.inner.staysHeld(events)) try s.manager.ready();
        const result = try s.inner.appendReport(events, ts_ms);
        // A turn's start is written at once, one index line per turn, so `-c`
        // finds the session a host worked in last even when fx dies before
        // the close and another window worked meanwhile (D104, R3.7). Its end
        // is written at once too, so the list's time and turn count are final
        // without waiting for a close that a crash or a closed tab never
        // reaches (D107). A turn whose first message comes after its start
        // writes it once more then, so `-c` holds the message's time (D110).
        if (result.published or result.listing_changed or result.turn_started or result.turn_ended or result.first_message) s.updateIndex();
        return result.last_seq;
    }

    /// The fault every later write reports once a write or sync failed this
    /// session (D40); null while it can still be written.
    pub fn failedCause(s: Session) ?IoFault {
        return s.inner.failedCause();
    }

    /// Stores a large body and returns its hash, once it is durable (D6).
    pub fn putBlob(s: Session, bytes: []const u8) AppendError!BlobHash {
        return s.inner.putBlob(bytes);
    }

    /// As `putBlob`, for the first `len` bytes of an open file outside the
    /// session, copied in chunks (D44). A file shorter than `len` is `Io`.
    pub fn putBlobFile(s: Session, file: std.Io.File, len: u64) AppendError!BlobHash {
        return s.inner.putBlobFile(file, len);
    }

    /// A page of this session's lines through its own open log: the current
    /// session's scrollback, with no open per page. `Manager.read` is for a
    /// session that is not open here. The caller frees the page.
    pub fn read(s: Session, gpa: std.mem.Allocator, from: From, direction: Direction, limit: usize) SessionReadError!Page {
        if (limit == 0) return error.InvalidArgument;
        return s.inner.readPage(gpa, from, direction, limit);
    }

    /// Whether the session's log is on disk now, so a resume finds it.
    pub fn onDisk(s: Session) bool {
        return s.inner.onDisk();
    }

    /// An owned copy of the folded state; free with `State.deinit`.
    pub fn state(s: Session, gpa: std.mem.Allocator) error{OutOfMemory}!State {
        return s.inner.stateCopy(gpa);
    }

    /// Whether every turn of the session ran in `workspace`: the session was
    /// made there and never resumed from another folder, which a `set
    /// workspace` line records. A saved path relative to a turn's workspace
    /// then names a file in `workspace`.
    pub fn ranOnlyIn(s: Session, gpa: std.mem.Allocator, workspace: []const u8) error{OutOfMemory}!bool {
        if (!std.mem.eql(u8, s.inner.identity.workspace, workspace)) return false;
        var copy = try s.state(gpa);
        defer copy.deinit(gpa);
        return copy.workspace == null;
    }

    /// Interrupts an open turn, appends `closed`, syncs, updates the index
    /// and releases the lock. Later calls get SessionClosed.
    pub fn close(s: Session) CloseError!void {
        const was_live = s.inner.closeReport() catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => |io_err| storage.ioFault(io_err),
        };
        if (was_live) s.updateIndex();
    }

    /// Frees the handle, closing it first if needed. No other thread may
    /// still use it.
    pub fn release(s: Session) void {
        s.close() catch {};
        s.inner.destroy();
    }

    /// Writes the session's entry. When the host using the session worked
    /// in it through this handle, that host gets the session's message time
    /// (D110) as its open time, so `-c` finds the session the host last worked in,
    /// not one it only opened. An import's own lines are no host's work
    /// (D104). The whole entry comes from one read of the session, so it can
    /// never describe a log at one moment with a time from another (D107).
    fn updateIndex(s: Session) void {
        const m = s.manager;
        var arena = std.heap.ArenaAllocator.init(m.gpa);
        defer arena.deinit();
        const snapshot = s.inner.indexSnapshot(arena.allocator()) catch return m.indexStale(s.id());
        var summary = s.indexSummary(arena.allocator(), &snapshot.state) catch return m.indexStale(s.id());
        if (snapshot.worked) summary.opened_ms[@backingInt(s.resumed_by orelse summary.host)] = summary.updated_ms;
        summary.log = snapshot.log;
        m.catalog().put(summary) catch m.indexStale(s.id());
    }

    fn indexSummary(s: Session, arena: std.mem.Allocator, st: *const State) error{OutOfMemory}!Summary {
        const identity = &s.inner.identity;
        const workspace = try session_mod.currentWorkspace(st, identity.workspace, arena);
        const created_ms = if (st.created_ms != 0) st.created_ms else s.manager.nowMs();
        return .{
            .id = identity.id,
            .role = identity.role,
            .host = identity.host,
            .workspace = workspace,
            .title = st.title,
            .language = st.language,
            .parent = identity.parent,
            .created_ms = created_ms,
            // The newest message's time, else the created time, as a
            // rebuild computes it (D20, D110).
            .updated_ms = if (st.updated_ms != 0) st.updated_ms else created_ms,
            .turns = st.listedTurns(),
        };
    }
};

/// Test and driver builds only (`-Dhooks=true`): fault injection, the trace
/// writer and the internals a tracer reads. Empty in the build fx uses. Kept
/// `pub` for the standalone trace driver and crash matrix outside this repo
/// (`tests/tla/session_manager/trace/README.md`).
pub const hooks = if (storage.hooks) struct {
    pub const Fault = storage.Fault;
    pub const flipBit = @import("storage_fault.zig").flipBit;
    pub const Dir = storage.Dir;
    pub const Recorder = diag.Recorder;
    pub const trace = @import("trace.zig");
    pub const session = session_mod;
    pub const log = log_mod;
    pub const schema = @import("schema.zig");
} else struct {};

// ---------------------------------------------------------------------------
// Input checks (pure)

fn checkText(text: []const u8) error{InvalidArgument}!void {
    if (text.len == 0 or text.len > max_text_bytes) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidArgument;
}

fn checkId(id: []const u8) error{InvalidArgument}!void {
    if (!schema.validId(id)) return error.InvalidArgument;
}

fn checkRoleParent(role: Role, parent: ?[]const u8) error{InvalidArgument}!void {
    switch (role) {
        .root => if (parent != null) return error.InvalidArgument,
        .child => try checkId(parent orelse return error.InvalidArgument),
    }
}

/// Valid JSON with no surrounding whitespace: a reader gets exactly these
/// bytes back, and a resumed state equals the live one.
fn checkJson(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    if (raw.len > max_value_bytes) return error.TooLarge;
    if (raw.len == 0 or schema.isJsonSpace(raw[0]) or schema.isJsonSpace(raw[raw.len - 1])) return error.InvalidArgument;
    if (!(std.json.validate(gpa, raw) catch return error.OutOfMemory)) return error.InvalidArgument;
}

fn checkJsonString(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    try checkJson(gpa, raw);
    if (raw.len < 2 or raw[0] != '"') return error.InvalidArgument;
}

/// A JSON string of 1 to 24 bytes, as v1 stores a conversation language
/// (D18); any bytes, so every v1 value converts.
fn checkLanguage(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    try checkJsonString(gpa, raw);
    var scanner = std.json.Scanner.initCompleteInput(gpa, raw);
    defer scanner.deinit();
    const token = scanner.nextAlloc(gpa, .alloc_if_needed) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
    defer switch (token) {
        .allocated_string => |s| gpa.free(s),
        else => {},
    };
    const text = switch (token) {
        .string, .allocated_string => |s| s,
        else => return error.InvalidArgument,
    };
    const trailing = scanner.next() catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidArgument,
    };
    if (trailing != .end_of_document) return error.InvalidArgument;
    if (text.len == 0 or text.len > max_language_bytes) return error.InvalidArgument;
}

const max_language_bytes = 24;

/// What a host may send: valid JSON for fx's content, and only the kinds
/// and reasons that belong to hosts. The manager writes the rest itself.
fn checkEvents(gpa: std.mem.Allocator, events: []const Event, import: bool) AppendError!void {
    if (events.len == 0) return error.InvalidArgument;
    for (events) |event| switch (event) {
        .turn_started, .turn_committed, .turn_cancelling => {},
        .item => |piece| {
            if (!schema.validItemType(piece.type)) return error.InvalidArgument;
            try checkJson(gpa, piece.data);
            for (piece.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        },
        .compacted => |data| try checkJson(gpa, data),
        // Crash and close interruptions are the manager's; an import
        // replays whatever v1 recorded.
        .turn_interrupted => |reason| switch (reason) {
            .cancel, .failed => {},
            .closed, .crash => if (!import) return error.InvalidArgument,
        },
        .set => |s| {
            switch (s.key) {
                .title, .workspace, .client_prompt => try checkJsonString(gpa, s.value),
                .language => try checkLanguage(gpa, s.value),
                .prefs, .permissions, .usage, .tool_identities, .moved_files, .compaction_records, .v1_source => try checkJson(gpa, s.value),
            }
            for (s.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
        },
        .child_spawned => |c| {
            try checkId(c.child);
            try checkWorkId(c.work_id);
            if (c.data) |data| try checkChildData(gpa, data);
        },
        .child_finished => |c| {
            try checkId(c.child);
            try checkWorkId(c.work_id);
            if (c.outcome == .lost and !import) return error.InvalidArgument;
            if (c.data) |data| try checkChildData(gpa, data);
        },
        .input_accepted => |a| {
            if (a.id == 0 or a.text.len == 0) return error.InvalidArgument;
            if (a.text.len > max_value_bytes) return error.TooLarge;
            if (!std.unicode.utf8ValidateSlice(a.text)) return error.InvalidArgument;
            for (a.blobs) |hash| if (!schema.validBlobHash(hash)) return error.InvalidArgument;
            if (a.images.len > max_accepted_images) return error.TooLarge;
            for (a.images) |img| {
                if (img.id == 0) return error.InvalidArgument;
                if (img.path.len == 0 or img.path.len > max_image_ref_bytes) return error.InvalidArgument;
                if (img.media_type.len == 0 or img.media_type.len > max_image_media_type_bytes) return error.InvalidArgument;
                if (img.snapshot_path.len == 0 or img.snapshot_path.len > max_image_ref_bytes) return error.InvalidArgument;
                if (!std.unicode.utf8ValidateSlice(img.path) or
                    !std.unicode.utf8ValidateSlice(img.media_type) or
                    !std.unicode.utf8ValidateSlice(img.snapshot_path)) return error.InvalidArgument;
                if (!schema.validBlobHash(img.snapshot_sha256)) return error.InvalidArgument;
            }
        },
        .input_delivered, .input_withdrawn => |r| {
            if (r.id == 0) return error.InvalidArgument;
        },
    };
}

const max_accepted_images = 64;
const max_image_ref_bytes = std.Io.Dir.max_path_bytes;
const max_image_media_type_bytes = 128;

/// Folded into every snapshot for each child, so kept small (D22).
fn checkChildData(gpa: std.mem.Allocator, raw: []const u8) AppendError!void {
    if (raw.len > max_child_data_bytes) return error.TooLarge;
    try checkJson(gpa, raw);
}

pub const max_child_data_bytes = 4096;

fn checkWorkId(work_id: []const u8) error{InvalidArgument}!void {
    if (work_id.len == 0 or work_id.len > 255) return error.InvalidArgument;
    if (!std.unicode.utf8ValidateSlice(work_id)) return error.InvalidArgument;
}
