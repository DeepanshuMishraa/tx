//! fx's TCP connect for the process `std.Io`.
//!
//! Zig 0.17's `std.Io.Threaded` calls connect(2) again when a blocking
//! connect returns EINTR (`posixConnect` in lib/std/Io/Threaded.zig). An
//! interrupted connect keeps going in the kernel, so the second call returns
//! EALREADY, which std reports as `error.ConnectionPending`, or EISCONN, which
//! std treats as a programmer bug: a panic in Debug builds and
//! `error.Unexpected` in release builds. The EINTR comes from std itself: it
//! cancels a task by sending SIGIO to the thread that runs it, and a late
//! signal can reach that thread's next task. `HostName.connect` cancels a task
//! on every connect, so many HTTP connects at once hit this, as when fx starts
//! many HTTP MCP servers together.
//!
//! This connect calls connect(2) once per socket. The socket is non-blocking
//! while it connects: fx waits for it with poll(2) in short slices, checks for
//! cancelation between them, reads the result with SO_ERROR, and returns a
//! blocking socket, as std's own connect does.
//!
//! A connect that fails with `error.Unexpected` notes its errno in
//! `os_errors.zig` for `/trace`.
//!
//! Remove this file and its use in `io.zig` once fx builds with a Zig whose
//! `posixConnect` no longer calls connect(2) after EINTR
//! (https://codeberg.org/ziglang/zig/issues/31391), and let `os_errors.wrap`
//! note failed connects instead.
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const os_errors = @import("os_errors.zig");

const posix = std.posix;
const net = std.Io.net;
const Threaded = std.Io.Threaded;

const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

/// How long one poll(2) waits before the connect, or `net_proxy`'s wait for
/// a CONNECT reply, checks for cancelation.
pub const cancel_check_ms = 20;

// Installed before threads start, like the Darwin process adapter.
var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

