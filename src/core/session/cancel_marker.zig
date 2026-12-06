//! The cancel marker: one `std.Io` task per process that writes the durable
//! mark of every turn the person cancelled, `turn_cancelling`, and syncs it
//! (D108).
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
//! The sessions that watch a cancel own it (`RULES.md` R3.9): it runs from
//! the first `start` while one of them is open, and the end of the last one
//! stops it and awaits it (`release`), so an embedded libfx host that
//! destroys its engine keeps no marker and no pipe. The stop closes the wake
//! pipe's write end, which ends the task's wait for a wake and its wait
//! before a retry at once. The closer ends the process with the task
//! running, as it ends every other thread: a scan holds nothing across that
//! end.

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
/// signal handler, so it is atomic; -1 while no marker runs.
var wake_write: std.atomic.Value(std.posix.fd_t) = .init(-1);
/// The wakes between their read of `wake_write` and their write, so a stop
/// closes the descriptor only once no wake can still write to it.
var wakes_in_flight: std.atomic.Value(u32) = .init(0);
/// Set by a stop: the task ends at its next look.
var stop_asked: std.atomic.Value(bool) = .init(false);
/// Scans begun and finished, and the missing marks the newest finished
/// scan left. A wait compares them against the scan count at its call.
var scans_started: std.atomic.Value(u64) = .init(0);
var scans_done: std.atomic.Value(u64) = .init(0);
var missing: std.atomic.Value(usize) = .init(0);

var start_mutex: std.Io.Mutex = .init;
/// The running marker's task, under `start_mutex`.
var marker: ?std.Io.Future(void) = null;
/// The sessions that watch a cancel, under `start_mutex`.
var holders: u32 = 0;

/// Starts the marker if it does not run. Safe to call from any thread and
/// any number of times. Returns false when it cannot run; a close then
/// writes the marks on its own thread (`waitMarked`).
pub fn start(scan: Scan) bool {
    if (comptime !supported) return false;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    if (marker != null) return true;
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
    stop_asked.store(false, .seq_cst);
    marker = io.concurrent(markerMain, .{ pipe[0], scan }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        _ = std.c.close(pipe[0]);
        _ = std.c.close(pipe[1]);
        return false;
    };
    if (builtin.is_test) _ = pipe_ends_open.fetchAdd(2, .seq_cst);
    wake_write.store(pipe[1], .release);
    return true;
}

/// Closes one end of the running marker's wake pipe.
fn closePipeEnd(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
    if (builtin.is_test) _ = pipe_ends_open.fetchSub(1, .seq_cst);
}

/// A session began to watch a cancel: the marker may run until the last
/// such session ends.
pub fn hold() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    holders += 1;
}

/// A session that watched a cancel ended, out of the registry of open turns
/// first, so no scan reaches it. The end of the last one stops the marker
/// and awaits it.
pub fn release() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    std.debug.assert(holders > 0);
    holders -= 1;
    if (holders == 0) stopLocked(io);
}

/// Under `start_mutex`: ends the marker's task and awaits it. A wake that
/// read the old descriptor ends its write first; the closed write end then
/// ends the task's wait.
fn stopLocked(io: std.Io) void {
    var running = marker orelse return;
    stop_asked.store(true, .seq_cst);
    const fd = wake_write.swap(-1, .seq_cst);
    // A failed yield only makes this look again sooner.
    while (wakes_in_flight.load(.seq_cst) != 0) std.Thread.yield() catch {};
    if (fd >= 0) closePipeEnd(fd);
    running.await(io);
    marker = null;
}

