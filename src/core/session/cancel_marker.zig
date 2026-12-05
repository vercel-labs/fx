//! The cancel marker: one thread per process that writes the durable mark
//! of every turn the person cancelled, `turn_cancelling`, and syncs it (D108).
//!
//! The thread that takes a cancel (the ACP reader, the terminal's input, or
//! `fx ask`'s signal handler) only sets the turn's cancel flag and calls
//! `wake`, one `write(2)`, so no input or render path waits on the disk
//! (`RULES.md` R2.1) and a signal handler can call it. The marker then runs
//! the session adapter's scan, which writes each missing mark. A close calls
//! `waitMarked`, which waits for a scan that started after its call to find
//! no mark missing, up to one shared deadline
//! (`tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel).
//!
//! The thread lives as long as the process, as the closer's does: nothing
//! fx owns outlives the process, and a scan holds nothing across its end.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");

/// Writes every missing mark it can and returns how many cancelled turns
/// still lack one because another thread holds their session right now. A
/// mark whose write failed counts as done: the scan logs it, and trying
/// again would only spin.
pub const Scan = *const fn () usize;

/// WebAssembly and single-threaded builds have no thread to give it; a close
/// writes their marks on its own thread.
const supported = !builtin.single_threaded and builtin.target.os.tag != .wasi and builtin.target.os.tag != .freestanding;

/// How long the marker waits before it tries again a mark it could not
/// write, such as one whose session another thread holds.
const retry_ms: u64 = 5;

/// The wake pipe's write end. `wake` reads it from any thread and from a
/// signal handler, so it is atomic; -1 until the marker runs.
var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
/// Scans begun and finished, and the missing marks the newest finished
/// scan left. A wait compares them against the scan count at its call.
var scans_started: std.atomic.Value(u64) = .init(0);
var scans_done: std.atomic.Value(u64) = .init(0);
var missing: std.atomic.Value(usize) = .init(0);

var start_mutex: std.Io.Mutex = .init;
/// Under `start_mutex`.
var started = false;

/// Starts the marker once per process. Safe to call from any thread and any
/// number of times. Returns false when the thread cannot run; a close then
/// writes the marks on its own thread (`waitMarked`).
pub fn start(scan: Scan) bool {
    if (comptime !supported) return false;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    if (started) return true;
    // Close-on-exec, so the commands and servers fx starts do not inherit it.
    const pipe = std.Io.Threaded.pipe2(.{ .CLOEXEC = true }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        return false;
    };
    // `wake` runs in `fx ask`'s SIGINT handler, so its write must never
    // block: on a full pipe it fails at once, and the byte already there
    // wakes the marker. The read end stays blocking for the marker's wait.
    setNonBlocking(pipe[1]) catch {
        debug_trace.logf("session", "event=cancel_marker_unavailable err=FileControlFailed", .{});
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
        return false;
    };
    const thread = std.Thread.spawn(.{}, markerMain, .{ pipe[0], scan }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
        return false;
    };
    thread.detach();
    wake_write.store(pipe[1], .release);
    started = true;
    return true;
}

/// Asks the marker to scan. Async-signal-safe: one atomic load and one
/// `write(2)`. Before `start` it does nothing; the close's own scan covers
/// that case.
pub fn wake() void {
    if (comptime !supported) return;
    const fd = wake_write.load(.acquire);
    if (fd < 0) return;
    const byte = [1]u8{1};
    // A full pipe already holds a wake the marker has not read, so a lost
    // byte loses no scan.
    _ = std.c.write(fd, &byte, 1);
}

/// For a close: wakes the marker and waits until a scan that began after
/// this call leaves no mark missing, or until `deadline_ms` on the awake
/// clock. Without a marker, `scan` runs on the calling thread. Returns
/// whether every cancelled turn has its mark.
pub fn waitMarked(scan: Scan, deadline_ms: i64) bool {
    if (comptime !supported) return scan() == 0;
    if (wake_write.load(.acquire) < 0) return scan() == 0;
    while (true) {
        const wanted = scans_started.load(.seq_cst) + 1;
        wake();
        while (scans_done.load(.seq_cst) < wanted) {
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
            sleepMs(1);
        }
        if (missing.load(.seq_cst) == 0) return true;
        if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
    }
}

