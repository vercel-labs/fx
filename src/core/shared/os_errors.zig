//! The OS error codes behind `error.Unexpected` on the network, for `/trace`.
//!
//! Zig 0.17's `std.Io.Threaded` reports a socket or resolver errno that it
//! has no name for as `error.Unexpected`, and in release builds it does the
//! same for an errno it treats as a bug, such as `EINVAL` from `recvmsg`. The
//! errno is lost there, so a model request that fails this way says only
//! "Unexpected". These calls run inside std, so no call site in fx can read
//! the errno, and `wrap` checks them in the `std.Io` vtable instead: each
//! network read, write, receive, send, and DNS lookup that std runs without
//! a timeout. When one returns `error.Unexpected`, it notes the errno that
//! the call left in libc's `errno` on the same thread, or no errno for a
//! lookup. A call with a timeout goes through std's batch path, which `wrap`
//! does not see; fx makes none. fx's own connect in `net_connect.zig` notes
//! its errno here itself.
//!
//! No open upstream issue asks std to keep this errno. The GitHub issue
//! "Preserve platform error codes" (https://github.com/ziglang/zig/issues/2389)
//! was closed in 2020, and Codeberg has no open issue for it.
//!
//! The newest `capacity` notes are kept, process-wide and lock-protected.
//! `diagnostics.resetForTest` clears them. Imports only the standard library.
const std = @import("std");
const builtin = @import("builtin");

/// Every fx build links libc, whose `errno` holds the code after the call.
/// Elsewhere, such as the wasm builds, nothing is noted, and the functions
/// below compile to nothing.
pub const supported = builtin.link_libc and switch (builtin.target.os.tag) {
    .macos, .linux => true,
    else => false,
};

/// Notes kept, newest last.
pub const capacity = 16;

/// The call that returned `error.Unexpected`.
pub const Call = enum {
    /// A DNS lookup, noted without an errno. getaddrinfo reports its own
    /// codes and sets errno for only some of them, so the errno left after
    /// a lookup can be older than the lookup.
    lookup,
    connect,
    read,
    write,
    receive,
    send,
};

pub const Note = struct {
    /// Wall-clock time of the failure, in milliseconds since the epoch.
    at_ms: i64 = 0,
    call: Call = .read,
    /// The errno, or 0 when the call left none.
    errno: u16 = 0,

    /// The errno's name without its `E`, such as `INVAL`, or null when it
    /// is 0 or has no name on this OS.
    pub fn errnoName(self: Note) ?[]const u8 {
        if (comptime !supported) return null;
        if (self.errno == 0) return null;
        const err = std.enums.fromInt(std.posix.E, self.errno) orelse return null;
        // Linux's `E` is non-exhaustive, so `@tagName` would panic on a
        // code it has no name for.
        return std.enums.tagName(std.posix.E, err);
    }
};

const dns_capacity: usize = if (supported) 32 else 0;

const DnsNote = struct {
    host_buf: [255]u8 = @splat(0),
    host_len: u8 = 0,
    eai_code: i32 = 0,
    at_boot_ms: i64 = 0,
};

/// Records the `getaddrinfo` `EAI_*` code for a failed DNS lookup of `host` in
/// the process-wide mutex-guarded ring so callers can read it even when
/// `netLookup` ran on a different worker thread.
pub fn noteDns(io: std.Io, host: []const u8, eai_code: i32) void {
    if (comptime !supported) return;
    const at_boot_ms: i64 = @intCast(@divFloor(std.Io.Clock.Timestamp.now(io, .boot).raw.nanoseconds, std.time.ns_per_ms));
    var entry: DnsNote = .{
        .eai_code = eai_code,
        .at_boot_ms = at_boot_ms,
    };
    const len = @min(host.len, entry.host_buf.len);
    @memcpy(entry.host_buf[0..len], host[0..len]);
    entry.host_len = @intCast(len);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    dns_notes[dns_head] = entry;
    dns_head = (dns_head + 1) % dns_capacity;
    if (dns_stored < dns_capacity) dns_stored += 1;
}

/// Returns the static `EAI_*` name of the newest recorded failed DNS lookup for
/// `host` at or after `since_boot_ms`, or null when none matches or the code
/// has no name on this OS.
pub fn lastDnsErrorNameForHost(io: std.Io, host: []const u8, since_boot_ms: i64) ?[]const u8 {
    if (comptime !supported) return null;
    const code: i32 = blk: {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        var i: usize = 0;
        while (i < dns_stored) : (i += 1) {
            const idx = (dns_head + dns_capacity - 1 - i) % dns_capacity;
            const entry = &dns_notes[idx];
            if (entry.at_boot_ms < since_boot_ms) continue;
            if (std.ascii.eqlIgnoreCase(entry.host_buf[0..entry.host_len], host)) break :blk entry.eai_code;
        }
        return null;
    };
    return eaiName(code);
}

