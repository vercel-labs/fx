//! How long each step of a network connection open took, for `/trace`.
//!
//! A request that fails with `ConnectionSetupTimedOut` says only that its
//! open took too long. These steps say which part stalled: the DNS `lookup`
//! of a host name, each TCP `connect` to one of its addresses, and the whole
//! `open` of a request's connection, which also holds the proxy tunnel and
//! TLS, so TLS time is about the open minus its connect. A step is kept when
//! it starts and finished when it ends, so a step that never ends shows as
//! still running.
//!
//! `wrap` times every DNS lookup std runs through the process `std.Io`;
//! `net_connect.zig` times fx's TCP connect, and the gateway client's open
//! job times each open. The newest `capacity` steps are kept, process-wide
//! and lock-protected. `diagnostics.resetSession` clears them. Host targets
//! that hold a recognizable API key are replaced with `[redacted]` before
//! storage (`text_utils.hostHoldsKey`, RULES S3). Imports only `std`, `builtin`,
//! and `core/shared/text_utils.zig`.
const std = @import("std");
const builtin = @import("builtin");
const text_utils = @import("../shared/text_utils.zig");

const net = std.Io.net;
const redacted_host = "[redacted]";

/// The platforms where `net_connect.wrap` replaces std's connect. Elsewhere,
/// such as the wasm builds, nothing is kept.
pub const supported = switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

/// Steps kept, newest last.
pub const capacity = 32;

/// Room for a host name, and for an IP address with its port.
const max_target_len = net.HostName.max_len;

pub const Kind = enum { lookup, connect, open };

pub const Result = union(enum) {
    running,
    ok,
    /// The error's name, which lives as long as the program.
    failed: []const u8,

    pub fn name(self: Result) []const u8 {
        return switch (self) {
            .running => "running",
            .ok => "ok",
            .failed => |err_name| err_name,
        };
    }
};

pub const Step = struct {
    kind: Kind = .lookup,
    target_bytes: [max_target_len]u8 = @splat(0),
    target_len: u16 = 0,
    /// Wall-clock start, in milliseconds since the epoch.
    started_at_ms: i64 = 0,
    /// The whole step, or for a running one the time so far.
    duration_ms: u64 = 0,
    result: Result = .running,

    /// A host name for a lookup and an open; an address and port for a connect.
    pub fn target(self: *const Step) []const u8 {
        return self.target_bytes[0..self.target_len];
    }
};

/// Names one started step for `finish`. Ids never repeat in a process, so a
/// step that a reset or newer steps pushed out is never mistaken for another.
pub const Id = u64;

const Slot = struct {
    id: Id = 0,
    started_awake_ms: i64 = 0,
    step: Step = .{},
};

/// The kept steps. Every time comes in as an argument, so the ring reads no
/// clock and takes no lock.
const Ring = struct {
    slots: [capacity]Slot = undefined,
    head: usize = 0,
    stored: usize = 0,
    next_id: Id = 0,
    /// Steps begun this session, including those no longer kept.
    total: u64 = 0,

    fn begin(self: *Ring, kind: Kind, target: []const u8, started_at_ms: i64, started_awake_ms: i64) Id {
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        const id = self.next_id;
        const slot = &self.slots[self.head];
        slot.* = .{ .id = id, .started_awake_ms = started_awake_ms, .step = .{ .kind = kind, .started_at_ms = started_at_ms } };
        const safe_target = if (kind != .connect and text_utils.textHoldsDelimitedKey(target)) redacted_host else target;
        const len = @min(safe_target.len, max_target_len);
        @memcpy(slot.step.target_bytes[0..len], safe_target[0..len]);
        slot.step.target_len = @intCast(len);
        self.head = (self.head + 1) % capacity;
        if (self.stored < capacity) self.stored += 1;
        self.total +|= 1;
        return id;
    }

    /// Does nothing when the step is no longer kept.
    fn finish(self: *Ring, id: Id, result: Result, finished_awake_ms: i64) void {
        const slot = self.find(id) orelse return;
        if (slot.step.result != .running) return;
        slot.step.result = result;
        slot.step.duration_ms = elapsedMs(slot.started_awake_ms, finished_awake_ms);
    }

    fn find(self: *Ring, id: Id) ?*Slot {
        for (0..self.stored) |i| {
            const slot = &self.slots[(self.head + capacity - 1 - i) % capacity];
            if (slot.id == id) return slot;
        }
        return null;
    }

    /// Copies the newest kept steps into `out`, oldest first. A running
    /// step's duration is its time until `now_awake_ms`.
    fn snapshot(self: *const Ring, now_awake_ms: i64, out: []Step) usize {
        const n = @min(self.stored, out.len);
        for (out[0..n], 0..) |*copy, i| {
            const slot = &self.slots[(self.head + capacity - n + i) % capacity];
            copy.* = slot.step;
            if (slot.step.result == .running) copy.duration_ms = elapsedMs(slot.started_awake_ms, now_awake_ms);
        }
        return n;
    }

    /// Keeps `next_id`, so a step begun before the reset finds no slot.
    fn reset(self: *Ring) void {
        self.head = 0;
        self.stored = 0;
        self.total = 0;
    }
};

