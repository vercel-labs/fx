//! Wakes the app's event loop when a worker queues an event, so the loop can
//! sleep while no worker has anything for it, as while a turn waits for the
//! person's answer.
//!
//! A worker calls `notify` after each event it queues. Only the first call
//! since the loop last called `clear` wakes the loop, so a burst of events
//! writes the wake pipe once. The loop calls `clear` before it reads any
//! worker's queue: an event queued after the clear wakes it again, and one
//! queued before is read by that pass. Clearing after the read would lose the
//! wake of an event queued between the read and the clear
//! (`tests/tla/loop_wake/LoopWake.tla` EveryEventDrawn, and its mutant
//! `loop-wake-mutant-clear-after-drain`).

const std = @import("std");

var wake_fn: std.atomic.Value(?*const fn () void) = .init(null);
var owed: std.atomic.Value(bool) = .init(false);

/// The loop's wake, which only writes its wake pipe, so a worker never calls
/// into the screen; null takes it away.
pub fn set(wake: ?*const fn () void) void {
    wake_fn.store(wake, .release);
}

/// A worker queued an event: wakes the loop unless a wake is already owed
/// since the loop last cleared. Safe from any thread, with any lock held.
pub fn notify() void {
    const wake = wake_fn.load(.acquire) orelse return;
    if (owed.swap(true, .acq_rel)) return;
    wake();
}

/// The loop is about to read the workers' queues: every event queued from now
/// on wakes it again.
pub fn clear() void {
    owed.store(false, .release);
}

var test_wakes: std.atomic.Value(u32) = .init(0);

fn countWake() void {
    _ = test_wakes.fetchAdd(1, .acq_rel);
}

test "the first event wakes the loop once, and the next wakes it again only after the loop clears" {
    set(countWake);
    defer set(null);
    test_wakes.store(0, .release);
    clear();
    notify();
    notify();
    notify();
    try std.testing.expectEqual(@as(u32, 1), test_wakes.load(.acquire));
    clear();
    notify();
    try std.testing.expectEqual(@as(u32, 2), test_wakes.load(.acquire));
}

test "with no loop to wake, an event wakes nothing and owes nothing" {
    set(null);
    test_wakes.store(0, .release);
    clear();
    notify();
    set(countWake);
    defer set(null);
    notify();
    try std.testing.expectEqual(@as(u32, 1), test_wakes.load(.acquire));
}
