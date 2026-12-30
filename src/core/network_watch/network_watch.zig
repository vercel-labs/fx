//! Lightweight, zero-thread detection of route changes and system sleep/wake.
//!
//! Callers poll a `Snapshot` whose monotonic counters advance when the OS
//! reports a route or address event on a non-blocking routing socket, or when
//! the gap between the `.boot` and `.awake` clocks jumps by at least
//! `wake_jump_threshold_ms`. The socket opens lazily on the first non-test
//! `poll()`, never blocks startup, and never spawns background threads.
const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

pub const supported: bool = !builtin.single_threaded and switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

pub const Snapshot = struct {
    route_gen: u64 = 0,
    up_gen: u64 = 0,
    wake_gen: u64 = 0,
};

const RouteEvent = enum { none, down, up };

const wake_jump_threshold_ms: i64 = 2_000;
const max_reads_per_poll: usize = 4096;
const poll_cache_ms: i64 = 50;

// Darwin routing-socket constants (not exposed by std.c.darwin in Zig 0.17.1).
const af_route: u32 = 17;
const rtm_version: u8 = 5;
const rtm_add: u8 = 0x1;
const rtm_delete: u8 = 0x2;
const rtm_change: u8 = 0x3;
const rtm_newaddr: u8 = 0xc;
const rtm_deladdr: u8 = 0xd;

const Fd = if (supported) std.posix.fd_t else void;

const Watcher = struct {
    initialized: bool = false,
    closed: bool = false,
    fd: ?Fd = null,
    snapshot: Snapshot = .{},
    last_gap_ms: ?i64 = null,
    last_poll_boot_ms: ?i64 = null,

    fn pollLocked(self: *Watcher, zio: std.Io, open_socket: bool) Snapshot {
        if (!self.initialized and !self.closed) {
            self.initialized = true;
            if (open_socket) self.fd = openRouteSocket();
        }
        const boot_ms = bootMilliTimestamp(zio);
        if (comptime !builtin.is_test) {
            if (self.last_poll_boot_ms) |prev_poll_ms| {
                if (boot_ms -| prev_poll_ms < poll_cache_ms) return self.snapshot;
            }
            self.last_poll_boot_ms = boot_ms;
        }
        const event: RouteEvent = if (self.fd) |fd| drainSocket(fd) else .none;
        const awake_ms = awakeMilliTimestamp(zio);
        return self.record(event, boot_ms -| awake_ms);
    }

    fn record(self: *Watcher, event: RouteEvent, gap_ms: i64) Snapshot {
        var saw_route = event != .none;
        var saw_up = event == .up;
        const saw_wake = detectWakeJump(self.last_gap_ms, gap_ms);
        // Keep `last_gap_ms` monotonically non-decreasing so scheduler preemption
        // between the `.boot` and `.awake` reads cannot pull the baseline down
        // and trigger a false wake on a later poll.
        self.last_gap_ms = if (self.last_gap_ms) |prev| @max(prev, gap_ms) else gap_ms;
        if (saw_wake) {
            saw_route = true;
            saw_up = true;
            self.snapshot.wake_gen +%= 1;
        }
        if (saw_route) self.snapshot.route_gen +%= 1;
        if (saw_up) self.snapshot.up_gen +%= 1;
        return self.snapshot;
    }

    fn shutdownLocked(self: *Watcher) void {
        if (comptime supported) {
            if (self.fd) |fd| {
                _ = std.posix.system.close(fd);
                self.fd = null;
            }
        }
        self.closed = true;
        self.initialized = false;
        self.last_poll_boot_ms = null;
    }
};

var mutex: std.Io.Mutex = .init;
var state: Watcher = .{};

/// Lazily opens the non-blocking routing socket once (outside unit tests),
/// drains queued events, checks for a boot-vs-awake jump of at least 2000 ms,
/// and returns the latest `Snapshot`. No-op when `!supported`.
pub fn poll() Snapshot {
    if (comptime !supported) return .{};
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    return state.pollLocked(zio, !builtin.is_test);
}

/// Calls `poll()` and returns the new `Snapshot` iff `route_gen` or `wake_gen`
/// differs from `since`.
pub fn changed(since: Snapshot) ?Snapshot {
    const current = poll();
    return snapshotIfChanged(since, current);
}

/// Calls `poll()` and returns the new `Snapshot` iff `up_gen` or `wake_gen`
/// differs from `since`, ignoring link-down and route/address delete events.
pub fn changedUp(since: Snapshot) ?Snapshot {
    const current = poll();
    return snapshotIfChangedUp(since, current);
}

