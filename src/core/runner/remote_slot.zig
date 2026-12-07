//! The process's remote state: the destination that launch uses (U10), the one
//! setup in flight (U3), and the decline mark for each session and turn (U4).
//! One owner holds it behind one `std.Io.Mutex`. The mutex covers only reads and
//! changes of this state. A REST call, a prompt and the locked write run between
//! `begin` and `end`, outside the mutex, so no slot call waits on them.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const setup = @import("setup.zig");

/// How often a waiter checks its cancel flag while another setup runs (R2.4).
pub const wait_poll_ms: i64 = 50;

/// The remote destination that launch uses.
pub const Destination = struct {
    team_id: []const u8,
    team_slug: []const u8,
    project_id: []const u8,
    project_name: []const u8,
    user_id: []const u8,
};

/// The SHA-256 of a login token, the runner's `--token-sha256`. The token itself is never kept.
pub const TokenHash = [std.crypto.hash.sha2.Sha256.digest_length]u8;

/// The login that the user check (R5) passed: its token's hash and the user it signs in (R145).
/// Placement passes this hash to the runner (V1), so a login that changes later is refused there.
const CheckedLogin = struct {
    token_hash: TokenHash,
    user_id: []u8,
    default_team_id: ?[]u8 = null,
};

pub const Begin = enum { owner, wait };

pub const WaitResult = enum { finished, canceled };

pub const RecordError = std.mem.Allocator.Error || error{NoActiveTurn};

const Entry = struct {
    turn_id: u64,
    mark: setup.Mark,
};

const MarkEntry = struct {
    key: []u8,
    entry: Entry,
};