fn setNonBlocking(fd: std.posix.fd_t) error{FileControlFailed}!void {
    const posix = std.posix;
    const flags = while (true) {
        const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
        switch (posix.errno(rc)) {
            .SUCCESS => break @as(usize, @intCast(rc)),
            .INTR => continue,
            else => return error.FileControlFailed,
        }
    };
    const nonblock = @as(usize, 1) << @bitOffsetOf(posix.O, "NONBLOCK");
    while (true) switch (posix.errno(posix.system.fcntl(fd, posix.F.SETFL, flags | nonblock))) {
        .SUCCESS => return,
        .INTR => continue,
        else => return error.FileControlFailed,
    };
}

/// Owns the pipe's read end.
fn markerMain(wake_read: std.posix.fd_t, scan: Scan) void {
    defer _ = std.c.close(wake_read);
    var buffer: [64]u8 = undefined;
    while (true) {
        const read = std.c.read(wake_read, &buffer, buffer.len);
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        // Only a test's reset closes the write end.
        if (read <= 0) return;
        while (true) {
            _ = scans_started.fetchAdd(1, .seq_cst);
            const left = scan();
            missing.store(left, .seq_cst);
            _ = scans_done.fetchAdd(1, .seq_cst);
            if (left == 0) break;
            // A test's reset ends the marker even while a mark waits.
            if (builtin.is_test and wake_write.load(.acquire) < 0) return;
            sleepMs(retry_ms);
        }
    }
}

fn sleepMs(ms: u64) void {
    // A failed sleep only makes the next look come sooner; every wait here
    // ends on its own condition or its deadline (RULES R3.1).
    io_mod.getIo().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

/// Test-only: stops the marker so the next `start` begins again.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    const fd = wake_write.swap(-1, .seq_cst);
    if (fd >= 0) _ = std.c.close(fd);
    started = false;
}

// Tests.

const TestScan = struct {
    var left: std.atomic.Value(usize) = .init(0);
    var calls: std.atomic.Value(usize) = .init(0);

    fn scan() usize {
        _ = calls.fetchAdd(1, .seq_cst);
        const now = left.load(.seq_cst);
        if (now > 0) left.store(now - 1, .seq_cst);
        return left.load(.seq_cst);
    }
};

test "waitMarked waits for a scan after its call and for every mark" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(3, .seq_cst);
    TestScan.calls.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expectEqual(@as(usize, 0), TestScan.left.load(.seq_cst));
    try std.testing.expect(TestScan.calls.load(.seq_cst) >= 3);
}

test "a wake never waits, even on a full pipe, so a signal handler may call it" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    const fd = wake_write.load(.seq_cst);
    const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(rc));
    const nonblock = @as(usize, 1) << @bitOffsetOf(std.posix.O, "NONBLOCK");
    try std.testing.expect(@as(usize, @intCast(rc)) & nonblock != 0);
    // Far more wakes than a pipe holds return, whatever the marker drained.
    for (0..200_000) |_| wake();
}

test "waitMarked without a marker scans on the calling thread" {
    resetForTest();
    TestScan.left.store(1, .seq_cst);
    TestScan.calls.store(0, .seq_cst);
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expectEqual(@as(usize, 1), TestScan.calls.load(.seq_cst));
}

const StuckScan = struct {
    fn scan() usize {
        return 1;
    }
};

test "waitMarked gives up at its deadline when a mark cannot be written" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    const began = io_mod.awakeMilliTimestamp();
    try std.testing.expect(!waitMarked(StuckScan.scan, began + 50));
    try std.testing.expect(io_mod.awakeMilliTimestamp() - began < 5_000);
}