fn elapsedMs(from_ms: i64, to_ms: i64) u64 {
    return std.math.cast(u64, to_ms -| from_ms) orelse 0;
}

var mutex: std.Io.Mutex = .init;
var ring: Ring = .{};

fn wallMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_ms));
}

fn awakeMs(io: std.Io) i64 {
    return @intCast(@divFloor(std.Io.Timestamp.now(io, .awake).nanoseconds, std.time.ns_per_ms));
}

/// Keeps a running step of `kind` for `target` and returns its id for `finish`.
pub fn begin(io: std.Io, kind: Kind, target: []const u8) Id {
    if (comptime !supported) return 0;
    const started_at_ms = wallMs(io);
    const started_awake_ms = awakeMs(io);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.begin(kind, target, started_at_ms, started_awake_ms);
}

/// `begin` for a TCP connect to `address`.
pub fn beginConnect(io: std.Io, address: *const net.IpAddress) Id {
    if (comptime !supported) return 0;
    var buffer: [max_target_len]u8 = undefined;
    const target = std.mem.print(&buffer, "{f}", .{address.*}) catch buffer[0..0];
    return begin(io, .connect, target);
}

/// Ends the step `id` with `err`, or as ok when `err` is null.
pub fn finish(io: std.Io, id: Id, err: ?anyerror) void {
    if (comptime !supported) return;
    const result: Result = if (err) |e| .{ .failed = @errorName(e) } else .ok;
    const finished_awake_ms = awakeMs(io);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.finish(id, result, finished_awake_ms);
}

/// Copies the newest kept steps into `out`, oldest first.
pub fn snapshot(io: std.Io, out: []Step) usize {
    if (comptime !supported) return 0;
    const now_awake_ms = awakeMs(io);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.snapshot(now_awake_ms, out);
}

/// Steps begun this session, including those no longer kept.
pub fn count(io: std.Io) u64 {
    if (comptime !supported) return 0;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return ring.total;
}

pub fn reset(io: std.Io) void {
    if (comptime !supported) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    ring.reset();
}

/// Whether looking up `name` asks DNS. An IP address, such as a proxy's or
/// `net_connect.tunnel_host`, resolves to itself with no query.
fn asksDns(name: []const u8) bool {
    _ = net.IpAddress.parse(name, 0) catch return true;
    return false;
}

// Installed before threads start, like `net_connect.wrap`.
var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

