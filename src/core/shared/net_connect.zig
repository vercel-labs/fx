//! fx's TCP connect for the process `std.Io` and best-effort local connects.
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
//! `os_errors.zig` for `/trace`, and each connect is kept as a timed step in
//! `net_steps.zig`.
//!
//! Keep the Termux DNS adapter when retiring the TCP workaround once
//! Zig's `posixConnect` no longer calls connect(2) after EINTR
//! (https://codeberg.org/ziglang/zig/issues/31391), and let `os_errors.wrap`
//! note failed connects instead.
const std = @import("std");
const builtin = @import("builtin");
const debug_trace = @import("debug_trace.zig");
const os_errors = @import("os_errors.zig");
const net_steps = @import("../net_steps/net_steps.zig");
const poll_once = @import("poll_once.zig");
const termux = @import("termux.zig");

const posix = std.posix;
const net = std.Io.net;
const Threaded = std.Io.Threaded;

const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

const lookup_eai_supported = builtin.link_libc and (builtin.target.os.tag == .macos or
    (builtin.target.os.tag == .linux and builtin.target.isGnuLibC()));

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
        if (comptime termux.supported or lookup_eai_supported) wrapped_vtable.netLookup = netLookup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn netLookup(userdata: ?*anyopaque, host: net.HostName, queue: *std.Io.Queue(net.HostName.LookupResult), options: net.HostName.LookupOptions) net.HostName.LookupError!void {
    const inner = wrapped_inner.?;
    const io: std.Io = .{ .userdata = userdata, .vtable = inner };
    if (comptime termux.supported) {
        if (termux.active()) return termux.lookup(io, host, queue, options);
    }
    if (comptime lookup_eai_supported) {
        if (!std.options.networking) return inner.netLookup(userdata, host, queue, options);
        return lookupWithEai(io, host, queue, options);
    }
    return inner.netLookup(userdata, host, queue, options);
}

fn lookupWithEai(
    io: std.Io,
    host: net.HostName,
    queue: *std.Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    defer queue.close(io);
    const name = host.bytes;
    if (name.len > net.HostName.max_len) return error.UnknownHostName;

    var name_buffer: [net.HostName.max_len:0]u8 = undefined;
    @memcpy(name_buffer[0..name.len], name);
    name_buffer[name.len] = 0;
    const name_c = name_buffer[0..name.len :0];

    var port_buffer: [8]u8 = undefined;
    const port_c = std.mem.printSentinel(&port_buffer, "{d}", .{options.port}, 0) catch unreachable;

    const family: i32 = if (options.family) |f| switch (f) {
        .ip4 => posix.AF.INET,
        .ip6 => posix.AF.INET6,
    } else posix.AF.UNSPEC;

    const hints: posix.addrinfo = .{
        .flags = .{ .CANONNAME = options.canonical_name_buffer != null, .NUMERICSERV = true },
        .family = family,
        .socktype = posix.SOCK.STREAM,
        .protocol = posix.IPPROTO.TCP,
        .canonname = null,
        .addr = null,
        .addrlen = 0,
        .next = null,
    };
    var res: ?*posix.addrinfo = null;
    try io.checkCancel();
    while (true) {
        res = null;
        const rc = posix.system.getaddrinfo(name_c.ptr, port_c.ptr, &hints, &res);
        if (@backingInt(rc) == 0) break;
        switch (rc) {
            .SYSTEM => {
                const err = posix.errno(-1);
                if (err == .INTR) {
                    try io.checkCancel();
                    continue;
                }
                os_errors.noteDns(io, host.bytes, @intCast(@backingInt(rc)));
                os_errors.note(io, .lookup, @intCast(@backingInt(err)));
                return posix.unexpectedErrno(err);
            },
            else => |e| {
                os_errors.noteDns(io, host.bytes, @intCast(@backingInt(e)));
                return switch (e) {
                    .ADDRFAMILY, .FAMILY => error.AddressFamilyUnsupported,
                    .AGAIN, .FAIL => error.NameServerFailure,
                    .MEMORY => error.SystemResources,
                    .NODATA, .NONAME => error.UnknownHostName,
                    else => error.Unexpected,
                };
            },
        }
    }
    defer if (res) |some| posix.system.freeaddrinfo(some);

    var it = res;
    var canon_name: ?[*:0]const u8 = null;
    while (it) |info| : (it = info.next) {
        const addr = info.addr orelse continue;
        const posix_addr: *const Threaded.PosixAddress = @alignCast(@fieldParentPtr("any", addr));
        queue.putOne(io, .{ .address = Threaded.addressFromPosix(posix_addr) }) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => return error.Canceled,
        };
        if (info.canonname) |n| {
            if (canon_name == null) canon_name = n;
        }
    }
    if (canon_name) |n| {
        if (options.canonical_name_buffer) |buf| {
            const slice = std.mem.sliceTo(n, 0);
            if (slice.len <= buf.len) {
                @memcpy(buf[0..slice.len], slice);
                queue.putOne(io, .{ .canonical_name = .{ .bytes = buf[0..slice.len] } }) catch |err| switch (err) {
                    error.Closed => return,
                    error.Canceled => return error.Canceled,
                };
            }
        }
    }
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
    const step = net_steps.beginConnect(io, address);
    const socket = connect(io, address, options) catch |err| {
        if (err == error.Unexpected) os_errors.note(io, .connect, unexpected_errno);
        net_steps.finish(io, step, err);
        return err;
    };
    net_steps.finish(io, step, null);
    return socket;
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
        const ready = poll_once.pollRaw(&fds, fds.len, cancel_check_ms);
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

