//! The cancel marker: one `std.Io` task per process that writes the durable
//! mark of every turn the person cancelled, `turn_cancelling`, and syncs it
//! (D108).
//!
//! The thread that takes a cancel (the ACP reader, the terminal's input, or
//! `fx ask`'s signal handler) only sets the turn's cancel flag and calls
//! `wake`, so no input or render path waits on the disk (`RULES.md` H3).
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
//! The sessions that watch a cancel own it (`RULES.md` D7): it runs from
//! the first `start` while one of them is open, and the end of the last one
//! asks it to stop (`release`) and never waits for it, since that end runs on
//! the input loop for `/new`, a resume, or a switch (RULES H3). The marker is the
//! process's, shared by every host in it, such as the libfx engines of one
//! Node process. A host's end (`stopAndAwait`) stops and awaits it only once
//! no session in the process watches a cancel: while one does, the marker
//! runs on and marks for it. So the end of the last host awaits every marker
//! task, and an embedded libfx host that destroys its last engine keeps no
//! marker. A stopped task that an earlier host's end left ends at its next
//! look and frees itself on the process's `Io`, and that last end awaits it
//! too. A stopped
//! task can still finish a scan after the next session started its own
//! marker, but a session leaves the registry of open turns before its end
//! stops the marker, and a scan holds the registry's lock for its whole run,
//! so no scan, stopped or not, writes to a session that ended. The closer ends
//! the process with the tasks running, as it ends every other thread: a scan
//! holds nothing across that end.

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
const retry_ms: i64 = 5;
const retry_wait: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(retry_ms), .clock = .awake } };

/// A count that each event raises, for a wait that ends once it moves.
/// Raising it is one atomic add and one direct futex wake (`futex` on Linux,
/// `__ulock_wake` on Darwin), taking no lock and bypassing `io_mod.getIo()`,
/// so a signal handler may raise it.
const Signal = struct {
    count: std.atomic.Value(u32) = .init(0),

    fn seen(signal: *const Signal) u32 {
        return signal.count.load(.seq_cst);
    }

    fn raise(signal: *Signal) void {
        _ = signal.count.fetchAdd(1, .seq_cst);
        wakeAll(&signal.count.raw);
    }

    /// Wakes every waiter on `ptr` with the same OS futex primitive that
    /// `std.Io.Threaded.Thread.futexWait` sleeps on, avoiding `io_mod.getIo()`
    /// and its `fallbackIo()` path on Linux and Darwin.
    fn wakeAll(ptr: *const u32) void {
        if (comptime !supported) return;
        switch (comptime builtin.target.os.tag) {
            .linux => {
                _ = std.os.linux.futex_3arg(
                    ptr,
                    .{ .cmd = .WAKE, .private = true },
                    std.math.maxInt(i32),
                );
            },
            .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => {
                const c = std.c;
                const flags: c.UL = .{
                    .op = .COMPARE_AND_WAIT,
                    .NO_ERRNO = true,
                    .WAKE_ALL = true,
                };
                while (true) {
                    const status = c.__ulock_wake(flags, ptr, 0);
                    if (status >= 0) return;
                    if (status == -@as(c_int, @backingInt(c.E.INTR)) or
                        status == -@as(c_int, @backingInt(c.E.CANCELED))) continue;
                    return;
                }
            },
            else => if (comptime !builtin.target.cpu.arch.isWasm()) {
                io_mod.getIo().futexWake(u32, ptr, std.math.maxInt(u32));
            },
        }
    }

    /// Returns once the count is no longer `last`, or once `timeout` passed.
    /// It can return early, so the caller looks at its condition again.
    fn wait(signal: *Signal, last: u32, timeout: std.Io.Timeout) void {
        io_mod.getIo().futexWaitTimeout(u32, &signal.count.raw, last, timeout) catch |err| switch (err) {
            // Nothing cancels these waits, and the caller looks again either way.
            error.Canceled => {},
        };
    }

    /// Test-only: whether the count moved past `last` before `deadline_ms` on
    /// the awake clock.
    fn waitPast(signal: *Signal, last: u32, deadline_ms: i64) bool {
        while (signal.seen() == last) {
            const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) return false;
            signal.wait(last, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
        }
        return true;
    }
};