pub const Slot = struct {
    alloc: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Signalled when the running setup ends.
    flight_ended: std.Io.Condition = .init,
    flight_running: bool = false,
    /// Owns the strings of `destination`. Replaced by each `setDestination`.
    destination_arena: ?std.heap.ArenaAllocator = null,
    destination: ?Destination = null,
    /// The login that passed the user check. Its user id is owned by `alloc`.
    checked_login: ?CheckedLogin = null,
    /// Keys are owned by `alloc`.
    marks: std.ArrayList(MarkEntry) = .empty,

    pub fn create(alloc: std.mem.Allocator) std.mem.Allocator.Error!*Slot {
        const slot = try alloc.create(Slot);
        slot.* = .{ .alloc = alloc };
        return slot;
    }

    pub fn destroy(self: *Slot) void {
        const alloc = self.alloc;
        if (self.checked_login) |checked| {
            alloc.free(checked.user_id);
            if (checked.default_team_id) |team| alloc.free(team);
        }
        for (self.marks.items) |item| alloc.free(item.key);
        self.marks.deinit(alloc);
        if (self.destination_arena) |*arena| arena.deinit();
        alloc.destroy(self);
    }

    /// Copies `destination` into the slot (U10). The copy is made before the
    /// mutex is taken, and the strings it replaces are freed under the mutex.
    pub fn setDestination(self: *Slot, destination: Destination) std.mem.Allocator.Error!void {
        var arena = std.heap.ArenaAllocator.init(self.alloc);
        errdefer arena.deinit();
        const copy = try copyInto(arena.allocator(), destination);

        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.destination_arena) |*old| old.deinit();
        self.destination_arena = arena;
        self.destination = copy;
    }

    /// A copy of the destination in `arena`, or null when none is set (U10).
    /// The copy stays valid after a later `setDestination`.
    pub fn currentDestination(self: *Slot, arena: std.mem.Allocator) std.mem.Allocator.Error!?Destination {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const current = self.destination orelse return null;
        return try copyInto(arena, current);
    }

    /// Keeps the login that passed the user check (R5): its token's hash and its user id. The copy is
    /// made before the mutex is taken, and the copy it replaces is freed under the mutex.
    pub fn storeChecked(self: *Slot, token_hash: TokenHash, user_id: []const u8) std.mem.Allocator.Error!void {
        return self.storeCheckedUser(token_hash, user_id, null);
    }

    pub fn storeCheckedUser(
        self: *Slot,
        token_hash: TokenHash,
        user_id: []const u8,
        default_team_id: ?[]const u8,
    ) std.mem.Allocator.Error!void {
        const copy = try self.alloc.dupe(u8, user_id);
        errdefer self.alloc.free(copy);
        const team_copy = if (default_team_id) |team| try self.alloc.dupe(u8, team) else null;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.checked_login) |old| {
            self.alloc.free(old.user_id);
            if (old.default_team_id) |team| self.alloc.free(team);
        }
        self.checked_login = .{ .token_hash = token_hash, .user_id = copy, .default_team_id = team_copy };
    }

    pub fn checkedDefaultTeam(self: *Slot, token_hash: TokenHash, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, &checked.token_hash, &token_hash)) return null;
        const team = checked.default_team_id orelse return null;
        return try arena.dupe(u8, team);
    }

    /// The checked user id, in `arena`, when `token_hash` is the checked login's token.
    pub fn checkedUser(self: *Slot, token_hash: TokenHash, arena: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, &checked.token_hash, &token_hash)) return null;
        return try arena.dupe(u8, checked.user_id);
    }

    /// The hash of the checked login, when that login belongs to `user_id`. Placement passes it to
    /// the runner, so the placement never reads the login again (V1).
    pub fn checkedHashFor(self: *Slot, user_id: []const u8) ?TokenHash {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const checked = self.checked_login orelse return null;
        if (!std.mem.eql(u8, checked.user_id, user_id)) return null;
        return checked.token_hash;
    }

    /// The first call gets `owner` and runs the setup. Every other call gets
    /// `wait` (U3). The owner calls `end` on every path.
    pub fn begin(self: *Slot) Begin {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (self.flight_running) return .wait;
        self.flight_running = true;
        return .owner;
    }

    /// Ends the setup that `begin` gave the owner, on success or failure, and
    /// wakes every waiter. A woken waiter calls `begin` again and may become the
    /// owner.
    pub fn end(self: *Slot) void {
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.flight_running = false;
        self.flight_ended.broadcast(io_mod.getIo());
    }

    /// Waits until the running setup ends (`finished`) or `cancel` is set
    /// (`canceled`). The cancel flag is checked at least every `wait_poll_ms`.
    pub fn wait(self: *Slot, cancel: *const std.atomic.Value(bool)) WaitResult {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const poll: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(wait_poll_ms), .clock = .awake } };
        while (self.flight_running) {
            if (cancel.load(.acquire)) return .canceled;
            self.flight_ended.waitTimeout(io, &self.mutex, poll) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return .canceled,
            };
        }
        return .finished;
    }

    /// The mark `session_key` holds for `turn_id` (U4). A null key is a call that
    /// has no session key, such as a sub-agent call (U2): it reads no mark. Turn 0
    /// means no active turn: it reads the mark and never clears it. A mark from
    /// another turn of the session is cleared and reads as none, so the new turn
    /// asks again.
    pub fn markFor(self: *Slot, session_key: ?[]const u8, turn_id: u64) setup.Mark {
        const session = session_key orelse return .none;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        const idx = self.findMarkIndexLocked(session) orelse return .none;
        const entry = self.marks.items[idx].entry;
        if (turn_id == 0 or entry.turn_id == turn_id) return entry.mark;
        self.removeMarkAtLocked(idx);
        return .none;
    }

    /// Records the mark that a declined or unanswered setup leaves for
    /// `session_key` in `turn_id`. `none` clears it. A null key is a no-op (U2).
    /// A mark belongs to a turn, so turn 0 is refused.
    pub fn recordMark(self: *Slot, session_key: ?[]const u8, turn_id: u64, mark: setup.Mark) RecordError!void {
        const session = session_key orelse return;
        if (turn_id == 0) return error.NoActiveTurn;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        if (mark == .none) return self.removeMarkLocked(session);
        if (self.findMarkIndexLocked(session)) |idx| {
            self.marks.items[idx].entry = .{ .turn_id = turn_id, .mark = mark };
            return;
        }
        const key = try self.alloc.dupe(u8, session);
        errdefer self.alloc.free(key);
        try self.marks.append(self.alloc, .{ .key = key, .entry = .{ .turn_id = turn_id, .mark = mark } });
    }

    /// Removes the mark that `session_key` holds, when that session ends, so the marks of ended
    /// sessions do not build up in a long process. A null key is a no-op (U2).
    pub fn forgetSession(self: *Slot, session_key: ?[]const u8) void {
        const session = session_key orelse return;
        self.mutex.lockUncancelable(io_mod.getIo());
        defer self.mutex.unlock(io_mod.getIo());
        self.removeMarkLocked(session);
    }

    fn findMarkIndexLocked(self: *const Slot, session: []const u8) ?usize {
        for (self.marks.items, 0..) |item, idx| {
            if (std.mem.eql(u8, item.key, session)) return idx;
        }
        return null;
    }

    fn removeMarkLocked(self: *Slot, session: []const u8) void {
        const idx = self.findMarkIndexLocked(session) orelse return;
        self.removeMarkAtLocked(idx);
    }

    fn removeMarkAtLocked(self: *Slot, idx: usize) void {
        const removed = self.marks.swapRemove(idx);
        self.alloc.free(removed.key);
    }
};

/// Copies every string of `destination` into `alloc`, which must be an arena.
fn copyInto(alloc: std.mem.Allocator, destination: Destination) std.mem.Allocator.Error!Destination {
    return .{
        .team_id = try alloc.dupe(u8, destination.team_id),
        .team_slug = try alloc.dupe(u8, destination.team_slug),
        .project_id = try alloc.dupe(u8, destination.project_id),
        .project_name = try alloc.dupe(u8, destination.project_name),
        .user_id = try alloc.dupe(u8, destination.user_id),
    };
}

const Flight = struct {
    slot: *Slot,
    dest: Destination,
    owner_began: std.Io.Event = .unset,
    waiter_began: std.Io.Event = .unset,
    release_owner: std.Io.Event = .unset,
    owner_begin: Begin = .wait,
    waiter_begin: Begin = .owner,
    waiter_result: WaitResult = .canceled,
    waiter_saw_destination: bool = false,
    failure: ?anyerror = null,
    cancel: std.atomic.Value(bool) = .init(false),

    fn owner(self: *Flight) void {
        const io = io_mod.getIo();
        self.owner_begin = self.slot.begin();
        self.owner_began.set(io);
        self.release_owner.waitUncancelable(io);
        if (self.owner_begin == .owner) self.slot.setDestination(self.dest) catch |err| {
            self.failure = err;
        };
        self.slot.end();
    }
};