/// Returns an owned nonblocking descriptor only if the local listener can
/// take the connection immediately. A full Unix accept queue can hold a
/// blocking connect forever, before any send or reply timeout applies.
pub fn tryConnectUnix(path: []const u8) !posix.fd_t {
    var address: posix.sockaddr.un = .{ .path = @splat(0) };
    if (path.len == 0 or path.len >= address.path.len or std.mem.findScalar(u8, path, 0) != null)
        return error.InvalidSocketPath;
    @memcpy(address.path[0..path.len], path);
    const fd = try openSocket(posix.AF.UNIX, .{ .mode = .stream });
    errdefer Threaded.closeFd(fd);
    switch (startConnect(fd, @ptrCast(&address), @sizeOf(posix.sockaddr.un))) {
        .SUCCESS => return fd,
        .AGAIN, .INPROGRESS, .INTR => return error.WouldBlock,
        .NOENT, .CONNREFUSED => return error.ConnectionRefused,
        else => return error.ConnectFailed,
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
const io_mod = @import("io.zig");

fn loopback(port: u16) net.IpAddress {
    return .{ .ip4 = .loopback(port) };
}

fn isNonblocking(fd: posix.fd_t) !bool {
    return try fcntl(fd, posix.F.GETFL, 0) & nonblock_flag != 0;
}

/// Closes with a reset, so a test that connects many times leaves no
/// TIME_WAIT sockets behind.
fn closeWithReset(fd: posix.fd_t) void {
    const linger: std.c.linger = .{ .onoff = 1, .linger = 0 };
    _ = posix.system.setsockopt(fd, posix.SOL.SOCKET, posix.SO.LINGER, @ptrCast(&linger), @sizeOf(std.c.linger));
    Threaded.closeFd(fd);
}

/// Reads until the peer closes `fd` or the read fails.
fn waitForClose(fd: posix.fd_t) void {
    var byte: [1]u8 = undefined;
    while (true) {
        const rc = posix.system.read(fd, &byte, byte.len);
        switch (posix.errno(rc)) {
            .SUCCESS => if (rc == 0) return,
            .INTR => {},
            else => return,
        }
    }
}

/// The SIGIO signals that reached any thread since `SigioHandler.install`.
var sigio_count: std.atomic.Value(u32) = .init(0);

fn countSignal(_: posix.SIG) callconv(.c) void {
    _ = sigio_count.fetchAdd(1, .monotonic);
}

/// Makes SIGIO interrupt blocking calls without killing the process, as
/// `std.Io.Threaded` does, and counts each one in `sigio_count`, until
/// `restore`.
const SigioHandler = struct {
    previous: posix.Sigaction,

    fn install() SigioHandler {
        sigio_count.store(0, .monotonic);
        const action: posix.Sigaction = .{
            .handler = .{ .handler = countSignal },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        var previous: posix.Sigaction = undefined;
        posix.sigaction(.IO, &action, &previous);
        return .{ .previous = previous };
    }

    fn restore(h: SigioHandler) void {
        posix.sigaction(.IO, &h.previous, null);
    }
};

/// A connected socket pair whose `fds[0]` is not writable because its peer
/// reads nothing: a stand-in for a socket whose connect is still going on.
/// `drain` makes it writable, as the connect finishing does.
const StalledPair = struct {
    fds: [2]posix.fd_t,

    fn open() !StalledPair {
        var fds: [2]posix.fd_t = undefined;
        if (posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds)) != .SUCCESS) return error.Unexpected;
        errdefer for (fds) |fd| Threaded.closeFd(fd);
        for (fds) |fd| try setNonblocking(fd);
        const chunk: [4096]u8 = @splat(0);
        for ([_]usize{ chunk.len, 1 }) |size| {
            while (posix.errno(posix.system.write(fds[0], &chunk, size)) == .SUCCESS) {}
        }
        return .{ .fds = fds };
    }

    /// Reads everything `fds[0]` sent, so it is writable again.
    fn drain(p: StalledPair) !void {
        var buffer: [4096]u8 = undefined;
        while (true) {
            const rc = posix.system.read(p.fds[1], &buffer, buffer.len);
            switch (posix.errno(rc)) {
                .SUCCESS => if (rc == 0) return error.Unexpected,
                .INTR => {},
                .AGAIN => return,
                else => return error.Unexpected,
            }
        }
    }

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

    /// One last connect wakes the accept so the thread sees `done`.
    fn stop(a: *Acceptor) void {
        a.done.store(true, .release);
        if (connect(testing.io, &a.server.socket.address, .{ .mode = .stream })) |socket| closeWithReset(socket.handle) else |_| {}
        a.thread.join();
    }
};

test "connect reaches a local listener and returns a blocking socket" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    const socket = try connect(io, &server.socket.address, .{ .mode = .stream });
    defer Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    defer accepted.close(io);

    try testing.expect(!try isNonblocking(socket.handle));
    try testing.expect(socket.address.getPort() != 0);
    try testing.expect(socket.address.getPort() != server.socket.address.getPort());
}