fn eaiName(code: i32) ?[]const u8 {
    if (code == 0) return null;
    const info = @typeInfo(std.c.EAI).@"enum";
    inline for (info.field_names, info.field_values) |name, value| {
        if (comptime std.mem.eql(u8, name, "MAX")) continue;
        if (code == value) return "EAI_" ++ name;
    }
    return null;
}

var mutex: std.Io.Mutex = .init;
var notes: [capacity]Note = @splat(.{});
var head: usize = 0;
var stored: usize = 0;
var dns_notes: [dns_capacity]DnsNote = @splat(.{});
var dns_head: usize = 0;
var dns_stored: usize = 0;
/// Notes this session, including those no longer kept.
var total: u64 = 0;

/// Keeps a note of `call` failing with `errno`.
pub fn note(io: std.Io, call: Call, errno: u16) void {
    if (comptime !supported) return;
    const now = std.Io.Timestamp.now(io, .real);
    const entry: Note = .{
        .at_ms = @intCast(@divFloor(now.nanoseconds, std.time.ns_per_ms)),
        .call = call,
        .errno = errno,
    };
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    notes[head] = entry;
    head = (head + 1) % capacity;
    if (stored < capacity) stored += 1;
    total +|= 1;
}

/// Copies the newest kept notes into `out`, oldest first.
pub fn snapshot(io: std.Io, out: []Note) usize {
    if (comptime !supported) return 0;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    const n = @min(stored, out.len);
    for (out[0..n], 0..) |*slot, i| slot.* = notes[(head + capacity - n + i) % capacity];
    return n;
}

/// Notes this session, including those no longer kept.
pub fn count(io: std.Io) u64 {
    if (comptime !supported) return 0;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    return total;
}

pub fn reset(io: std.Io) void {
    if (comptime !builtin.is_test) @compileError("reset is test-only");
    if (comptime !supported) return;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    head = 0;
    stored = 0;
    total = 0;
    dns_head = 0;
    dns_stored = 0;
}

/// libc's `errno` on this thread right after std returned `error.Unexpected`,
/// or 0 when it is not known. With `std.options.unexpected_error_tracing`, as
/// in Debug builds, std first prints the code and a stack trace, which can
/// change `errno`, so this is 0 there.
fn errnoAfterUnexpected() u16 {
    if (comptime !supported or std.options.unexpected_error_tracing) return 0;
    return std.math.cast(u16, std.c._errno().*) orelse 0;
}

// Installed before threads start, like `net_connect.wrap`.
var wrapped_vtable: std.Io.VTable = undefined;
var wrapped_inner: ?*const std.Io.VTable = null;

/// `inner` with its `operate` and `netLookup` checked for `error.Unexpected`.
/// The vtable is process storage, so every call must pass the same `inner`
/// vtable.
pub fn wrap(inner: std.Io) std.Io {
    if (comptime !supported) return inner;
    if (wrapped_inner) |vtable| {
        std.debug.assert(vtable == inner.vtable);
    } else {
        wrapped_vtable = inner.vtable.*;
        wrapped_vtable.operate = operate;
        wrapped_vtable.netLookup = netLookup;
        wrapped_inner = inner.vtable;
    }
    return .{ .userdata = inner.userdata, .vtable = &wrapped_vtable };
}

fn operate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const inner = wrapped_inner.?;
    const result = try inner.operate(userdata, operation);
    // Read before anything else can set errno again.
    if (unexpectedCall(result)) |call| note(.{ .userdata = userdata, .vtable = inner }, call, errnoAfterUnexpected());
    return result;
}

fn netLookup(
    userdata: ?*anyopaque,
    host_name: std.Io.net.HostName,
    resolved: *std.Io.Queue(std.Io.net.HostName.LookupResult),
    options: std.Io.net.HostName.LookupOptions,
) std.Io.net.HostName.LookupError!void {
    const inner = wrapped_inner.?;
    return inner.netLookup(userdata, host_name, resolved, options) catch |err| {
        if (err == error.Unexpected) note(.{ .userdata = userdata, .vtable = inner }, .lookup, 0);
        return err;
    };
}

