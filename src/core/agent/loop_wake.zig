//! Wakes the app's event loop when a worker queues an event while the loop
//! sleeps longer than its active rate, as while a turn waits for the person's
//! answer.
//!
//! Before such a sleep the loop `arm`s the wake and then reads the workers'
//! queues once more: an event queued before the arm is found by that read.
//! The worker's event queue calls `notify` after each event it adds, and a
//! permission request, which queues no event, calls it after it sets the
//! mark that read takes. The first call after an arm takes the arm and
//! writes one wake byte. A loop
//! that runs at its active rate never arms, so a running turn writes at most
//! the one byte of an arm left from its last long sleep, which a key or the
//! timeout ended (`tests/tla/loop_wake/LoopWake.tla` EveryEventDrawn,
//! OneWakePerArm).

const builtin = @import("builtin");
const std = @import("std");

const WakeFn = *const fn () void;

var wake_fn: std.atomic.Value(?WakeFn) = .init(null);
var armed: std.atomic.Value(bool) = .init(false);

/// The loop is about to sleep longer than its active rate: the first event a
/// worker queues from now on calls `wake`, which only writes the loop's wake
/// pipe, so a worker never calls into the screen. The loop must read the
/// queues again after this call.
pub fn arm(wake: WakeFn) void {
    wake_fn.store(wake, .release);
    armed.store(true, .seq_cst);
}

/// No event wakes the loop until it arms again.
pub fn disarm() void {
    armed.store(false, .seq_cst);
}

/// A worker queued an event: the first call after an arm wakes the loop.
/// Safe from any thread, with any lock held.
pub fn notify() void {
    if (!armed.load(.seq_cst)) return;
    if (!armed.swap(false, .seq_cst)) return;
    const wake = wake_fn.load(.acquire) orelse return;
    wake();
}

/// Test-only: the wake an event would call now, or null while the loop is not armed.
pub fn armedWake() ?WakeFn {
    if (comptime !builtin.is_test) @compileError("armedWake is test-only");
    if (!armed.load(.seq_cst)) return null;
    return wake_fn.load(.acquire);
}

var test_wakes: std.atomic.Value(u32) = .init(0);

fn countWake() void {
    _ = test_wakes.fetchAdd(1, .acq_rel);
}

test "an event wakes an armed loop once per arm, and a loop that is not armed never" {
    defer disarm();
    test_wakes.store(0, .release);
    disarm();
    notify();
    try std.testing.expectEqual(@as(u32, 0), test_wakes.load(.acquire));
    arm(countWake);
    notify();
    notify();
    notify();
    try std.testing.expectEqual(@as(u32, 1), test_wakes.load(.acquire));
    arm(countWake);
    notify();
    try std.testing.expectEqual(@as(u32, 2), test_wakes.load(.acquire));
}

test "the armed wake is the one the loop armed with, and none once an event took it" {
    defer disarm();
    arm(countWake);
    try std.testing.expectEqual(@as(?WakeFn, countWake), armedWake());
    notify();
    try std.testing.expectEqual(@as(?WakeFn, null), armedWake());
}