fn tunnelAddress(port: u16) !net.IpAddress {
    return net.IpAddress.parse(tunnel_host, port);
}

test "a connect to the tunnel host with no tunnel kept is refused and never connects" {
    if (comptime !supported) return error.SkipZigTest;
    // The process Io: on macOS `wrap` sits on the Darwin process adapter.
    const io = io_mod.getIo();
    // Port 9 would be the discard service on a host that answered.
    const address = try tunnelAddress(9);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}

test "a kept tunnel socket goes to exactly one connect" {
    if (comptime !supported) return error.SkipZigTest;
    // The process Io: on macOS `wrap` sits on the Darwin process adapter.
    const io = io_mod.getIo();
    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    const client = try connect(io, &server.socket.address, .{ .mode = .stream });
    const accepted = try server.accept(io);
    defer accepted.close(io);

    const port = try putTunnel(io, client);
    const address = try tunnelAddress(port);
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    try testing.expectEqual(client.handle, stream.socket.handle);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
}

fn keepAndTakeTunnels(io: std.Io, handle: net.Socket.Handle, failures: *std.atomic.Value(u32)) void {
    for (0..200) |_| {
        const port = putTunnel(io, .{ .handle = handle, .address = loopback(0) }) catch {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        const taken = takeTunnel(io, port) orelse {
            _ = failures.fetchAdd(1, .monotonic);
            continue;
        };
        if (taken.handle != handle) _ = failures.fetchAdd(1, .monotonic);
    }
}

test "tunnels kept and taken from several threads at once each reach their own taker" {
    // The handles are never closed, so they need not be real sockets.
    if (comptime !supported) return error.SkipZigTest;
    const io = testing.io;
    var failures: std.atomic.Value(u32) = .init(0);
    var threads: [4]std.Thread = undefined;
    {
        // Joins every started thread, a failed spawn included, before the
        // count they add to goes away.
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (&threads, 0..) |*thread, i| {
            thread.* = try std.Thread.spawn(.{}, keepAndTakeTunnels, .{ io, @as(net.Socket.Handle, @intCast(10_000 + i)), &failures });
            started += 1;
        }
    }
    try testing.expectEqual(@as(u32, 0), failures.load(.monotonic));
    for (tunnel_slots) |slot| try testing.expect(slot == null);
}

test "a tunnel socket no connect took is closed by dropTunnel" {
    if (comptime !supported) return error.SkipZigTest;
    // The process Io: on macOS `wrap` sits on the Darwin process adapter.
    const io = io_mod.getIo();
    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    const client = try connect(io, &server.socket.address, .{ .mode = .stream });
    const accepted = try server.accept(io);
    defer accepted.close(io);

    const port = try putTunnel(io, client);
    dropTunnel(io, port);
    const address = try tunnelAddress(port);
    try testing.expectError(error.ConnectionRefused, address.connect(io, .{ .mode = .stream }));
    // The peer sees the close: its read ends at once.
    var buf: [1]u8 = undefined;
    var reader = accepted.reader(io, &buf);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "connect reports a port nobody listens on as refused" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{});
    const closed = server.socket.address;
    server.deinit(io);

    try testing.expectError(error.ConnectionRefused, connect(io, &closed, .{ .mode = .stream }));
}