/// `inner` with each DNS lookup kept as a step. The vtable is process
/// storage, so every call must pass the same `inner` vtable.
pub fn wrap(inner: std.Io) std.Io {
    if (comptime !supported) return inner;
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.netLookup = netLookup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn netLookup(
    userdata: ?*anyopaque,
    host_name: net.HostName,
    resolved: *std.Io.Queue(net.HostName.LookupResult),
    options: net.HostName.LookupOptions,
) net.HostName.LookupError!void {
    const inner = wrapped_inner.?;
    if (!asksDns(host_name.bytes)) return inner.netLookup(userdata, host_name, resolved, options);
    const io: std.Io = .{ .userdata = userdata, .vtable = inner };
    const id = begin(io, .lookup, host_name.bytes);
    inner.netLookup(userdata, host_name, resolved, options) catch |err| {
        finish(io, id, err);
        return err;
    };
    finish(io, id, null);
}

test "net steps keep the newest steps past capacity and finish only kept ones" {
    var steps: Ring = .{};
    const first = steps.begin(.lookup, "first.example", 1_000, 10);
    var last: Id = 0;
    for (0..capacity) |i| last = steps.begin(.connect, "192.0.2.1:443", 2_000 + @as(i64, @intCast(i)), 20);
    steps.finish(first, .ok, 30);
    steps.finish(last, .{ .failed = "ConnectionRefused" }, 25);

    var out: [capacity]Step = undefined;
    try std.testing.expectEqual(@as(usize, capacity), steps.snapshot(100, &out));
    try std.testing.expectEqual(@as(u64, capacity + 1), steps.total);
    for (&out) |*kept| {
        try std.testing.expectEqual(Kind.connect, kept.kind);
        try std.testing.expectEqualStrings("192.0.2.1:443", kept.target());
    }
    try std.testing.expectEqual(@as(i64, 2_000), out[0].started_at_ms);
    const newest = out[capacity - 1];
    try std.testing.expectEqualStrings("ConnectionRefused", newest.result.name());
    try std.testing.expectEqual(@as(u64, 5), newest.duration_ms);
}

test "net steps show a running step with its time so far until it finishes" {
    var steps: Ring = .{};
    const open = steps.begin(.open, "gateway.example", 5_000, 1_000);
    var out: [capacity]Step = undefined;
    try std.testing.expectEqual(@as(usize, 1), steps.snapshot(31_000, &out));
    try std.testing.expectEqual(Result.running, out[0].result);
    try std.testing.expectEqual(@as(u64, 30_000), out[0].duration_ms);

    steps.finish(open, .{ .failed = "Canceled" }, 31_500);
    steps.finish(open, .ok, 40_000);
    _ = steps.snapshot(50_000, &out);
    try std.testing.expectEqualStrings("Canceled", out[0].result.name());
    try std.testing.expectEqual(@as(u64, 30_500), out[0].duration_ms);
}

test "net steps reset clears the steps and a step begun before it finds no slot" {
    var steps: Ring = .{};
    const before = steps.begin(.open, "gateway.example", 1, 1);
    steps.reset();
    try std.testing.expectEqual(@as(u64, 0), steps.total);
    const after = steps.begin(.lookup, "gateway.example", 2, 2);
    steps.finish(before, .ok, 3);
    var out: [capacity]Step = undefined;
    try std.testing.expectEqual(@as(usize, 1), steps.snapshot(9, &out));
    try std.testing.expectEqual(Result.running, out[0].result);
    steps.finish(after, .ok, 4);
    _ = steps.snapshot(9, &out);
    try std.testing.expectEqual(Result.ok, out[0].result);
}

test "net steps keep a long target cut to its limit" {
    var steps: Ring = .{};
    const long: [max_target_len + 10]u8 = @splat('a');
    _ = steps.begin(.lookup, &long, 1, 1);
    var out: [1]Step = undefined;
    _ = steps.snapshot(1, &out);
    try std.testing.expectEqual(@as(usize, max_target_len), out[0].target().len);
}

test "net steps time a DNS lookup but not an IP address" {
    try std.testing.expect(asksDns("ai-gateway.vercel.sh"));
    try std.testing.expect(asksDns("localhost"));
    try std.testing.expect(!asksDns("127.0.0.1"));
    try std.testing.expect(!asksDns("100::"));
}

test "net steps redact key-bearing hostnames before storage while keeping addresses" {
    var steps: Ring = .{};
    _ = steps.begin(.lookup, "api.vck_FakeKey0123456789abcdef.example.com", 1, 1);
    _ = steps.begin(.open, "AKIAIOSFODNN7EXAMPLE.example.com:443", 2, 2);
    _ = steps.begin(.connect, "192.0.2.1:443", 3, 3);
    _ = steps.begin(.lookup, "gateway.example", 4, 4);
    _ = steps.begin(.lookup, "prefix-AKIAIOSFODNN7EXAMPLE.invalid", 5, 5);

    var out: [5]Step = undefined;
    try std.testing.expectEqual(@as(usize, 5), steps.snapshot(6, &out));
    try std.testing.expectEqualStrings("[redacted]", out[0].target());
    try std.testing.expectEqualStrings("[redacted]", out[1].target());
    try std.testing.expectEqualStrings("192.0.2.1:443", out[2].target());
    try std.testing.expectEqualStrings("gateway.example", out[3].target());
    try std.testing.expectEqualStrings("[redacted]", out[4].target());
}

test "net steps zero-initialized ring assigns positive ids" {
    var steps: Ring = .{};
    try std.testing.expectEqual(@as(Id, 0), steps.next_id);
    const first = steps.begin(.open, "gateway.example", 1, 1);
    const second = steps.begin(.lookup, "gateway.example", 2, 2);
    try std.testing.expectEqual(@as(Id, 1), first);
    try std.testing.expectEqual(@as(Id, 2), second);
}