/// `inner` with fx's connect in place of its `netConnectIp`. The vtable is
/// process storage, so every call must pass the same `inner` vtable.
pub fn wrap(inner: std.Io) std.Io {
    if (comptime !supported) return inner;
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.netConnectIp = netConnectIp;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

/// Whether `tunnelHost` connects reach `takeTunnel`. False where `wrap`
/// keeps std's own connect.
pub const tunnels_supported = supported;

/// The host a proxied TLS connection asks std to connect to. It is in the
/// IPv6 discard prefix (RFC 6666), and fx never connects to it: a connect
/// to it gets the socket of an open proxy tunnel or fails.
///
/// std's TLS connection can only be made on a socket that std connects
/// itself (`std.http.Client.Connection.Tls.create` is private), and
/// Zig 0.17.1 neither starts TLS on a CONNECT tunnel nor sends
/// Proxy-Authorization on it. So `net_proxy` opens the tunnel, puts its socket
/// here under a port number, and asks std for a TLS connection to
/// `tunnel_host` on that port. Remove this once fx builds with a Zig whose
/// `std.http.Client.connectProxied` does both
/// (https://codeberg.org/ziglang/zig/issues/35294).
pub const tunnel_host = "100::";
const tunnel_ip6: [16]u8 = .{ 0x01, 0x00 } ++ @as([14]u8, @splat(0));

const TunnelSlot = struct { port: u16, socket: net.Socket };
const max_tunnels = 32;
var tunnel_lock: std.Io.Mutex = .init;
var tunnel_slots: [max_tunnels]?TunnelSlot = @splat(null);

/// Keeps `socket` until `takeTunnel` or `dropTunnel` and returns its port.
/// The port is random and unused, so a host that also resolves to
/// `tunnel_host` cannot name a live tunnel by counting.
/// Fails when every slot is in use; the caller still owns `socket` then.
pub fn putTunnel(io: std.Io, socket: net.Socket) error{TooManyTunnels}!u16 {
    tunnel_lock.lockUncancelable(io);
    defer tunnel_lock.unlock(io);
    const free = for (&tunnel_slots) |*slot| {
        if (slot.* == null) break slot;
    } else return error.TooManyTunnels;
    const port = while (true) {
        var bytes: [2]u8 = undefined;
        io.random(&bytes);
        const candidate = std.mem.readInt(u16, &bytes, .little);
        if (candidate != 0 and !tunnelPortInUse(candidate)) break candidate;
    };
    free.* = .{ .port = port, .socket = socket };
    return port;
}

fn tunnelPortInUse(port: u16) bool {
    for (tunnel_slots) |slot| {
        if (slot) |kept| if (kept.port == port) return true;
    }
    return false;
}

fn takeTunnel(io: std.Io, port: u16) ?net.Socket {
    tunnel_lock.lockUncancelable(io);
    defer tunnel_lock.unlock(io);
    for (&tunnel_slots) |*slot| {
        const kept = slot.* orelse continue;
        if (kept.port != port) continue;
        slot.* = null;
        return kept.socket;
    }
    return null;
}

/// Closes the socket kept under `port` when no connect took it.
pub fn dropTunnel(io: std.Io, port: u16) void {
    const socket = takeTunnel(io, port) orelse return;
    socket.close(io);
    debug_trace.logf("proxy", "event=tunnel_dropped port={d} reason=not_taken", .{port});
}

fn isTunnelAddress(address: *const net.IpAddress) ?u16 {
    return switch (address.*) {
        .ip6 => |a| if (std.mem.eql(u8, &a.bytes, &tunnel_ip6)) a.port else null,
        .ip4 => null,
    };
}

fn netConnectIp(
    userdata: ?*anyopaque,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    const inner = wrapped_inner.?;
    const io: std.Io = .{ .userdata = userdata, .vtable = inner };
    if (isTunnelAddress(address)) |port| {
        // Never a real connect, also with no tunnel kept under `port`.
        if (takeTunnel(io, port)) |socket| return socket;
        debug_trace.logf("proxy", "event=tunnel_connect_refused port={d} reason=no_tunnel", .{port});
        return error.ConnectionRefused;
    }
    // std doesn't implement connect timeouts yet; those stay with std.
    if (options.timeout != .none or !std.options.networking) return inner.netConnectIp(userdata, address, options);
    unexpected_errno = 0;
    return connect(io, address, options) catch |err| {
        if (err == error.Unexpected) os_errors.note(io, .connect, unexpected_errno);
        return err;
    };
}

/// The errno behind the newest `error.Unexpected` this thread's connect
/// returned. A failed connect's errno comes from SO_ERROR, not libc's
/// `errno`, so the connect keeps it here for `os_errors`.
threadlocal var unexpected_errno: u16 = 0;

fn unexpected(err: posix.E) error{Unexpected} {
    unexpected_errno = @backingInt(err);
    return posix.unexpectedErrno(err);
}

/// Connects a new socket to `address`. Waits until the connection is made,
/// fails, or the task is canceled, and ends with `error.Canceled` within about
/// `cancel_check_ms` of a cancel request. The caller owns the socket.
fn connect(
    io: std.Io,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    return connectWith(startConnect, io, address, options);
}

/// The call that starts the kernel's connect on `fd`. Tests give `connectWith`
/// a stand-in, to make a connect that fails at once or never ends.
fn startConnect(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    return posix.errno(posix.system.connect(fd, address, length));
}

/// `connect` with `start` as the call that starts the kernel's connect.
fn connectWith(
    comptime start: anytype,
    io: std.Io,
    address: *const net.IpAddress,
    options: net.IpAddress.ConnectOptions,
) net.IpAddress.ConnectError!net.Socket {
    try io.checkCancel();
    const fd = try openSocket(Threaded.posixAddressFamily(address), options);
    const socket = connectOpened(start, io, fd, address) catch |err| {
        // The line comes before the close: a closed descriptor's number can go to
        // another thread's connect, whose lines would then mix with these.
        traceConnect(fd, "done", resultName(err));
        Threaded.closeFd(fd);
        return err;
    };
    traceConnect(fd, "done", "ok");
    return socket;
}

/// Connects the open socket `fd` and returns it blocking. The caller closes
/// `fd` when this fails.
fn connectOpened(
    comptime start: anytype,
    io: std.Io,
    fd: posix.fd_t,
    address: *const net.IpAddress,
) net.IpAddress.ConnectError!net.Socket {
    var storage: Threaded.PosixAddress = undefined;
    const length = Threaded.addressToPosix(address, &storage);
    // One `start` line for each call of the kernel's connect, so a second call on a socket
    // shows as a second line before its `done`, and everything that can fail after it ends in a `done`.
    traceConnect(fd, "start", null);
    switch (start(fd, &storage.any, length)) {
        .SUCCESS => {},
        // Interrupted or not, the connection goes on in the kernel.
        .INTR => {
            traceConnect(fd, "intr", null);
            try awaitConnected(io, fd);
        },
        .INPROGRESS => try awaitConnected(io, fd),
        else => |err| return connectError(err),
    }
    try setBlocking(fd);
    return .{ .handle = fd, .address = try localAddress(fd) };
}

/// One FX_TRACE line per event under the scope `net`: the descriptor and the
/// outcome, never an address. tests/tla/drivers/mcp_host/connect.test.ts reads
/// them and has TLC check each socket against tests/tla/mcp_host/Connect.tla.
fn traceConnect(fd: posix.fd_t, comptime event: []const u8, result: ?[]const u8) void {
    if (result) |name| {
        debug_trace.logf("net", "connect fd={d} event=" ++ event ++ " result={s}", .{ fd, name });
    } else {
        debug_trace.logf("net", "connect fd={d} event=" ++ event, .{fd});
    }
}

fn resultName(err: net.IpAddress.ConnectError) []const u8 {
    return switch (err) {
        error.Canceled => "canceled",
        error.ConnectionRefused => "refused",
        else => "other",
    };
}

fn awaitConnected(io: std.Io, fd: posix.fd_t) net.IpAddress.ConnectError!void {
    while (true) {
        var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
        const ready = posix.system.poll(&fds, fds.len, cancel_check_ms);
        switch (posix.errno(ready)) {
            .SUCCESS => if (ready > 0) return socketError(fd),
            .INTR => traceConnect(fd, "intr", null),
            .AGAIN, .NOMEM => return error.SystemResources,
            else => |err| return unexpected(err),
        }
        try io.checkCancel();
    }
}

/// The result of the finished connect on `fd`.
fn socketError(fd: posix.fd_t) net.IpAddress.ConnectError!void {
    var value: c_int = 0;
    var length: posix.socklen_t = @sizeOf(c_int);
    switch (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.ERROR, @ptrCast(&value), &length))) {
        .SUCCESS => {},
        else => |err| return unexpected(err),
    }
    if (value == 0) return;
    return socketErrorFromCode(value);
}