const unix_path_capacity = @typeInfo(@FieldType(posix.sockaddr.un, "path")).array.len;

/// A socket path under /tmp: a test's tmpDir path can pass the 104-byte limit on macOS.
fn tempSocketPath(buffer: []u8, tag: []const u8) ![]const u8 {
    return std.mem.print(buffer, "/tmp/fx-net-connect-{s}-{d}.sock", .{ tag, std.c.getpid() });
}

test "tryConnectUnix rejects a path that cannot name a socket, and refuses one nobody listens on" {
    const io = testing.io;
    try testing.expectError(error.InvalidSocketPath, tryConnectUnix(""));
    try testing.expectError(error.InvalidSocketPath, tryConnectUnix("/tmp/fx\x00.sock"));
    var long_path: [unix_path_capacity]u8 = @splat('x');
    @memcpy(long_path[0.."/tmp/".len], "/tmp/");
    try testing.expectError(error.InvalidSocketPath, tryConnectUnix(&long_path));
    try testing.expectError(error.ConnectionRefused, tryConnectUnix(long_path[0 .. long_path.len - 1]));

    var buffer: [128]u8 = undefined;
    const stale = try tempSocketPath(&buffer, "stale");
    std.Io.Dir.cwd().deleteFile(io, stale) catch {}; // A file an earlier run left; there need not be one.
    defer std.Io.Dir.cwd().deleteFile(io, stale) catch {}; // Cleanup only: nothing is asserted on it.
    // What an exited Herdr leaves: its socket file with no listener.
    var server = try (try net.UnixAddress.init(stale)).listen(io, .{});
    server.deinit(io);
    try testing.expectError(error.ConnectionRefused, tryConnectUnix(stale));
}