/// Asks the marker to scan. Async-signal-safe: one atomic load and one
/// `write(2)`. Before `start` it does nothing; the close's own scan covers
/// that case.
pub fn wake() void {
    if (comptime !supported) return;
    _ = wakes_in_flight.fetchAdd(1, .seq_cst);
    defer _ = wakes_in_flight.fetchSub(1, .seq_cst);
    const fd = wake_write.load(.seq_cst);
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
    if (builtin.is_test) _ = markers_running.fetchAdd(1, .seq_cst);
    defer if (builtin.is_test) {
        _ = markers_running.fetchSub(1, .seq_cst);
    };
    defer closePipeEnd(wake_read);
    var buffer: [64]u8 = undefined;
    while (!stop_asked.load(.seq_cst)) {
        const read = std.c.read(wake_read, &buffer, buffer.len);
        if (read < 0 and std.posix.errno(read) == .INTR) continue;
        // Only a stop closes the write end.
        if (read <= 0) return;
        while (!stop_asked.load(.seq_cst)) {
            _ = scans_started.fetchAdd(1, .seq_cst);
            const left = scan();
            missing.store(left, .seq_cst);
            _ = scans_done.fetchAdd(1, .seq_cst);
            if (left == 0) break;
            waitRetry(wake_read);
        }
    }
}

/// Waits `retry_ms` before the marker tries a mark again, or less: a new
/// wake, or the stop's closed write end, ends it at once. The wake's byte
/// stays for the marker's next read, which only scans once more.
fn waitRetry(wake_read: std.posix.fd_t) void {
    var fds = [_]std.posix.pollfd{.{ .fd = wake_read, .events = std.posix.POLL.IN, .revents = 0 }};
    // A failed poll only makes the next try come sooner.
    _ = std.posix.poll(&fds, @intCast(retry_ms)) catch {};
}

fn sleepMs(ms: u64) void {
    // A failed sleep only makes the next look come sooner; every wait here
    // ends on its own condition or its deadline (RULES R3.1).
    io_mod.getIo().sleep(.fromNanoseconds(ms * std.time.ns_per_ms), .awake) catch {};
}

/// Test-only: stops the marker and awaits it, as the last watching
/// session's end does, so the next `start` begins again. It also drops the
/// holds of sessions that a failed test left open, so a later test's last
/// session end still stops the marker and the test runner's end does not
/// wait for it. Call it after the test's own sessions ended.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    stopLocked(io);
    holders = 0;
}

/// Test-only: the marker tasks running now.
var markers_running: std.atomic.Value(u32) = .init(0);
/// Test-only: the running marker's wake pipe ends that are open, counted at
/// `start` and at each close, so a test needs no descriptor number.
var pipe_ends_open: std.atomic.Value(u32) = .init(0);

/// Test-only: the scans the marker finished.
pub fn scansDoneForTest() u64 {
    if (comptime !builtin.is_test) @compileError("scansDoneForTest is test-only");
    return scans_done.load(.seq_cst);
}

/// Test-only: the marks the newest finished scan left missing.
pub fn missingForTest() usize {
    if (comptime !builtin.is_test) @compileError("missingForTest is test-only");
    return missing.load(.seq_cst);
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

test "a stop ends the marker and closes its pipe at once, even while a scan waits to retry" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    try std.testing.expectEqual(@as(u32, 2), pipe_ends_open.load(.seq_cst));
    const before = scans_started.load(.seq_cst);
    wake();
    // The scan finds a mark it cannot write and waits to retry, again and
    // again, until the stop.
    while (scans_started.load(.seq_cst) < before + 2) {
        // A failed yield only makes this look again sooner.
        std.Thread.yield() catch {};
    }
    resetForTest();
    // The stop awaited the task: it ended, and both ends of its pipe are
    // closed. Without the stop, the await would never return.
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), pipe_ends_open.load(.seq_cst));
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), wake_write.load(.seq_cst));
    // A wake after the stop does nothing.
    wake();
}

test "the end of the last session that watches a cancel stops the marker, and an earlier end does not" {
    resetForTest();
    defer resetForTest();
    hold();
    hold();
    TestScan.left.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    // A running marker's wake pipe is open from `start` on; its task may
    // not have begun yet.
    const write_end = wake_write.load(.seq_cst);
    release();
    try std.testing.expectEqual(write_end, wake_write.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 2), pipe_ends_open.load(.seq_cst));
    release();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), wake_write.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), pipe_ends_open.load(.seq_cst));
    // A session that watches a cancel later gets a marker again.
    hold();
    defer release();
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(wake_write.load(.seq_cst) >= 0);
}
