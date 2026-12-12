//! The cancel marker: one `std.Io` task per process that writes the durable
//! mark of every turn the person cancelled, `turn_cancelling`, and syncs it
//! (D108).
//!
//! The thread that takes a cancel (the ACP reader, the terminal's input, or
//! `fx ask`'s signal handler) only sets the turn's cancel flag and calls
//! `wake`, so no input or render path waits on the disk (`RULES.md` R2.1).
//! The marker then runs the session adapter's scan, which writes each
//! missing mark. A close calls `waitMarked`, which waits for a scan that
//! started after its call to find no mark missing, up to one shared deadline
//! (`tests/tla/recovery/HeadlessClose.tla` CloseKeepsCancel).
//!
//! Both waits are a `Signal`, a count that each event raises: the marker's
//! moves with each wake and with the stop, and a close's with each finished
//! scan and with the stop. A wait ends once the count moves past what its
//! waiter saw, or at its time, so neither can spin on an event it already
//! took, and neither can miss the stop.
//!
//! The sessions that watch a cancel own it (`RULES.md` R3.9): it runs from
//! the first `start` while one of them is open, and the end of the last one
//! stops it and awaits it (`release`), so an embedded libfx host that
//! destroys its engine keeps no marker. The closer ends the process with the
//! task running, as it ends every other thread: a scan holds nothing across
//! that end.

const std = @import("std");
const input_loop_guard = @import("../shared/input_loop_guard.zig");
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
const retry_ms: i64 = 5;
const retry_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(retry_ms), .clock = .awake } };

/// A count that each event raises, for a wait that ends once it moves.
/// Raising it is one atomic add and one futex wake, which `std.Io.Threaded`
/// makes one system call that takes no lock on Linux and macOS, so a signal
/// handler may raise it.
const Signal = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn seen(signal: *const Signal) u32 {
        return signal.count.load(.seq_cst);
    }

    fn raise(signal: *Signal) void {
        _ = signal.count.fetchAdd(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &signal.count.raw, std.math.maxInt(u32));
    }

    /// Returns once the count is no longer `last`, or once `timeout` passed.
    /// It can return early, so the caller looks at its condition again.
    fn wait(signal: *Signal, last: u32, timeout: std.Io.Timeout) void {
        io_mod.getIo().futexWaitTimeout(u32, &signal.count.raw, last, timeout) catch |err| switch (err) {
            // Nothing cancels these waits, and the caller looks again either way.
            error.Canceled => {},
        };
    }
};

/// Raised by each wake and by the stop: the marker's wait.
var wakes: Signal = .{};
/// Raised by each finished scan and by each stop: a close's wait.
var scanned: Signal = .{};
/// Set by a stop: the task ends at its next look.
var stop_asked: std.atomic.Value(bool) = .init(false);
/// Whether a marker runs, and the stops so far, for `waitMarked`, which
/// takes no lock. The count shows a close a stop even when another marker
/// started after it.
var running: std.atomic.Value(bool) = .init(false);
var stops: std.atomic.Value(u32) = .init(0);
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
    stop_asked.store(false, .seq_cst);
    // The task scans for each wake after this count, even one that comes
    // before it begins.
    marker = io.concurrent(markerMain, .{ scan, wakes.seen() }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={s}", .{@errorName(err)});
        return false;
    };
    running.store(true, .seq_cst);
    return true;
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

/// Under `start_mutex`: ends the marker's task and awaits it, then tells a
/// close that waits for its scans.
fn stopLocked(io: std.Io) void {
    var task = marker orelse return;
    running.store(false, .seq_cst);
    stop_asked.store(true, .seq_cst);
    wakes.raise();
    const known = input_loop_guard.beginKnownWait(.session_close_cancel_marker, &.{.task_await});
    task.await(io);
    known.end();
    marker = null;
    _ = stops.fetchAdd(1, .seq_cst);
    scanned.raise();
}

/// Asks the marker to scan. Async-signal-safe: it only raises `wakes`.
/// Before `start` no task waits for it; the close's own scan covers that
/// case.
pub fn wake() void {
    if (comptime !supported) return;
    wakes.raise();
}