test "tryConnectUnix returns at once when the listener's accept queue is full" {
    const io = testing.io;
    var buffer: [128]u8 = undefined;
    const path = try tempSocketPath(&buffer, "full");
    std.Io.Dir.cwd().deleteFile(io, path) catch {}; // A file an earlier run left; there need not be one.
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {}; // Cleanup only: nothing is asserted on it.
    var server = try (try net.UnixAddress.init(path)).listen(io, .{ .kernel_backlog = 1 });
    defer server.deinit(io);

    var connected: [64]posix.fd_t = undefined;
    var count: usize = 0;
    defer for (connected[0..count]) |fd| Threaded.closeFd(fd);
    const full_queue_error = while (count < connected.len) {
        const started_ms = io_mod.awakeMilliTimestamp();
        const fd = tryConnectUnix(path) catch |err| {
            try testing.expect(io_mod.awakeMilliTimestamp() - started_ms < 1_000);
            break err;
        };
        connected[count] = fd;
        count += 1;
        try testing.expect(try isNonblocking(fd));
    } else return error.AcceptQueueNeverFilled;
    try testing.expect(count > 0);
    // Linux reports a full queue as EAGAIN; macOS can refuse the connect instead.
    try testing.expect(full_queue_error == error.WouldBlock or full_queue_error == error.ConnectionRefused);
}

test "a connect errno that std has no name for is kept for os_errors" {
    unexpected_errno = 0;
    try testing.expectEqual(error.Unexpected, connectError(.HOSTDOWN));
    try testing.expectEqual(@as(u16, @backingInt(posix.E.HOSTDOWN)), unexpected_errno);
}

test "a connect socket error outside the errno range is Unexpected" {
    try testing.expectError(error.Unexpected, socketErrorFromCode(70000));
    try testing.expectError(error.Unexpected, socketErrorFromCode(-1));
    try testing.expectError(error.ConnectionRefused, socketErrorFromCode(@as(c_int, @backingInt(posix.E.CONNREFUSED))));
}

test "a connect that SIGIO interrupts while it waits still connects" {
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();
    const handler = SigioHandler.install();
    defer handler.restore();

    // This drives the wait that `connect` runs after connect(2), on a stand-in
    // for a pending connect: macOS resets a loopback connect past a full
    // accept queue instead of holding it pending, so a real one cannot be set
    // up on every host. The SIGIO test below covers `connect` itself.
    // `fds[0]` is connected already, as a socket is once the kernel finishes
    // an interrupted connect, so a wait that called connect(2) again, as std
    // does after EINTR, would fail with EISCONN.
    const Wait = struct {
        fd: posix.fd_t,
        result: net.IpAddress.ConnectError!void = error.Unexpected,
        finished: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This()) void {
            w.result = awaitConnected(testing.io, w.fd);
            w.finished.store(true, .release);
        }
    };
    var wait: Wait = .{ .fd = pair.fds[0] };
    const thread = try std.Thread.spawn(.{}, Wait.run, .{&wait});
    // Each signal reaches the waiting thread before the next one is sent.
    for (1..6) |sent| {
        if (wait.finished.load(.acquire)) break;
        _ = std.c.pthread_kill(thread.getHandle(), .IO);
        for (0..1000) |_| {
            if (sigio_count.load(.monotonic) >= sent) break;
            try io.sleep(.fromMilliseconds(1), .awake);
        } else return error.SignalNotDelivered;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const waited_through_signals = !wait.finished.load(.acquire);
    try pair.drain();
    thread.join();

    try testing.expect(waited_through_signals);
    try wait.result;
}