/// The network call whose result is `error.Unexpected`, or null.
fn unexpectedCall(result: std.Io.Operation.Result) ?Call {
    return switch (result) {
        .net_read => |r| if (r) |_| null else |err| if (err == error.Unexpected) .read else null,
        .net_write => |r| if (r) |_| null else |err| if (err == error.Unexpected) .write else null,
        .net_receive => |r| if (r[0]) |err| if (err == error.Unexpected) .receive else null else null,
        .net_send => |r| if (r[0]) |err| if (err == error.Unexpected) .send else null else null,
        else => null,
    };
}

test "notes keep the call and errno and drop the oldest past capacity" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    reset(io);
    defer reset(io);
    note(io, .connect, @backingInt(std.posix.E.HOSTDOWN));
    for (0..capacity) |_| note(io, .read, @backingInt(std.posix.E.INVAL));

    var out: [capacity]Note = undefined;
    try std.testing.expectEqual(@as(usize, capacity), snapshot(io, &out));
    try std.testing.expectEqual(@as(u64, capacity + 1), count(io));
    for (out) |kept| {
        try std.testing.expectEqual(Call.read, kept.call);
        try std.testing.expectEqualStrings("INVAL", kept.errnoName().?);
        try std.testing.expect(kept.at_ms > 0);
    }
}

test "an errno without a name has no name" {
    try std.testing.expectEqual(@as(?[]const u8, null), (Note{ .errno = 0 }).errnoName());
    try std.testing.expectEqual(@as(?[]const u8, null), (Note{ .errno = std.math.maxInt(u16) }).errnoName());
}

test "only network results that are error.Unexpected are noted" {
    try std.testing.expectEqual(@as(?Call, .read), unexpectedCall(.{ .net_read = error.Unexpected }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_read = error.ConnectionResetByPeer }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_read = .{ .data_len = 1 } }));
    try std.testing.expectEqual(@as(?Call, .write), unexpectedCall(.{ .net_write = error.Unexpected }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_write = 3 }));
    try std.testing.expectEqual(@as(?Call, .receive), unexpectedCall(.{ .net_receive = .{ error.Unexpected, 0 } }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .net_receive = .{ null, 1 } }));
    try std.testing.expectEqual(@as(?Call, .send), unexpectedCall(.{ .net_send = .{ error.Unexpected, 0 } }));
    try std.testing.expectEqual(@as(?Call, null), unexpectedCall(.{ .file_read_streaming = error.Unexpected }));
}

test "DNS error ring matches newest host entry case-insensitively and honors boot cutoff" {
    if (comptime !supported) return error.SkipZigTest;
    const io = std.testing.io;
    reset(io);
    defer reset(io);
    const before_ms: i64 = @intCast(@divFloor(std.Io.Clock.Timestamp.now(io, .boot).raw.nanoseconds, std.time.ns_per_ms));
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "api.example.com", before_ms));

    noteDns(io, "api.example.com", @intCast(@backingInt(std.c.EAI.NONAME)));
    noteDns(io, "other.example.com", @intCast(@backingInt(std.c.EAI.FAIL)));
    try std.testing.expectEqualStrings("EAI_NONAME", lastDnsErrorNameForHost(io, "API.EXAMPLE.COM", before_ms).?);
    try std.testing.expectEqualStrings("EAI_FAIL", lastDnsErrorNameForHost(io, "other.example.com", before_ms).?);
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "missing.example.com", before_ms));

    // Newer entry wins for the same host.
    noteDns(io, "api.example.com", @intCast(@backingInt(std.c.EAI.AGAIN)));
    try std.testing.expectEqualStrings("EAI_AGAIN", lastDnsErrorNameForHost(io, "api.example.com", before_ms).?);

    // Cutoff after the recorded boot timestamp filters out older entries.
    const future_ms: i64 = @intCast(@divFloor(std.Io.Clock.Timestamp.now(io, .boot).raw.nanoseconds, std.time.ns_per_ms) + 60_000);
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "api.example.com", future_ms));

    // Zero and unknown codes return null.
    noteDns(io, "api.example.com", 0);
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "api.example.com", before_ms));
    noteDns(io, "api.example.com", std.math.maxInt(i32));
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "api.example.com", before_ms));

    // Filling past dns_capacity evicts the oldest entry.
    noteDns(io, "evicted.example.com", @intCast(@backingInt(std.c.EAI.NONAME)));
    for (0..dns_capacity) |_| noteDns(io, "fill.example.com", @intCast(@backingInt(std.c.EAI.AGAIN)));
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "evicted.example.com", before_ms));
    try std.testing.expectEqualStrings("EAI_AGAIN", lastDnsErrorNameForHost(io, "fill.example.com", before_ms).?);

    reset(io);
    try std.testing.expectEqual(@as(?[]const u8, null), lastDnsErrorNameForHost(io, "fill.example.com", before_ms));
}