fn socketErrorFromCode(code: c_int) net.IpAddress.ConnectError!void {
    const err = errnoFromCode(code) orelse return error.Unexpected;
    return connectError(err);
}

/// The errno for a socket error code, or null when the code does not fit the
/// errno type. A socket error is an errno, so only a bad value gets here.
fn errnoFromCode(code: c_int) ?posix.E {
    const Backing = @typeInfo(posix.E).@"enum".tag_type;
    const backing = std.math.cast(Backing, code) orelse return null;
    return @fromBackingInt(backing);
}

/// The errors std's `posixConnect` reports for a failed connect. EPERM, which
/// Linux returns for a firewall rule, is `error.AccessDenied` here.
fn connectError(err: posix.E) net.IpAddress.ConnectError {
    return switch (err) {
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .AGAIN => error.WouldBlock,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        .ACCES, .PERM => error.AccessDenied,
        .NETDOWN => error.NetworkDown,
        .NOBUFS, .NOMEM => error.SystemResources,
        else => unexpected(err),
    };
}

/// A socket like the one std's connect opens: close-on-exec. It is non-blocking while it connects.
fn openSocket(family: posix.sa_family_t, options: net.IpAddress.ConnectOptions) net.IpAddress.ConnectError!posix.fd_t {
    const mode, const protocol = try Threaded.posixSocketModeProtocol(family, options.mode, options.protocol);
    const flags: u32 = mode | if (Threaded.socket_flags_unsupported) 0 else posix.SOCK.CLOEXEC;
    while (true) {
        const rc = posix.system.socket(family, flags, protocol);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                const fd: posix.fd_t = @intCast(rc);
                errdefer Threaded.closeFd(fd);
                if (Threaded.socket_flags_unsupported) try setCloexec(fd);
                try setNonblocking(fd);
                return fd;
            },
            .INTR => continue,
            .AFNOSUPPORT => return error.AddressFamilyUnsupported,
            .INVAL => return error.ProtocolUnsupportedBySystem,
            .MFILE => return error.ProcessFdQuotaExceeded,
            .NFILE => return error.SystemFdQuotaExceeded,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .PROTONOSUPPORT => return error.ProtocolUnsupportedByAddressFamily,
            .PROTOTYPE => return error.SocketModeUnsupported,
            else => |err| return unexpected(err),
        }
    }
}