test "connects on worker threads all succeed while another thread sends SIGIO" {
    const io = testing.io;
    const address = loopback(0);
    var server = try address.listen(io, .{ .kernel_backlog = 128 });
    defer server.deinit(io);
    const handler = SigioHandler.install();
    defer handler.restore();

    const workers = 8;
    const connects_per_worker = 300;
    const Shared = struct {
        address: net.IpAddress,
        connected: std.atomic.Value(u32) = .init(0),
        failed: std.atomic.Value(u32) = .init(0),
        first_error: std.atomic.Value(u16) = .init(0),

        fn work(s: *@This()) void {
            for (0..connects_per_worker) |_| {
                const socket = connect(testing.io, &s.address, .{ .mode = .stream }) catch |err| {
                    _ = s.failed.fetchAdd(1, .monotonic);
                    _ = s.first_error.cmpxchgStrong(0, @intFromError(err), .monotonic, .monotonic);
                    continue;
                };
                _ = s.connected.fetchAdd(1, .monotonic);
                // The acceptor closes it once accepted. Waiting for that keeps
                // the accept queue short: macOS resets connects past it.
                waitForClose(socket.handle);
                closeWithReset(socket.handle);
            }
        }
    };
    var shared: Shared = .{ .address = server.socket.address };
    var acceptor: Acceptor = .{ .server = &server };
    try acceptor.start();
    var threads: [workers]std.Thread = undefined;
    var signals: usize = 0;
    // The acceptor's thread runs until this block ends: the workers join first,
    // then it stops once, on every path, before an assertion fails or the
    // server is freed.
    {
        defer acceptor.stop();
        var started: usize = 0;
        defer for (threads[0..started]) |t| t.join();
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, Shared.work, .{&shared});
            started += 1;
        }
        while (shared.connected.load(.monotonic) + shared.failed.load(.monotonic) < workers * connects_per_worker) {
            for (threads) |t| _ = std.c.pthread_kill(t.getHandle(), .IO);
            signals += 1;
            try io.sleep(.fromMicroseconds(50), .awake);
        }
    }

    try testing.expect(signals > 0);
    const first_error = shared.first_error.load(.monotonic);
    if (first_error != 0) return @errorFromInt(first_error);
    try testing.expectEqual(@as(u32, 0), shared.failed.load(.monotonic));
    try testing.expectEqual(@as(u32, workers * connects_per_worker), shared.connected.load(.monotonic));
}

test "waiting for a connect ends promptly when its task is canceled" {
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();

    var task = try io.concurrent(awaitConnected, .{ io, pair.fds[0] });
    // A test that fails before its cancel leaves nothing running on its stack.
    errdefer _ = task.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(100), .awake);
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const result = task.cancel(io);
    const waited = started.untilNow(io);

    try testing.expectError(error.Canceled, result);
    try testing.expect(waited.raw.toMilliseconds() < 1000);
}

/// The descriptor of the socket the last stand-in start call was given.
var started_fd: std.atomic.Value(posix.fd_t) = .init(-1);
var started_event: std.Io.Event = .unset;

/// Starts the real connect and remembers the descriptor.
fn recordingStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    return startConnect(fd, address, length);
}

/// A connect that fails at once.
fn failAtOnceStart(fd: posix.fd_t, _: *const posix.sockaddr, _: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    return .NETUNREACH;
}

/// A connect that never ends: a listening socket never becomes writable, on
/// macOS and on Linux, so the wait goes on until a cancel.
fn holdStart(fd: posix.fd_t, _: *const posix.sockaddr, _: posix.socklen_t) posix.E {
    started_fd.store(fd, .release);
    started_event.set(testing.io);
    _ = posix.system.listen(fd, 1);
    return .INPROGRESS;
}

/// Whether `fd` is still a stream socket that is not connected: what a
/// connect that failed leaves behind if it does not close its socket. A closed
/// descriptor is not, and neither is one that another thread of the test
/// process reused for a file or a connected socket, so this does not depend on
/// how many descriptors the process has open.
fn looksLeaked(fd: posix.fd_t) bool {
    if (posix.errno(posix.system.fcntl(fd, posix.F.GETFD, @as(usize, 0))) != .SUCCESS) return false;
    var kind: c_int = 0;
    var kind_length: posix.socklen_t = @sizeOf(c_int);
    if (posix.errno(posix.system.getsockopt(fd, posix.SOL.SOCKET, posix.SO.TYPE, @ptrCast(&kind), &kind_length)) != .SUCCESS) return false;
    if (kind != posix.SOCK.STREAM) return false;
    var storage: Threaded.PosixAddress = undefined;
    var length: posix.socklen_t = @sizeOf(Threaded.PosixAddress);
    // Which errno a socket that never connected, or whose connect failed, gives
    // differs between macOS and Linux; only a peer means it is in use.
    return posix.errno(posix.system.getpeername(fd, &storage.any, &length)) != .SUCCESS;
}

