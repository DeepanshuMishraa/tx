const std = @import("std");

/// Overwrite an owned secret before returning its allocation to the allocator.
pub noinline fn zeroAndFree(alloc: std.mem.Allocator, value: []u8) void {
    if (value.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(value));
    alloc.free(value);
}

/// `Allocator.print` for text that holds a secret, such as a bearer header.
/// The text grows as it is written, and each block the growth gives back
/// holds part of the secret, so it is built through `Wiping`. The caller
/// frees the result with `zeroAndFree`.
pub fn allocPrint(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error![]u8 {
    var wiping: Wiping = .init(alloc);
    return wiping.allocator().print(fmt, args);
}

/// `reader.allocRemaining` for a body that may quote a secret, such as a
/// provider's error body that echoes the key it refused. The body grows as it
/// is read, so it is read through `Wiping`: each block the growth gives back,
/// and the partial body on any error, is wiped first. The caller frees the
/// result with `zeroAndFree`.
pub fn allocRemaining(alloc: std.mem.Allocator, reader: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.LimitedAllocError![]u8 {
    var wiping: Wiping = .init(alloc);
    return reader.allocRemaining(wiping.allocator(), limit);
}

/// An allocator for memory that may hold a secret: a std.json parse of a
/// token reply or an auth file, the writer of a request body or a saved
/// session, or a buffer that reads one. Every block it gives back to `child`
/// is wiped first. `free` overwrites the whole block, and `resize` and
/// `remap` succeed only for growth in place, so a block that has to move or
/// shrink is copied by its caller and the old block wiped and freed, never
/// handed to a realloc that frees it as it is. Blocks come straight from
/// `child`, so a caller may free a result through `child` with
/// `zeroAndFree` (`tests/tla/secret/SecretWipe.tla` NoSecretReleased).
pub const Wiping = struct {
    child: std.mem.Allocator,

    pub fn init(child: std.mem.Allocator) Wiping {
        return .{ .child = child };
    }

    pub fn allocator(self: *Wiping) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        // A shrink would give its tail back unwiped.
        if (new_len < memory.len) return false;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, @volatileCast(memory));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};