/// Raised by each wake and by the stop: the marker's wait.
var wakes: Signal = .{};
/// Raised by each finished scan and by each stop: a close's wait.
var scanned: Signal = .{};
/// Raised by each start and each stop. A task runs while it holds the
/// newest one, so a stopped task ends at its next look even when the next
/// session already started a marker.
var generation: std.atomic.Value(u32) = .init(0);
/// Whether a marker runs, and the stops so far, for `waitMarked`, which
/// takes no lock. The count shows a close a stop even when another marker
/// started after it.
var running: std.atomic.Value(bool) = .init(false);
var stops: std.atomic.Value(u32) = .init(0);
/// Scans begun.
var scans_started: std.atomic.Value(u64) = .init(0);
/// One past the start number of the newest-started scan that found no mark
/// missing. A close's wait is done once it passes the scan count at its call:
/// a scan that began after the call found every mark. A stopped task's scan
/// can end after a newer task's, so the order scans end in proves nothing.
var clean_through: std.atomic.Value(u64) = .init(0);

var start_mutex: std.Io.Mutex = .init;
/// Whether a task holds the newest generation, under `start_mutex`.
var marker_runs: bool = false;
/// Every marker task, the running one and those stopped but not yet awaited,
/// under `start_mutex`. A task frees its resources when it ends, so stops
/// that nothing awaits do not add up.
var tasks: std.Io.Group = .init;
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
    if (marker_runs) return true;
    const mine = generation.fetchAdd(1, .seq_cst) +% 1;
    // The task scans for each wake after this count, even one that comes
    // before it begins.
    tasks.concurrent(io, markerMain, .{ scan, wakes.seen(), mine }) catch |err| {
        debug_trace.logf("session", "event=cancel_marker_unavailable err={t}", .{err});
        return false;
    };
    marker_runs = true;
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
/// first, so no scan reaches it. The end of the last one asks the marker to
/// stop and returns at once; the host's end awaits it (`stopAndAwait`).
pub fn release() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    std.debug.assert(holders > 0);
    holders -= 1;
    if (holders == 0) stopLocked();
}

/// Under `start_mutex`: asks the running marker to stop, without waiting for
/// it, and tells a close that waits for its scans.
fn stopLocked() void {
    if (!marker_runs) return;
    marker_runs = false;
    running.store(false, .seq_cst);
    _ = generation.fetchAdd(1, .seq_cst);
    wakes.raise();
    _ = stops.fetchAdd(1, .seq_cst);
    scanned.raise();
}

/// For a host's end, once its own sessions ended. While a session of another
/// host in the process still watches a cancel, it returns at once and the
/// marker runs on for that session. Otherwise it stops the marker if one
/// still runs and awaits every marker task, each of which ends after the scan
/// it is in, if any. Never call it on the input loop.
pub fn stopAndAwait() void {
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    if (holders > 0) return;
    stopAndAwaitLocked(io);
}

