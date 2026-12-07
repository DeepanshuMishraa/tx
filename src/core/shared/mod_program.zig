const std = @import("std");

pub const ResolveError = std.mem.Allocator.Error || error{
    InvalidProgram,
    PathTooLong,
};

/// Resolves a mod program path against `base_dir`: bare command names stay as
/// written (except `.` and `..`, which are refused when `base_dir != null`),
/// absolute paths stay as written, and relative paths containing `/` resolve
/// inside `base_dir` while refusing any `..` segment or trailing `/`. When
/// `base_dir` is null (non-mod settings), any relative path containing `/` is
/// refused. Caller owns the returned slice.
pub fn resolve(alloc: std.mem.Allocator, program: []const u8, base_dir: ?[]const u8) ResolveError![]u8 {
    if (program.len == 0 or std.mem.findScalar(u8, program, 0) != null) return error.InvalidProgram;
    if (program[0] != '/' and std.mem.findScalar(u8, program, '/') != null) {
        const base = base_dir orelse return error.InvalidProgram;
        if (hasDotDotSegment(program) or program[program.len - 1] == '/') return error.InvalidProgram;
        const resolved = try std.Io.Dir.path.resolve(alloc, &.{ base, program });
        if (resolved.len > std.Io.Dir.max_path_bytes) {
            alloc.free(resolved);
            return error.PathTooLong;
        }
        return resolved;
    }
    if (base_dir != null and (std.mem.eql(u8, program, ".") or std.mem.eql(u8, program, ".."))) {
        return error.InvalidProgram;
    }
    return alloc.dupe(u8, program);
}

fn hasDotDotSegment(path: []const u8) bool {
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, "..")) return true;
    }
    return false;
}
