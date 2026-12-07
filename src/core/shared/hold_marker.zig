//! The marker file a test hold writes to tell its test that fx is held there.
//! A hold reads the marker's path from the environment, so the marker is
//! always a new file. fx never opens what already sits at that path: opening
//! a FIFO for writing would block fx until something reads it, and a stale
//! file or a symlink would be written through.
const std = @import("std");
const io_mod = @import("io.zig");

const private_file_permissions = std.Io.File.Permissions.fromMode(0o600);

/// Creates `path` with owner-only permissions, writes `contents`, and syncs
/// it. Fails with `error.PathAlreadyExists` when anything is at `path`.
pub fn write(path: []const u8, contents: []const u8) !void {
    var file = try std.Io.Dir.createFileAbsolute(io_mod.getIo(), path, .{
        .exclusive = true,
        .truncate = false,
        .permissions = private_file_permissions,
    });
    defer file.close(io_mod.getIo());
    try file.writeStreamingAll(io_mod.getIo(), contents);
    try file.sync(io_mod.getIo());
}