/// Under `start_mutex`, which keeps a second await and a new task out of
/// `tasks` while this one waits.
fn stopAndAwaitLocked(io: std.Io) void {
    stopLocked();
    if (builtin.is_test) awaits_begun.raise();
    tasks.await(io) catch |err| switch (err) {
        // Every task has run once the await returns, canceled or not.
        error.Canceled => {},
    };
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
        if (clean_through.load(.seq_cst) >= wanted) return true;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return false;
        scanned.wait(last, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

/// The marker's task, which runs while generation `mine` is the newest. Each
/// scan takes every wake before it, from `taken_at_start` on, so a wake gets
/// one scan.
fn markerMain(scan: Scan, taken_at_start: u32, mine: u32) void {
    if (builtin.is_test) _ = markers_running.fetchAdd(1, .seq_cst);
    defer if (builtin.is_test) {
        _ = markers_running.fetchSub(1, .seq_cst);
    };
    var taken = taken_at_start;
    var left: usize = 0;
    while (true) {
        const seen = wakes.seen();
        if (generation.load(.seq_cst) != mine) return;
        if (seen == taken) {
            if (left == 0) {
                wakes.wait(seen, .none);
                continue;
            }
            // A mark another thread's lock kept out is tried again after
            // `retry_ms`, or at once on a wake.
            wakes.wait(seen, retry_wait);
            if (generation.load(.seq_cst) != mine) return;
        }
        taken = wakes.seen();
        const number = scans_started.fetchAdd(1, .seq_cst);
        left = scan();
        if (left == 0) _ = clean_through.fetchMax(number + 1, .seq_cst);
        if (builtin.is_test) _ = scans_done.fetchAdd(1, .seq_cst);
        scanned.raise();
    }
}

/// Test-only: stops the marker and awaits every marker task, as the host's
/// end does, so the next `start` begins again. It also drops the holds of
/// sessions that a failed test left open, so a later test's last session end
/// still stops the marker and the test runner's end does not wait for it.
/// Call it after the test's own sessions ended.
pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    if (comptime !supported) return;
    const io = io_mod.getIo();
    start_mutex.lockUncancelable(io);
    defer start_mutex.unlock(io);
    holders = 0;
    stopAndAwaitLocked(io);
}

/// Test-only: the marker tasks running now.
var markers_running: std.atomic.Value(u32) = .init(0);
/// Test-only: scans finished.
var scans_done: std.atomic.Value(u64) = .init(0);
/// Test-only: raised each time a host's end begins to await the marker tasks.
var awaits_begun: Signal = .{};

/// Test-only: the marker tasks running now, stopped or not.
pub fn markersRunningForTest() u32 {
    if (comptime !builtin.is_test) @compileError("markersRunningForTest is test-only");
    return markers_running.load(.seq_cst);
}

/// Test-only: leaves a stopped marker task that stays inside a scan until
/// `letGoOnceAwaitedForTest` lets it go, as the end of the last watching
/// session leaves one whose scan waits on the disk. Returns the awaits begun
/// so far, for `letGoOnceAwaitedForTest`.
pub fn leaveStoppedMarkerForTest() u32 {
    if (comptime !builtin.is_test) @compileError("leaveStoppedMarkerForTest is test-only");
    HeldScan.reset();
    HeldScan.hold_ms = held_cap_ms;
    hold();
    std.debug.assert(start(HeldScan.scan));
    wake();
    HeldScan.waitInside();
    release();
    return awaits_begun.seen();
}

/// Test-only: once a host's end began to await the marker tasks after
/// `awaits_seen`, lets the scan `leaveStoppedMarkerForTest` held go, and
/// returns true. Gives up after `held_cap_ms`, when no end awaits, lets the
/// scan go anyway, and returns false.
pub fn letGoOnceAwaitedForTest(awaits_seen: u32) bool {
    if (comptime !builtin.is_test) @compileError("letGoOnceAwaitedForTest is test-only");
    defer HeldScan.letGo();
    return awaits_begun.waitPast(awaits_seen, io_mod.awakeMilliTimestamp() + held_cap_ms);
}

/// Test-only: how long a held scan waits at most for its test to let it go,
/// so a test that fails does not hang.
const held_cap_ms: i64 = 10_000;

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
    try std.testing.expect(!running.load(.seq_cst));
    // The host's end awaits the stopped marker.
    stopAndAwait();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    // A session that watches a cancel later gets a marker again.
    hold();
    defer release();
    try std.testing.expect(start(TestScan.scan));
    try std.testing.expect(running.load(.seq_cst));
}

/// A scan whose first call the test holds inside until it lets it go, or until `hold_ms` passed, as a mark write
/// that waits on the disk.
const HeldScan = struct {
    /// 1 while the first call is inside.
    var inside: std.atomic.Value(u32) = .init(0);
    /// 1 once the test let the first call go.
    var gate: std.atomic.Value(u32) = .init(0);
    var calls: std.atomic.Value(u32) = .init(0);
    var hold_ms: i64 = 3_000;

    fn reset() void {
        inside.store(0, .seq_cst);
        gate.store(0, .seq_cst);
        calls.store(0, .seq_cst);
        hold_ms = 3_000;
    }

    fn scan() usize {
        if (calls.fetchAdd(1, .seq_cst) != 0) return 0;
        const io = io_mod.getIo();
        inside.store(1, .seq_cst);
        io.futexWake(u32, &inside.raw, std.math.maxInt(u32));
        const until = io_mod.awakeMilliTimestamp() + hold_ms;
        while (gate.load(.seq_cst) == 0) {
            const left_ms = until - io_mod.awakeMilliTimestamp();
            if (left_ms <= 0) break;
            io.futexWaitTimeout(u32, &gate.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks at the gate again either way.
                error.Canceled => {},
            };
        }
        inside.store(0, .seq_cst);
        return 0;
    }

    /// Returns once the first call is inside.
    fn waitInside() void {
        const io = io_mod.getIo();
        while (inside.load(.seq_cst) == 0) {
            io.futexWaitTimeout(u32, &inside.raw, 0, .{ .duration = .{ .raw = .fromMilliseconds(100), .clock = .awake } }) catch |err| switch (err) {
                // The loop looks again either way.
                error.Canceled => {},
            };
        }
    }

    fn letGo() void {
        gate.store(1, .seq_cst);
        io_mod.getIo().futexWake(u32, &gate.raw, std.math.maxInt(u32));
    }
};

/// Whether the marker tasks running fall to `count` before `deadline_ms` on the awake clock.
fn markersFallTo(count: u32, deadline_ms: i64) bool {
    while (markers_running.load(.seq_cst) > count) {
        if (io_mod.awakeMilliTimestamp() >= deadline_ms) return false;
        // A failed yield only makes this look again sooner.
        std.Thread.yield() catch {};
    }
    return true;
}