const nonblock_flag: usize = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");

/// Closes `fd` when the process runs another program.
pub fn setCloexec(fd: posix.fd_t) error{Unexpected}!void {
    _ = try fcntl(fd, posix.F.SETFD, posix.FD_CLOEXEC);
}

/// Makes calls on `fd` return instead of waiting.
pub fn setNonblocking(fd: posix.fd_t) error{Unexpected}!void {
    const flags = try fcntl(fd, posix.F.GETFL, 0);
    _ = try fcntl(fd, posix.F.SETFL, flags | nonblock_flag);
}

/// Makes calls on `fd` wait until they can finish.
pub fn setBlocking(fd: posix.fd_t) error{Unexpected}!void {
    const flags = try fcntl(fd, posix.F.GETFL, 0);
    _ = try fcntl(fd, posix.F.SETFL, flags & ~nonblock_flag);
}

/// fcntl(2), called again when a signal interrupts it.
fn fcntl(fd: posix.fd_t, command: c_int, arg: usize) error{Unexpected}!usize {
    while (true) {
        const rc = posix.system.fcntl(fd, command, arg);
        switch (posix.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            else => |err| return unexpected(err),
        }
    }
}

fn localAddress(fd: posix.fd_t) error{Unexpected}!net.IpAddress {
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    while (true) switch (posix.errno(posix.system.getsockname(fd, &storage.any, &length))) {
        .SUCCESS => return Threaded.addressFromPosix(&storage),
        .INTR => continue,
        else => |err| return unexpected(err),
    };
}

const testing = std.testing;

/// A connected socket pair whose `fds[0]` is not writable because its peer
/// reads nothing: a stand-in for a socket whose connect is still going on.
/// `drain` makes it writable, as the connect finishing does.
const StalledPair = struct {
    fds: [2]posix.fd_t,

    fn close(p: StalledPair) void {
        for (p.fds) |fd| Threaded.closeFd(fd);
    }
};

/// Accepts and closes every connection to `server` on its own thread until
/// `stop`.
const Acceptor = struct {
    server: *net.Server,
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(a: *Acceptor) !void {
        a.thread = try std.Thread.spawn(.{}, run, .{a});
    }

    fn run(a: *Acceptor) void {
        while (!a.done.load(.acquire)) {
            const stream = a.server.accept(testing.io) catch continue;
            stream.close(testing.io);
        }
    }
};
