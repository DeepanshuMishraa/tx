//! The standard variables that describe the user's terminal: `NO_COLOR`
//! (no-color.org) and `TERM=dumb`. Every output path asks these, so help,
//! `fx ask`, and the interactive session agree. `SSH_CONNECTION` and
//! `SSH_TTY` say that the terminal is on another machine.

const builtin = @import("builtin");
const std = @import("std");
const io_mod = @import("io.zig");

/// `NO_COLOR` set to anything but the empty string turns color off.
pub fn noColorValue(value: ?[]const u8) bool {
    return nonEmpty(value);
}

/// `TERM=dumb` names a terminal without color or cursor movement.
pub fn dumbTerminalValue(value: ?[]const u8) bool {
    const term = value orelse return false;
    return std.mem.eql(u8, term, "dumb");
}

/// sshd sets `SSH_CONNECTION` for every session and `SSH_TTY` when it
/// allocates a terminal.
fn sshSessionValues(connection: ?[]const u8, tty: ?[]const u8) bool {
    return nonEmpty(connection) or nonEmpty(tty);
}

pub fn noColor() bool {
    return noColorValue(io_mod.getenv("NO_COLOR"));
}

pub fn dumbTerminal() bool {
    return dumbTerminalValue(io_mod.getenv("TERM"));
}

/// Color is off when either variable says so.
pub fn colorDisabled() bool {
    return noColor() or dumbTerminal();
}

/// Whether stdout is a terminal, not a pipe or a file.
pub fn stdoutIsTerminal() bool {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return false;
    return std.c.isatty(std.posix.STDOUT_FILENO) != 0;
}

/// The width of the terminal stdout writes to, in columns; null when stdout
/// is not a terminal or the terminal does not say.
pub fn stdoutColumns() ?usize {
    return terminalColumns(std.posix.STDOUT_FILENO);
}

/// `stdoutColumns`, for the terminal stderr writes to.
pub fn stderrColumns() ?usize {
    return terminalColumns(std.posix.STDERR_FILENO);
}

fn terminalColumns(fd: std.posix.fd_t) ?usize {
    if (comptime builtin.target.os.tag == .windows or !builtin.link_libc) return null;

    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    const req: c_int = @intCast(std.c.T.IOCGWINSZ);
    const rc = std.c.ioctl(fd, req, &ws);
    if (rc == -1 or ws.col == 0) return null;
    return @intCast(ws.col);
}

/// Whether fx runs over SSH, so the user's terminal and clipboard are on
/// another machine.
pub fn sshSession() bool {
    return sshSessionValues(io_mod.getenv("SSH_CONNECTION"), io_mod.getenv("SSH_TTY"));
}

fn nonEmpty(value: ?[]const u8) bool {
    const set = value orelse return false;
    return set.len > 0;
}
