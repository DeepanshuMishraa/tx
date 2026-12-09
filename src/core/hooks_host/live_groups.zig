//! The hook process groups tx has started and not yet reaped. They are in the
//! one list of the children tx started (`process_group`), each with the
//! runtime that started it, so a runtime's end stops only its own hooks and a
//! cancel stops the hooks of every runtime, never a child of tx's own.
//! Nothing here allocates, locks, or traces.

const std = @import("std");
const process_group = @import("../shared/process_group.zig");

/// The runtime that started a group. `newOwner` gives each runtime its own, and 0 belongs to none.
pub const Owner = process_group.Owner;

const owner_limit = process_group.owner_limit;

/// The counter `newOwner` takes from. It starts at 1, so no runtime gets 0.
var owner_counter: std.atomic.Value(u32) = .init(1);

/// Gives a runtime an owner that no other runtime in this process has. Never 0.
pub fn newOwner() Owner {
    while (true) {
        const owner = owner_counter.fetchAdd(1, .monotonic) % owner_limit;
        if (owner != 0) return owner;
    }
}

/// Stops every hook group, whatever runtime started it, and no child of tx's
/// own: for `tx ask`'s Ctrl+C, a cancel (`tests/tla/recovery/HeadlessClose.tla`
/// CancelScope). Signal-safe: it only loads atomics and calls `kill(2)`.
pub fn killAll() void {
    process_group.killTurnChildren();
}

/// Stops the hook groups that `owner` started, and no other child. It has
/// the same signal-safe constraints as `killAll`.
pub fn killOwned(owner: Owner) void {
    process_group.killOwned(owner);
}