/// Each connect of `start` that must fail with `expected` closes its socket.
fn expectFailureClosesSocket(comptime start: anytype, expected: anyerror, address: *const net.IpAddress) !void {
    for (0..20) |_| {
        started_fd.store(-1, .release);
        try testing.expectError(expected, connectWith(start, testing.io, address, .{ .mode = .stream }));
        const fd = started_fd.load(.acquire);
        try testing.expect(fd >= 0);
        try testing.expect(!looksLeaked(fd));
    }
}

test "a refused connect closes its socket" {
    // macOS reports the refusal through SO_ERROR after EINPROGRESS; Linux may
    // report it from connect itself. Both end in the cleanup of `connectWith`.
    const io = testing.io;
    var server = try loopback(0).listen(io, .{});
    const closed = server.socket.address;
    server.deinit(io);
    try expectFailureClosesSocket(recordingStart, error.ConnectionRefused, &closed);
}

test "a connect that fails at once closes its socket" {
    const address = loopback(9);
    try expectFailureClosesSocket(failAtOnceStart, error.NetworkUnreachable, &address);
}

fn holdConnect(io: std.Io, address: net.IpAddress) net.IpAddress.ConnectError!net.Socket {
    return connectWith(holdStart, io, &address, .{ .mode = .stream });
}

test "a cancel while a connect waits closes its socket and ends within 100 ms" {
    const io = testing.io;
    // A cancel that landed before `holdStart` ran would otherwise check the descriptor of an earlier test.
    started_fd.store(-1, .release);
    started_event = .unset;
    var task = try io.concurrent(holdConnect, .{ io, loopback(9) });
    // A test that fails before its cancel leaves nothing running on its stack.
    errdefer _ = task.cancel(io) catch {};
    // `holdStart` records the descriptor and sets `started_event` when the connect begins, so the cancel is ordered
    // after the start by that signal and not by a sleep. The wait is bounded, so a connect that never starts fails the
    // test instead of hanging it.
    const start_wait_ms = 5_000;
    started_event.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(start_wait_ms) } }) catch |err| switch (err) {
        error.Timeout => {},
        error.Canceled => return err,
    };
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const result = task.cancel(io);
    const waited = started.untilNow(io);

    if (started_fd.load(.acquire) < 0) {
        std.debug.print("the connect did not start within {d} ms of the test asking for it\n", .{start_wait_ms});
        return error.ConnectNeverStarted;
    }
    try testing.expectError(error.Canceled, result);
    try testing.expect(waited.raw.toMilliseconds() < 100);
    const fd = started_fd.load(.acquire);
    try testing.expect(fd >= 0);
    try testing.expect(!looksLeaked(fd));
}

/// Waits for the test's cancel, which is the only thing that ends the wait, then takes that cancel again and writes
/// a trace line with it pending. The line must leave it for the task's own check.
fn traceWhileCancelRequested(io: std.Io) error{Canceled}!void {
    var never_set: std.Io.Event = .unset;
    never_set.wait(io) catch |err| switch (err) {
        error.Canceled => {
            io.recancel();
            traceConnect(3, "start", null);
            return io.checkCancel();
        },
    };
    unreachable; // nothing sets `never_set`
}

test "a trace line does not swallow the cancel that a connect is waiting for" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var task = try io.concurrent(traceWhileCancelRequested, .{io});
    // A task that has not started yet meets the cancel at its first wait, so the order of the two needs no help.
    const result = task.cancel(io);
    try testing.expectError(error.Canceled, result);
}

