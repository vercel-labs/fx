//! A lock whose holder stamps the lock file with the time, on the awake
//! clock, when it takes it and again before each step of its work, every step
//! ending within a bound its users agree on. A waiter gives up once the stamp,
//! or its own start if later, is `wait_ms` old: that bound plus `slack_ms`. So
//! a live holder is never given up on however long its work, and one frozen
//! holding the lock (ctrl+z) costs a waiter `wait_ms`. A stamp from the
//! future, a damaged one, or none, as from an older fx, counts as the waiter's
//! start (`tests/tla/mcp_host/StoreLockBudget.tla`).

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const debug_trace = @import("debug_trace.zig");

/// Test-only signal set on `LockBusy` before sleeping in `acquire`.
pub var test_busy_event: std.atomic.Value(?*std.Io.Event) = .init(null);

/// How much longer than a step's bound a waiter gives the holder.
pub const slack_ms: i64 = 2_000;

pub const Taken = struct { lock: io_mod.TimedAdvisoryLock, stamp_ms: i64 };

/// Lock file `name` in `dir`, stamped, for a waiter that started at
/// `started`, or `error.LockBusy` once its holder's stamp is `wait_ms` old.
/// `ops` tries the lock; `label` names it in `scope`'s traces.
pub fn acquire(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    started: i64,
    wait_ms: i64,
    ops: io_mod.LockOps,
    scope: []const u8,
    label: []const u8,
) !Taken {
    return acquireWithCancel(dir, name, started, wait_ms, ops, scope, label, null);
}

/// Like `acquire`, returning `error.Cancelled` promptly when `cancel_flag` is
/// set before a try-lock or before sleeping between attempts.
pub fn acquireWithCancel(
    dir: *io_mod.VerifiedDir,
    name: []const u8,
    started: i64,
    wait_ms: i64,
    ops: io_mod.LockOps,
    scope: []const u8,
    label: []const u8,
    cancel_flag: ?*const std.atomic.Value(bool),
) !Taken {
    var waited = false;
    while (true) {
        if (cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
        if (io_mod.acquireTimedAdvisoryLockWithOps(dir, name, 0, ops)) |advisory| {
            const now = io_mod.awakeMilliTimestamp();
            writeStamp(advisory.file, now, scope);
            debug_trace.logfDynamic(scope, "{s} lock taken stamp={d} started={d}", .{ label, now, started });
            return .{ .lock = advisory, .stamp_ms = now };
        } else |err| if (err != error.LockBusy) return err;
        const stamp = readStamp(dir, name);
        const now = io_mod.awakeMilliTimestamp();
        if (expired(stamp, started, now, wait_ms)) {
            debug_trace.logfDynamic(scope, "{s} lock given up stamp={?d} started={d} at={d}", .{ label, stamp, started, now });
            return error.LockBusy;
        }
        // Only a waiter that sleeps says it waits; a try-lock gives up above.
        if (!waited) {
            waited = true;
            debug_trace.logfDynamic(scope, "{s} lock waiting started={d}", .{ label, started });
        }
        if (comptime builtin.is_test) {
            if (test_busy_event.load(.acquire)) |ev| ev.set(io_mod.getIo());
        }
        if (cancel_flag) |flag| if (flag.load(.acquire)) return error.Cancelled;
        io_mod.sleep(10 * std.time.ns_per_ms);
    }
}

/// Stamps a held lock again, before its holder's next step, and returns the stamp.
pub fn restamp(file: std.Io.File, scope: []const u8, label: []const u8) i64 {
    const now = io_mod.awakeMilliTimestamp();
    writeStamp(file, now, scope);
    debug_trace.logfDynamic(scope, "{s} lock stamped stamp={d}", .{ label, now });
    return now;
}

/// Writes a stamp over the lock file's first 8 bytes. A holder whose stamp
/// didn't land still holds the lock; its waiters time it from an older stamp
/// or their own start, as with an older fx.
pub fn writeStamp(file: std.Io.File, now_ms: i64, scope: []const u8) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, now_ms, .little);
    file.writePositionalAll(io_mod.getIo(), &bytes, 0) catch |err|
        debug_trace.logfDynamic(scope, "lock stamp not written err={s}", .{@errorName(err)});
}