/// Closes the routing socket under the module mutex and prevents late `poll()`
/// calls from reopening it. Idempotent.
pub fn shutdown() void {
    if (comptime !supported) return;
    const zio = io_mod.getIo();
    mutex.lockUncancelable(zio);
    defer mutex.unlock(zio);
    state.shutdownLocked();
}

fn snapshotIfChanged(since: Snapshot, current: Snapshot) ?Snapshot {
    if (current.route_gen != since.route_gen or current.wake_gen != since.wake_gen) return current;
    return null;
}

fn snapshotIfChangedUp(since: Snapshot, current: Snapshot) ?Snapshot {
    if (current.up_gen != since.up_gen or current.wake_gen != since.wake_gen) return current;
    return null;
}

fn bootMilliTimestamp(zio: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.Timestamp.now(zio, .boot).raw.nanoseconds, std.time.ns_per_ms));
}

fn awakeMilliTimestamp(zio: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Clock.Timestamp.now(zio, .awake).raw.nanoseconds, std.time.ns_per_ms));
}

fn detectWakeJump(last_gap_ms: ?i64, gap_ms: i64) bool {
    const previous = last_gap_ms orelse return false;
    return gap_ms -| previous >= wake_jump_threshold_ms;
}

fn mergeRouteEvent(current: RouteEvent, next: RouteEvent) RouteEvent {
    return switch (next) {
        .up => .up,
        .down => if (current == .none) .down else current,
        .none => current,
    };
}

fn openRouteSocket() ?std.posix.fd_t {
    return switch (builtin.target.os.tag) {
        .macos => openDarwinRouteSocket(),
        .linux => openLinuxNetlinkSocket(),
        else => unreachable,
    };
}

fn openDarwinRouteSocket() ?std.posix.fd_t {
    // Darwin's socket() rejects SOCK_CLOEXEC and SOCK_NONBLOCK; set both with fcntl.
    const rc = std.posix.system.socket(af_route, std.posix.SOCK.RAW, 0);
    const open_err = std.posix.errno(rc);
    if (open_err != .SUCCESS) {
        debug_trace.logf("network", "event=network_watch_socket_unavailable os=macos errno={d}", .{@backingInt(open_err)});
        return null;
    }
    const fd: std.posix.fd_t = @intCast(rc);
    const cloexec_err = std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)));
    if (cloexec_err != .SUCCESS) {
        debug_trace.logf("network", "event=network_watch_fcntl_unavailable os=macos op=setfd errno={d}", .{@backingInt(cloexec_err)});
        _ = std.posix.system.close(fd);
        return null;
    }
    const nonblock: c_int = @intCast(@as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK"));
    const current_fl = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(c_int, 0));
    const next_fl: c_int = if (std.posix.errno(current_fl) == .SUCCESS)
        @as(c_int, @intCast(current_fl)) | nonblock
    else
        nonblock;
    const setfl_err = std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, next_fl));
    if (setfl_err != .SUCCESS) {
        debug_trace.logf("network", "event=network_watch_fcntl_unavailable os=macos op=setfl errno={d}", .{@backingInt(setfl_err)});
        _ = std.posix.system.close(fd);
        return null;
    }
    return fd;
}

fn openLinuxNetlinkSocket() ?std.posix.fd_t {
    const sock_type: u32 = std.posix.SOCK.DGRAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK;
    const rc = std.posix.system.socket(std.os.linux.AF.NETLINK, sock_type, std.os.linux.NETLINK.ROUTE);
    const open_err = std.posix.errno(rc);
    if (open_err != .SUCCESS) {
        debug_trace.logf("network", "event=network_watch_socket_unavailable os=linux errno={d}", .{@backingInt(open_err)});
        return null;
    }
    const fd: std.posix.fd_t = @intCast(rc);
    var addr: std.os.linux.sockaddr.nl = .{
        .family = std.os.linux.AF.NETLINK,
        .pid = 0,
        // RTMGRP_LINK | RTMGRP_IPV4_IFADDR | RTMGRP_IPV4_ROUTE | RTMGRP_IPV6_IFADDR | RTMGRP_IPV6_ROUTE
        .groups = 0x1 | 0x10 | 0x40 | 0x100 | 0x400,
    };
    const bind_err = std.posix.errno(std.posix.system.bind(fd, @ptrCast(&addr), @sizeOf(std.os.linux.sockaddr.nl)));
    if (bind_err != .SUCCESS) {
        debug_trace.logf("network", "event=network_watch_bind_unavailable os=linux errno={d}", .{@backingInt(bind_err)});
        _ = std.posix.system.close(fd);
        return null;
    }
    return fd;
}