test "the end of the last session that watches a cancel returns at once while the marker's scan runs, and the host's end awaits the marker" {
    resetForTest();
    defer resetForTest();
    HeldScan.reset();
    hold();
    try std.testing.expect(start(HeldScan.scan));
    wake();
    HeldScan.waitInside();

    // The input loop closes the session for /new, a resume, or a switch.
    release();

    // The scan is still held: the close did not wait for it.
    try std.testing.expectEqual(@as(u32, 1), HeldScan.inside.load(.seq_cst));
    try std.testing.expect(!running.load(.seq_cst));
    HeldScan.letGo();
    // The host's end awaits every marker it stopped.
    resetForTest();
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
}

test "a marker that starts while a stopped one still scans answers the next close's wait, and the stopped one ends" {
    resetForTest();
    defer resetForTest();
    HeldScan.reset();
    hold();
    try std.testing.expect(start(HeldScan.scan));
    wake();
    HeldScan.waitInside();
    release();

    // The next session watches a cancel while the stopped marker's scan is still held.
    hold();
    defer release();
    try std.testing.expect(start(HeldScan.scan));
    try std.testing.expect(waitMarked(HeldScan.scan, io_mod.awakeMilliTimestamp() + 10_000));
    // A scan that began after the wait answered it, while the stopped marker's scan was still held.
    try std.testing.expectEqual(@as(u32, 1), HeldScan.inside.load(.seq_cst));

    HeldScan.letGo();
    // The stopped marker ends at its next look, though a marker started after its stop; the new one runs on.
    try std.testing.expect(markersFallTo(1, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expect(running.load(.seq_cst));
}

/// Whether the marker finishes a scan past `done_before` scans before `deadline_ms` on the awake clock.
fn markerScansPast(done_before: u64, deadline_ms: i64) bool {
    while (true) {
        const last = scanned.seen();
        if (scans_done.load(.seq_cst) > done_before) return true;
        const left_ms = deadline_ms - io_mod.awakeMilliTimestamp();
        if (left_ms <= 0) return false;
        scanned.wait(last, .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } });
    }
}

test "a host's end while another host's session watches a cancel keeps the marker running and marking, and the last host's end awaits it" {
    resetForTest();
    defer resetForTest();
    TestScan.left.store(0, .seq_cst);
    // A session of host A and one of host B, such as two libfx engines in one Node process, watch a cancel.
    hold();
    hold();
    try std.testing.expect(start(TestScan.scan));

    // Host A ends: its session first, then the host.
    release();
    stopAndAwait();
    try std.testing.expect(running.load(.seq_cst));
    // A cancel in B's session still gets a scan on the marker's own thread.
    const done_before = scans_done.load(.seq_cst);
    wake();
    try std.testing.expect(markerScansPast(done_before, io_mod.awakeMilliTimestamp() + 10_000));

    // Host B ends: its session, then the host, which stops the marker and awaits it.
    release();
    stopAndAwait();
    try std.testing.expect(!running.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
}

test "a stopped marker task that a host's end leaves while another host's session watches a cancel is awaited by the last host's end" {
    resetForTest();
    defer resetForTest();
    defer HeldScan.letGo();
    const io = io_mod.getIo();
    // The end of a session left a stopped task whose scan waits on the disk.
    const awaits_seen = leaveStoppedMarkerForTest();
    // Host B's session watches a cancel, with a marker of its own.
    hold();
    try std.testing.expect(start(HeldScan.scan));

    // Host A ends while B's session watches: it neither stops B's marker nor waits for the held scan.
    stopAndAwait();
    try std.testing.expect(running.load(.seq_cst));
    try std.testing.expectEqual(@as(u32, 1), HeldScan.inside.load(.seq_cst));
    // B's marker still scans for a cancel, while the stopped task's scan is held.
    const done_before = scans_done.load(.seq_cst);
    wake();
    try std.testing.expect(markerScansPast(done_before, io_mod.awakeMilliTimestamp() + 10_000));
    try std.testing.expectEqual(@as(u32, 1), HeldScan.inside.load(.seq_cst));

    // Host B ends. The held scan goes only once that end awaits, so the end awaited the task A's end left.
    var letter = try io.concurrent(letGoOnceAwaitedForTest, .{awaits_seen});
    release();
    stopAndAwait();
    try std.testing.expect(letter.await(io));
    try std.testing.expectEqual(@as(u32, 0), markers_running.load(.seq_cst));
    try std.testing.expect(!running.load(.seq_cst));
}