test "a connect writes one start and one done line to the net trace, and no address" {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var server = try loopback(0).listen(io, .{});
    const listening = server.socket.address;
    const socket = try connect(io, &listening, .{ .mode = .stream });
    Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    accepted.close(io);
    server.deinit(io);
    try testing.expectError(error.ConnectionRefused, connect(io, &listening, .{ .mode = .stream }));

    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "event=start"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=ok"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=refused"));
    try testing.expect(std.mem.find(u8, text, "127.0.0.1") == null);
}

var start_calls: std.atomic.Value(u32) = .init(0);

/// The real connect, counted. It reports EINTR, as a call that a signal interrupts does: the connection goes on in the kernel.
fn interruptedStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    _ = start_calls.fetchAdd(1, .monotonic);
    return switch (startConnect(fd, address, length)) {
        .SUCCESS, .INPROGRESS => .INTR,
        else => |err| err,
    };
}

/// The real connect, counted. It reports EINPROGRESS, as macOS does for a connect that is not done yet, and Linux does
/// for a loopback connect only sometimes.
fn inProgressStart(fd: posix.fd_t, address: *const posix.sockaddr, length: posix.socklen_t) posix.E {
    _ = start_calls.fetchAdd(1, .monotonic);
    return switch (startConnect(fd, address, length)) {
        .SUCCESS, .INPROGRESS => .INPROGRESS,
        else => |err| err,
    };
}

/// A connect whose start call reports an interruption or that it is in progress still calls the kernel's connect
/// once, and writes one `start` line. std calls it again after an EINTR, and the kernel answers EALREADY or EISCONN.
fn expectStartedOnce(comptime start: anytype) !void {
    const alloc = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const path = try std.Io.Dir.path.join(alloc, &.{ root, "net.log" });
    defer alloc.free(path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, path, "net");

    var server = try loopback(0).listen(io, .{});
    defer server.deinit(io);
    start_calls.store(0, .release);
    const socket = try connectWith(start, io, &server.socket.address, .{ .mode = .stream });
    Threaded.closeFd(socket.handle);
    const accepted = try server.accept(io);
    accepted.close(io);

    try testing.expectEqual(@as(u32, 1), start_calls.load(.acquire));
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), path, .{});
    defer file.close(io_mod.getIo());
    const text = try io_mod.readFileToEnd(alloc, &file, 8192);
    defer alloc.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=start"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "event=done result=ok"));
}

test "an interrupted connect is not started again, and writes one start line" {
    try expectStartedOnce(interruptedStart);
}

test "a connect that is in progress is not started again, and writes one start line" {
    try expectStartedOnce(inProgressStart);
}

/// The CPU time, in microseconds, that the thread of `awaitMeasured` used while it waited.
var wait_cpu_us: std.atomic.Value(i64) = .init(-1);

/// `awaitConnected`, and how much CPU its own thread used: other threads of the test process, and a loaded machine, do
/// not change it.
fn awaitMeasured(io: std.Io, fd: posix.fd_t) net.IpAddress.ConnectError!void {
    const before = std.Io.Clock.Timestamp.now(io, .cpu_thread);
    defer wait_cpu_us.store(@intCast(@divTrunc(before.untilNow(io).raw.toNanoseconds(), std.time.ns_per_us)), .release);
    try awaitConnected(io, fd);
}

test "waiting for a connect uses no CPU while it waits" {
    // A slice of 20 ms wakes the waiting thread 50 times a second; a loop that
    // spun would use the whole interval.
    const io = testing.io;
    const pair = try StalledPair.open();
    defer pair.close();

    wait_cpu_us.store(-1, .release);
    var task = try io.concurrent(awaitMeasured, .{ io, pair.fds[0] });
    // A test that fails before its cancel leaves nothing running on its stack.
    errdefer _ = task.cancel(io) catch {};
    try io.sleep(.fromMilliseconds(1500), .awake);
    try testing.expectError(error.Canceled, task.cancel(io));
    const cpu_us = wait_cpu_us.load(.acquire);
    try testing.expect(cpu_us >= 0);
    try testing.expect(cpu_us < 150 * std.time.us_per_ms);
}