fn drainSocket(fd: std.posix.fd_t) RouteEvent {
    var result: RouteEvent = .none;
    var buf: [4096]u8 = undefined;
    for (0..max_reads_per_poll) |_| {
        // Use recvfrom rather than recv because std.os.linux exposes recvfrom
        // when libc is not linked, while std.c exposes both.
        const rc = std.posix.system.recvfrom(fd, &buf, buf.len, 0, null, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                const n: usize = @intCast(rc);
                if (n == 0) break;
                const parsed = switch (comptime builtin.target.os.tag) {
                    .macos => parseDarwinRouteMessage(buf[0..n]),
                    .linux => parseLinuxNetlinkMessage(buf[0..n]),
                    else => unreachable,
                };
                result = mergeRouteEvent(result, parsed);
            },
            // EWOULDBLOCK shares the same code and tag as AGAIN on macOS and Linux.
            .AGAIN => break,
            .INTR => continue,
            // Kernel dropped queued events; treat as route+up and keep draining.
            .NOBUFS => {
                result = .up;
                continue;
            },
            else => break,
        }
    }
    return result;
}

fn parseDarwinRouteMessage(bytes: []const u8) RouteEvent {
    if (bytes.len < 4) return .none;
    const msglen = std.mem.readInt(u16, bytes[0..2], builtin.target.cpu.arch.endian());
    const version = bytes[2];
    const msg_type = bytes[3];
    if (msglen < 4 or version != rtm_version) return .none;
    return switch (msg_type) {
        rtm_add, rtm_change, rtm_newaddr => .up,
        rtm_delete, rtm_deladdr => .down,
        else => .none,
    };
}

fn parseLinuxNetlinkMessage(bytes: []const u8) RouteEvent {
    const endian = builtin.target.cpu.arch.endian();
    var result: RouteEvent = .none;
    var offset: usize = 0;
    while (bytes.len - offset >= 16) {
        const nlmsg_len = std.mem.readInt(u32, bytes[offset..][0..4], endian);
        if (nlmsg_len < 16 or nlmsg_len > bytes.len - offset) break;
        const msg_type = std.mem.readInt(u16, bytes[offset + 4 ..][0..2], endian);
        const event: RouteEvent = switch (msg_type) {
            // RTM_NEWLINK, RTM_NEWADDR, RTM_NEWROUTE
            16, 20, 24 => .up,
            // RTM_DELLINK, RTM_DELADDR, RTM_DELROUTE
            17, 21, 25 => .down,
            else => .none,
        };
        result = mergeRouteEvent(result, event);
        if (result == .up) return .up;
        const aligned = std.mem.alignForward(usize, nlmsg_len, 4);
        if (aligned >= bytes.len - offset) break;
        offset += aligned;
    }
    return result;
}

test "parseDarwinRouteMessage validates header and classifies up down and ignored types" {
    const endian = builtin.target.cpu.arch.endian();
    var msg: [8]u8 = @splat(0);
    std.mem.writeInt(u16, msg[0..2], 8, endian);
    msg[2] = rtm_version;

    for ([_]u8{ rtm_add, rtm_change, rtm_newaddr }) |kind| {
        msg[3] = kind;
        try std.testing.expectEqual(RouteEvent.up, parseDarwinRouteMessage(&msg));
    }
    for ([_]u8{ rtm_delete, rtm_deladdr }) |kind| {
        msg[3] = kind;
        try std.testing.expectEqual(RouteEvent.down, parseDarwinRouteMessage(&msg));
    }
    // RTM_GET, RTM_IFINFO, 0x11, and RTM_IFINFO2 are ignored.
    for ([_]u8{ 0x4, 0xe, 0x11, 0x12 }) |kind| {
        msg[3] = kind;
        try std.testing.expectEqual(RouteEvent.none, parseDarwinRouteMessage(&msg));
    }

    msg[3] = rtm_newaddr;
    try std.testing.expectEqual(RouteEvent.none, parseDarwinRouteMessage(msg[0..3]));

    var wrong_version = msg;
    wrong_version[2] = rtm_version + 1;
    try std.testing.expectEqual(RouteEvent.none, parseDarwinRouteMessage(&wrong_version));

    var short_len = msg;
    std.mem.writeInt(u16, short_len[0..2], 3, endian);
    try std.testing.expectEqual(RouteEvent.none, parseDarwinRouteMessage(&short_len));
}

