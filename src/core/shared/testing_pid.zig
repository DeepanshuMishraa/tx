//! Test-only: the process id a test's child reported, read before the test signals it. `kill(0, sig)` signals the
//! test's own process group, `kill(-1, sig)` every process of the user, and `-pid` overflows for `minInt(pid_t)`, so
//! a report that does not name one process fails the test before any signal is sent. No test starts pid 1, the
//! system's first process, and a child in a pid namespace of its own reports itself as 1, so 1 fails too: negated
//! for its group, it would be `kill(-1, sig)`.

const std = @import("std");

/// The process id in `text`, without the whitespace around it, when it names one process.
pub fn parse(text: []const u8) error{NotOneProcess}!std.posix.pid_t {
    const pid = std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \t\r\n"), 10) catch return error.NotOneProcess;
    return check(pid);
}

/// `pid` itself, when it names one process: above 1. Zero and negative numbers name groups, and 1 is the system's
/// first process.
pub fn check(pid: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    if (pid <= 1) return error.NotOneProcess;
    return pid;
}

/// The `kill` target for the process group that `leader` leads: `-leader`, when that names one group.
pub fn group(leader: std.posix.pid_t) error{NotOneProcess}!std.posix.pid_t {
    _ = try check(leader);
    return -leader;
}