/// The stamp the holder of lock file `name` wrote, or null when there is none to read.
pub fn readStamp(dir: *io_mod.VerifiedDir, name: []const u8) ?i64 {
    const io = io_mod.getIo();
    var file = dir.dir.openFile(io, name, .{
        .mode = .read_only,
        .allow_directory = false,
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch return null;
    defer file.close(io);
    var bytes: [8]u8 = undefined;
    const n = file.readPositionalAll(io, &bytes, 0) catch return null;
    if (n != bytes.len) return null;
    return std.mem.readInt(i64, &bytes, .little);
}

/// Pure: when a waiter that started at `started_ms` times a holder whose
/// stamp reads `stamp_ms` from, at `now_ms`. A stamp from before the waiter
/// started, or from the future (damaged, or from before a reboot), counts as
/// its start.
pub fn stampFrom(stamp_ms: ?i64, started_ms: i64, now_ms: i64) i64 {
    const t = stamp_ms orelse return started_ms;
    return if (t > started_ms and t <= now_ms) t else started_ms;
}

/// Pure: whether a waiter gives up at `now_ms`.
pub fn expired(stamp_ms: ?i64, started_ms: i64, now_ms: i64, wait_ms: i64) bool {
    return now_ms -| stampFrom(stamp_ms, started_ms, now_ms) >= wait_ms;
}

const testing = std.testing;

test "a waiter gives up only once the holder's stamp, or its own start if later, is wait_ms old" {
    const started: i64 = 1_000_000;
    const wait: i64 = 17_000;
    // No stamp: timed from its own start.
    try testing.expect(!expired(null, started, started + wait - 1, wait));
    try testing.expect(expired(null, started, started + wait, wait));
    // A holder that stamped after the waiter started gets its whole wait from then.
    const stamped = started + 9_000;
    try testing.expect(!expired(stamped, started, stamped + wait - 1, wait));
    try testing.expect(expired(stamped, started, stamped + wait, wait));
    // A stamp from before the waiter started, or from the future, counts as its start.
    try testing.expect(expired(started - 60_000, started, started + wait, wait));
    try testing.expect(!expired(started - 60_000, started, started + wait - 1, wait));
    try testing.expect(!expired(started + wait + 5, started, started + wait - 1, wait));
    try testing.expect(expired(std.math.maxInt(i64), started, started + wait, wait));
    try testing.expect(expired(std.math.minInt(i64), started, started + wait, wait));
}

test "a held lock's stamp reads back, and a waiter that can't wait gives up at once" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true }) };
    defer dir.close();

    var held = try acquire(&dir, "test.lock", io_mod.awakeMilliTimestamp(), 0, .{}, "test", "test");
    defer held.lock.release();
    try testing.expectEqual(@as(?i64, held.stamp_ms), readStamp(&dir, "test.lock"));
    const again = restamp(held.lock.file, "test", "test");
    try testing.expectEqual(@as(?i64, again), readStamp(&dir, "test.lock"));
    try testing.expectError(error.LockBusy, acquire(&dir, "test.lock", io_mod.awakeMilliTimestamp(), 0, .{}, "test", "test"));
}

test "a waiter traces lock waiting once for a real wait and never for a try-lock" {
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true }) };
    defer dir.close();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var held = try acquire(&dir, "test.lock", io_mod.awakeMilliTimestamp(), 0, .{}, "locktest", "held");
    defer held.lock.release();

    for ([_]struct { wait_ms: i64, waiting_lines: usize }{
        .{ .wait_ms = 0, .waiting_lines = 0 },
        .{ .wait_ms = 40, .waiting_lines = 1 },
    }) |case| {
        const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "lock-trace.log" });
        defer alloc.free(trace_path);
        debug_trace.resetForTest();
        defer debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, trace_path, "locktest");

        try testing.expectError(error.LockBusy, acquire(&dir, "test.lock", io_mod.awakeMilliTimestamp(), case.wait_ms, .{}, "locktest", "waiter"));

        debug_trace.shutdown();
        var file = try std.Io.Dir.openFileAbsolute(testing.io, trace_path, .{});
        defer file.close(testing.io);
        const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
        defer alloc.free(trace);
        try testing.expectEqual(case.waiting_lines, std.mem.count(u8, trace, "waiter lock waiting"));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "waiter lock given up"));
        try std.Io.Dir.deleteFileAbsolute(testing.io, trace_path);
    }
}

test "acquireWithCancel stops before locking or sleeping when cancel_flag is set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir: io_mod.VerifiedDir = .{ .dir = try tmp.dir.openDir(testing.io, ".", .{ .iterate = true }) };
    defer dir.close();

    var cancel = std.atomic.Value(bool).init(true);
    try testing.expectError(
        error.Cancelled,
        acquireWithCancel(&dir, "cancel.lock", io_mod.awakeMilliTimestamp(), 60_000, .{}, "test", "pre", &cancel),
    );

    const FlipOnBusy = struct {
        flag: *std.atomic.Value(bool),
        attempts: usize = 0,
        fn tryLock(raw: ?*anyopaque, _: std.Io.File) anyerror!bool {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.attempts += 1;
            self.flag.store(true, .release);
            return false;
        }
    };
    cancel.store(false, .release);
    var flip: FlipOnBusy = .{ .flag = &cancel };
    try testing.expectError(
        error.Cancelled,
        acquireWithCancel(&dir, "cancel.lock", io_mod.awakeMilliTimestamp(), 60_000, .{ .ctx = &flip, .try_lock = FlipOnBusy.tryLock }, "test", "mid", &cancel),
    );
    try testing.expectEqual(@as(usize, 1), flip.attempts);
}