test "parseLinuxNetlinkMessage classifies up down and rejects truncated headers" {
    const endian = builtin.target.cpu.arch.endian();
    var msg: [16]u8 = @splat(0);
    std.mem.writeInt(u32, msg[0..4], 16, endian);

    for ([_]u16{ 16, 20, 24 }) |kind| {
        std.mem.writeInt(u16, msg[4..6], kind, endian);
        try std.testing.expectEqual(RouteEvent.up, parseLinuxNetlinkMessage(&msg));
    }
    for ([_]u16{ 17, 21, 25 }) |kind| {
        std.mem.writeInt(u16, msg[4..6], kind, endian);
        try std.testing.expectEqual(RouteEvent.down, parseLinuxNetlinkMessage(&msg));
    }

    std.mem.writeInt(u16, msg[4..6], 3, endian); // NLMSG_DONE
    try std.testing.expectEqual(RouteEvent.none, parseLinuxNetlinkMessage(&msg));

    std.mem.writeInt(u16, msg[4..6], 24, endian);
    try std.testing.expectEqual(RouteEvent.none, parseLinuxNetlinkMessage(msg[0..15]));

    var short_len = msg;
    std.mem.writeInt(u32, short_len[0..4], 12, endian);
    try std.testing.expectEqual(RouteEvent.none, parseLinuxNetlinkMessage(&short_len));
}

test "detectWakeJump fires only at or above the wake threshold" {
    try std.testing.expect(!detectWakeJump(null, 50_000));
    try std.testing.expect(!detectWakeJump(10_000, 11_999));
    try std.testing.expect(detectWakeJump(10_000, 12_000));
    try std.testing.expect(detectWakeJump(10_000, 25_000));
    try std.testing.expect(!detectWakeJump(10_000, 9_500));
}

test "Watcher distinguishes down vs up keeps last_gap_ms monotonic and keeps closed sticky" {
    var watcher: Watcher = .{};
    const base = watcher.record(.none, 10_000);
    try std.testing.expectEqual(@as(?Snapshot, null), snapshotIfChanged(base, base));
    try std.testing.expectEqual(@as(?Snapshot, null), snapshotIfChangedUp(base, base));

    // Downward jitter must not pull last_gap_ms down and cause a false wake.
    const jitter = watcher.record(.none, 7_000);
    try std.testing.expectEqual(@as(?i64, 10_000), watcher.last_gap_ms);
    try std.testing.expectEqual(@as(?Snapshot, null), snapshotIfChanged(base, jitter));
    const recovered = watcher.record(.none, 10_500);
    try std.testing.expectEqual(@as(?Snapshot, null), snapshotIfChanged(base, recovered));

    // Link-down advances route_gen only, so changedUp ignores it.
    const down = watcher.record(.down, 10_500);
    try std.testing.expect(snapshotIfChanged(base, down) != null);
    try std.testing.expectEqual(@as(?Snapshot, null), snapshotIfChangedUp(base, down));
    try std.testing.expectEqual(@as(u64, 1), down.route_gen);
    try std.testing.expectEqual(@as(u64, 0), down.up_gen);

    // Link-up advances both route_gen and up_gen.
    const up = watcher.record(.up, 10_500);
    const diff_up = snapshotIfChangedUp(down, up) orelse return error.TestExpectedChange;
    try std.testing.expectEqual(@as(u64, 2), diff_up.route_gen);
    try std.testing.expectEqual(@as(u64, 1), diff_up.up_gen);
    try std.testing.expectEqual(@as(u64, 0), diff_up.wake_gen);

    // Wake jump advances route_gen, up_gen, and wake_gen (coalesced with route event).
    const woken = watcher.record(.up, 12_500);
    try std.testing.expectEqual(@as(u64, 3), woken.route_gen);
    try std.testing.expectEqual(@as(u64, 2), woken.up_gen);
    try std.testing.expectEqual(@as(u64, 1), woken.wake_gen);
    try std.testing.expect(snapshotIfChangedUp(up, woken) != null);

    // Shutdown is sticky: a subsequent poll does not reopen the routing socket.
    watcher.shutdownLocked();
    try std.testing.expect(watcher.closed);
    if (comptime supported) {
        _ = watcher.pollLocked(std.testing.io, true);
        try std.testing.expect(watcher.fd == null);
    }

    const prev_closed = state.closed;
    defer state.closed = prev_closed;
    shutdown();
    shutdown();
}
