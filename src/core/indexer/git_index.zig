//! git's index file (`.git/index`) read as data: which paths are tracked and
//! which are gitlinks (submodules). Versions 2 to 4 and SHA-1 or SHA-256
//! object ids are supported. Every read is bounds-checked, so a truncated or
//! hostile file is reported as unreadable instead of being trusted.

const std = @import("std");
const bounded_read = @import("bounded_read.zig");

const Allocator = std.mem.Allocator;

/// The index is never read beyond this size.
const max_index_bytes: usize = 128 * 1024 * 1024;

const mode_type_mask: u32 = 0o170000;
const mode_gitlink: u32 = 0o160000;

pub const Entry = struct {
    /// Relative to the worktree root, as stored in the index.
    path: []const u8,
    gitlink: bool,
};

pub const Index = struct {
    /// In index order (sorted by path). Unmerged paths appear once.
    entries: []const Entry,
    /// The file's bytes when `read` loaded them, which entry paths may borrow.
    data: []const u8 = &.{},
};

pub const Outcome = union(enum) {
    /// No index file: a repository with nothing staged yet.
    missing,
    index: Index,
    /// Static string naming why the index cannot be used.
    unavailable: []const u8,
};

pub const HashFormat = enum { sha1, sha256 };

/// Reads the index at the absolute `path`. The file's bytes come from
/// `data_alloc` and are returned as `Index.data`, which the entries may
/// borrow; the caller frees it once it is done with the entries. Everything
/// else belongs to `arena`.
pub fn read(arena: Allocator, data_alloc: Allocator, path: []const u8, hash: HashFormat) Allocator.Error!Outcome {
    const data = switch (try bounded_read.readAbsolute(data_alloc, path, max_index_bytes)) {
        .content => |bytes| bytes,
        .missing => return .missing,
        .unavailable => |reason| return .{ .unavailable = reason },
    };
    const outcome = parse(arena, data, hash) catch |err| {
        data_alloc.free(data);
        return err;
    };
    switch (outcome) {
        .index => |index| return .{ .index = .{ .entries = index.entries, .data = data } },
        .missing, .unavailable => {
            data_alloc.free(data);
            return outcome;
        },
    }
}

const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    fn take(self: *Reader, len: usize) ?[]const u8 {
        if (len > self.data.len - self.pos) return null;
        const bytes = self.data[self.pos .. self.pos + len];
        self.pos += len;
        return bytes;
    }

    fn int(self: *Reader, comptime T: type) ?T {
        const bytes = self.take(@sizeOf(T)) orelse return null;
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .big);
    }

    /// git's decode_varint, used by v4 path compression.
    fn varint(self: *Reader) ?usize {
        var byte = (self.take(1) orelse return null)[0];
        var value: usize = byte & 0x7f;
        while (byte & 0x80 != 0) {
            value = std.math.add(usize, value, 1) catch return null;
            if (value > std.math.maxInt(usize) >> 7) return null;
            byte = (self.take(1) orelse return null)[0];
            value = (value << 7) | (byte & 0x7f);
        }
        return value;
    }
};

pub fn parse(arena: Allocator, data: []const u8, hash: HashFormat) Allocator.Error!Outcome {
    const hash_len: usize = switch (hash) {
        .sha1 => 20,
        .sha256 => 32,
    };
    if (data.len < 12 + hash_len) return .{ .unavailable = "index_truncated" };
    // The trailing checksum is not verified; every field below is bounds-checked.
    var reader: Reader = .{ .data = data[0 .. data.len - hash_len] };
    const signature = reader.take(4).?;
    if (!std.mem.eql(u8, signature, "DIRC")) return .{ .unavailable = "index_signature" };
    const version = reader.int(u32).?;
    if (version < 2 or version > 4) return .{ .unavailable = "index_version" };
    const count = reader.int(u32).?;
    // The smallest v4 entry is 40 + hash + 2 + 1 + 1 bytes.
    if (count > (reader.data.len - reader.pos) / (44 + hash_len)) return .{ .unavailable = "index_truncated" };

    const entries = try arena.alloc(Entry, count);
    var kept: usize = 0;
    var previous: []const u8 = "";
    var path_buffer: std.ArrayList(u8) = .empty;
    for (0..count) |_| {
        const start = reader.pos;
        _ = reader.take(24) orelse return .{ .unavailable = "index_truncated" };
        const mode = reader.int(u32) orelse return .{ .unavailable = "index_truncated" };
        _ = reader.take(12 + hash_len) orelse return .{ .unavailable = "index_truncated" };
        const flags = reader.int(u16) orelse return .{ .unavailable = "index_truncated" };
        if (flags & 0x4000 != 0) {
            if (version < 3) return .{ .unavailable = "index_extended_flags" };
            _ = reader.int(u16) orelse return .{ .unavailable = "index_truncated" };
        }
        const stage = (flags >> 12) & 0x3;

        const path: []const u8 = if (version == 4) blk: {
            const strip = reader.varint() orelse return .{ .unavailable = "index_prefix" };
            if (strip > previous.len) return .{ .unavailable = "index_prefix" };
            const rest = reader.data[reader.pos..];
            const end = std.mem.findScalar(u8, rest, 0) orelse return .{ .unavailable = "index_truncated" };
            path_buffer.clearRetainingCapacity();
            try path_buffer.appendSlice(arena, previous[0 .. previous.len - strip]);
            try path_buffer.appendSlice(arena, rest[0..end]);
            reader.pos += end + 1;
            break :blk try arena.dupe(u8, path_buffer.items);
        } else blk: {
            const rest = reader.data[reader.pos..];
            const end = std.mem.findScalar(u8, rest, 0) orelse return .{ .unavailable = "index_truncated" };
            const name = rest[0..end];
            // Entries are padded with 1 to 8 NUL bytes to a multiple of 8.
            const fixed = reader.pos - start;
            const size = (fixed + name.len + 8) & ~@as(usize, 7);
            if (size > reader.data.len - start) return .{ .unavailable = "index_truncated" };
            reader.pos = start + size;
            break :blk name;
        };
        previous = path;
        if (path.len == 0) return .{ .unavailable = "index_empty_path" };
        // Unmerged paths carry stages 1 to 3 in sequence; keep the first.
        if (stage != 0 and kept > 0 and std.mem.eql(u8, entries[kept - 1].path, path)) continue;
        entries[kept] = .{ .path = path, .gitlink = mode & mode_type_mask == mode_gitlink };
        kept += 1;
    }

    // Extensions follow the entries. One starting with an upper-case letter is
    // optional; any other is required and changes how entries must be read.
    while (reader.pos < reader.data.len) {
        const name = reader.take(4) orelse return .{ .unavailable = "index_truncated" };
        const size = reader.int(u32) orelse return .{ .unavailable = "index_truncated" };
        if (!std.ascii.isUpper(name[0])) {
            if (std.mem.eql(u8, name, "link")) return .{ .unavailable = "index_split" };
            if (std.mem.eql(u8, name, "sdir")) return .{ .unavailable = "index_sparse" };
            return .{ .unavailable = "index_required_extension" };
        }
        _ = reader.take(size) orelse return .{ .unavailable = "index_truncated" };
    }
    return .{ .index = .{ .entries = entries[0..kept] } };
}