/// For a close: wakes the marker and waits until a scan that began after
/// this call leaves no mark missing, or until `deadline_ms` on the awake
/// clock. Without a marker, or once the marker stops, `scan` runs on the
/// calling thread. Returns whether every cancelled turn has its mark.
pub fn waitMarked(scan: Scan, deadline_ms: i64) bool {
    if (comptime !supported) return scan() == 0;
    const stops_seen = stops.load(.seq_cst);
    if (!running.load(.seq_cst)) return scan() == 0;
    const wanted = scans_started.load(.seq_cst) + 1;
    wake();
    while (true) {
        const last = scanned.seen();
        if (stops.load(.seq_cst) != stops_seen) return scan() == 0;
        // The marker tries a missing mark again on its own, each retry time.
        if (scans_done.load(.seq_cst) >= wanted and missing.load(.seq_cst) == 0) return true;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return false;
        scanned.wait(last, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

/// The marker's task. Each scan takes every wake before it, from
/// `taken_at_start` on, so a wake gets one scan.
fn markerMain(scan: Scan, taken_at_start: u32) void {
    if (builtin.is_test) _ = markers_running.fetchAdd(1, .seq_cst);
    defer if (builtin.is_test) {
        _ = markers_running.fetchSub(1, .seq_cst);
    };
    var taken = taken_at_start;
    var left: usize = 0;
    while (true) {
        const seen = wakes.seen();
        if (stop_asked.load(.seq_cst)) return;
        if (seen == taken) {
            if (left == 0) {
                wakes.wait(seen, .none);
                continue;
            }
            // A mark another thread's lock kept out is tried again after
            // `retry_ms`, or at once on a wake.
            wakes.wait(seen, retry_wait);
            if (stop_asked.load(.seq_cst)) return;
        }
        taken = wakes.seen();
        _ = scans_started.fetchAdd(1, .seq_cst);
        left = scan();
        missing.store(left, .seq_cst);
        _ = scans_done.fetchAdd(1, .seq_cst);
        scanned.raise();
    }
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

/// Test-only: whether a marker runs.
pub fn runningForTest() bool {
    if (comptime !builtin.is_test) @compileError("runningForTest is test-only");
    return running.load(.seq_cst);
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

test "a wake never waits, however many come, so a signal handler may call it" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(0, .seq_cst);
    try std.testing.expect(start(TestScan.scan));
    for (0..200_000) |_| wake();
    // The marker took them all, and still scans for a close.
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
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

test "a mark that stays missing is tried once each retry time, not in a spin, after wakes the marker took" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    // Two Ctrl+C presses while the mark cannot be written, then a close's
    // wait, which wakes the marker too, until its deadline.
    wake();
    wake();
    const scans_before = scans_done.load(.seq_cst);
    const began = io_mod.awakeMilliTimestamp();
    try std.testing.expect(!waitMarked(StuckScan.scan, began + 100));
    const elapsed = io_mod.awakeMilliTimestamp() - began;
    const scans = scans_done.load(.seq_cst) - scans_before;
    // One scan for each of the three wakes, one that began before the
    // count, and one each retry time.
    try std.testing.expect(scans <= @as(u64, @intCast(@divFloor(elapsed, retry_ms) + 5)));
}

/// The close's thread, whose own scans `CloseScan` counts.
const CloseScan = struct {
    var close_thread: std.atomic.Value(std.Thread.Id) = .init(0);
    var close_calls: std.atomic.Value(usize) = .init(0);

    fn scan() usize {
        if (std.Thread.getCurrentId() == close_thread.load(.seq_cst)) _ = close_calls.fetchAdd(1, .seq_cst);
        return 1;
    }

    /// Ends the last session that watches a cancel once a scan after
    /// `before` began: the close's wake got one, so its wait is on.
    fn releaseAfterScan(before: u64) void {
        // A failed yield only makes this look again sooner.
        while (scans_started.load(.seq_cst) <= before) std.Thread.yield() catch {};
        release();
    }
};

test "a close's wait for the marks ends at once when the marker stops, and scans on its own thread" {
    resetForTest();
    defer resetForTest();
    const io = io_mod.getIo();
    CloseScan.close_thread.store(std.Thread.getCurrentId(), .seq_cst);
    CloseScan.close_calls.store(0, .seq_cst);
    hold();
    try std.testing.expect(start(CloseScan.scan));
    var releaser = try io.concurrent(CloseScan.releaseAfterScan, .{scans_started.load(.seq_cst)});
    const began = io_mod.awakeMilliTimestamp();
    const marked = waitMarked(CloseScan.scan, began + 10_000);
    const elapsed = io_mod.awakeMilliTimestamp() - began;
    releaser.await(io);
    // The stop ended the wait long before its deadline, and the close
    // scanned once itself, since no marker scans for it any more.
    try std.testing.expect(elapsed < 5_000);
    try std.testing.expect(!marked);
    try std.testing.expectEqual(@as(usize, 1), CloseScan.close_calls.load(.seq_cst));
    try std.testing.expect(!running.load(.seq_cst));
}

test "a stop ends the marker at once, even while a scan waits to retry" {
    resetForTest();
    defer resetForTest();
    try std.testing.expect(start(StuckScan.scan));
    const before = scans_started.load(.seq_cst);
    wake();
    // The scan finds a mark it cannot write and waits to retry, again and
    // again, until the stop.
    while (scans_started.load(.seq_cst) < before + 2) {
        // A failed yield only makes this look again sooner.
        std.Thread.yield() catch {};
    }
    resetForTest();
    // The stop awaited the task: it ended. Without the stop, the await would
    // never return.
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expect(!running.load(.seq_cst));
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
    release();
    try std.testing.expect(running.load(.seq_cst));
    // A running marker still scans for a close.
    try std.testing.expect(waitMarked(TestScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    release();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expect(!running.load(.seq_cst));
    // A session that watches a cancel later gets a marker again.
    hold();
    defer release();
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(running.load(.seq_cst));
}
