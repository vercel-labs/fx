//! A wait on a condition until a state holds, whose limit counts from the
//! call. A condition is broadcast for every change its owner makes, so a wait
//! for one state also wakes for changes that leave that state as it was. A
//! duration passed to each of those waits starts again at each wake, and a
//! wait that unrelated changes keep waking never runs out. `waitUntil` turns
//! the limit into a deadline once, before its first wait.

const std = @import("std");
const builtin = @import("builtin");
const input_loop_guard = @import("input_loop_guard.zig");

/// Test builds only: called with the condition, under its mutex, just before
/// each wait, so a test's waker can broadcast while the wait waits. A test
/// that sets it puts back null before it returns.
pub var test_before_wait: if (builtin.is_test) std.atomic.Value(?*const fn (*std.Io.Condition) void) else void = if (builtin.is_test) .init(null) else {};

/// Waits on `condition`, with `mutex` held, until `ready.done()` is true or
/// `limit` passes. Returns true when the state holds at the call or after a
/// wake, and false once the limit passes. `ready` is a value with a `done`
/// method that reads the state under `mutex`. The limit counts from this
/// call, not from each wake. At the limit it does not look again: every
/// change of the state comes with a broadcast, so a change without one is a
/// bug of the condition's owner, and a test then shows it. `error.Canceled`
/// when the task that waits is cancelled.
pub fn waitUntil(io: std.Io, condition: *std.Io.Condition, mutex: *std.Io.Mutex, limit: std.Io.Timeout, ready: anytype) std.Io.Cancelable!bool {
    const deadline = limit.toDeadline(io);
    // A wait that has to wait waits on another thread's change.
    if (!ready.done()) input_loop_guard.noteBlockingWork("condition_wait");
    while (!ready.done()) {
        if (comptime builtin.is_test) if (test_before_wait.load(.acquire)) |hook| hook(condition);
        condition.waitTimeout(io, mutex, deadline) catch |err| switch (err) {
            error.Timeout => return false,
            error.Canceled => |e| return e,
        };
    }
    return true;
}

test "waitUntil returns at once when the state already holds" {
    const io = std.testing.io;
    var condition: std.Io.Condition = .init;
    var mutex: std.Io.Mutex = .init;
    const set = true;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try std.testing.expect(try waitUntil(io, &condition, &mutex, .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }, Flag{ .value = &set }));
}

/// Test builds only: sets `waiting` each time a wait on `condition` is about
/// to wait (`watch`), so a test can act once the wait waits. Started, it also
/// broadcasts the condition each time, and counts the wakes, until stopped
/// or until `give_up_after` has passed. A wait whose limit counted from each
/// wake would outlast these wakes, so it would end only once the waker gave
/// up (`gave_up`). The waker stops on time, not after a number of wakes,
/// because a faster runner wakes the wait more often within the same limit.
pub const TestWaker = if (builtin.is_test) struct {
    /// Far past every limit a test gives the wait it wakes.
    pub const give_up_after: std.Io.Clock.Duration = .{ .raw = .fromSeconds(10), .clock = .awake };

    condition: *std.Io.Condition,
    mutex: *std.Io.Mutex,
    waiting: std.Io.Event = .unset,
    stop: std.atomic.Value(bool) = .init(false),
    wakes: std.atomic.Value(usize) = .init(0),
    /// Set when `give_up_after` passed before the waker was stopped.
    gave_up: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    var watched: std.atomic.Value(?*TestWaker) = .init(null);

    fn beforeWait(condition: *std.Io.Condition) void {
        const self = watched.load(.acquire) orelse return;
        if (condition == self.condition) self.waiting.set(std.testing.io);
    }

    /// Sets `waiting` each time a wait on `condition` is about to wait. The
    /// caller calls `unwatch` once no thread can still wait on it.
    pub fn watch(self: *TestWaker) void {
        watched.store(self, .release);
        test_before_wait.store(beforeWait, .release);
    }

    pub fn unwatch(_: *TestWaker) void {
        test_before_wait.store(null, .release);
        watched.store(null, .release);
    }

    /// Watches, and starts the waker on its own thread. The caller calls
    /// `finish` before `self` goes away.
    pub fn start(self: *TestWaker) !void {
        return self.startWith(spawnRun);
    }

    /// `start`, with the thread started by `spawn`, so a test can make the
    /// start fail.
    fn startWith(self: *TestWaker, comptime spawn: fn (*TestWaker) std.Thread.SpawnError!std.Thread) !void {
        self.watch();
        errdefer self.unwatch();
        self.thread = try spawn(self);
    }

    fn spawnRun(self: *TestWaker) std.Thread.SpawnError!std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    pub fn finish(self: *TestWaker) void {
        self.stop.store(true, .seq_cst);
        self.waiting.set(std.testing.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.unwatch();
    }

    fn run(self: *TestWaker) void {
        const io = std.testing.io;
        const give_up_at: std.Io.Clock.Timestamp = .fromNow(io, give_up_after);
        while (!self.stop.load(.seq_cst)) {
            if (std.Io.Clock.Timestamp.now(io, give_up_after.clock).compare(.gte, give_up_at)) {
                self.gave_up.store(true, .seq_cst);
                return;
            }
            // The wait set this under the mutex just before it waits, and the
            // waker takes the mutex to broadcast, so the wait is waiting.
            self.waiting.waitTimeout(io, .{ .deadline = give_up_at }) catch |err| switch (err) {
                error.Timeout => {
                    self.gave_up.store(true, .seq_cst);
                    return;
                },
                error.Canceled => return,
            };
            self.waiting.reset();
            if (self.stop.load(.seq_cst)) return;
            self.mutex.lockUncancelable(io);
            self.condition.broadcast(io);
            self.mutex.unlock(io);
            _ = self.wakes.fetchAdd(1, .seq_cst);
        }
    }
} else void;

const test_limit: std.Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };

const Flag = struct {
    value: *const bool,
    pub fn done(self: Flag) bool {
        return self.value.*;
    }
};

test "waitUntil returns false once its limit passes and the state never held" {
    const io = std.testing.io;
    var condition: std.Io.Condition = .init;
    var mutex: std.Io.Mutex = .init;
    const set = false;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try std.testing.expect(!try waitUntil(io, &condition, &mutex, test_limit, Flag{ .value = &set }));
}

test "waitUntil returns true when the state holds after a wake" {
    const io = std.testing.io;
    var condition: std.Io.Condition = .init;
    var mutex: std.Io.Mutex = .init;
    var set = false;
    const Setter = struct {
        fn run(c: *std.Io.Condition, m: *std.Io.Mutex, value: *bool, waiting: *std.Io.Event) void {
            waiting.wait(std.testing.io) catch return;
            m.lockUncancelable(std.testing.io);
            value.* = true;
            c.broadcast(std.testing.io);
            m.unlock(std.testing.io);
        }
    };
    var seen: TestWaker = .{ .condition = &condition, .mutex = &mutex };
    seen.watch();
    defer seen.unwatch();
    const thread = try std.Thread.spawn(.{}, Setter.run, .{ &condition, &mutex, &set, &seen.waiting });
    defer thread.join();
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try std.testing.expect(try waitUntil(io, &condition, &mutex, .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } }, Flag{ .value = &set }));
}

test "waitUntil counts its limit from the call, not from each wake" {
    const io = std.testing.io;
    var condition: std.Io.Condition = .init;
    var mutex: std.Io.Mutex = .init;
    const set = false;
    var waker: TestWaker = .{ .condition = &condition, .mutex = &mutex };
    try waker.start();
    defer waker.finish();
    {
        mutex.lockUncancelable(io);
        defer mutex.unlock(io);
        try std.testing.expect(!try waitUntil(io, &condition, &mutex, .{ .duration = .{ .raw = .fromMilliseconds(200), .clock = .awake } }, Flag{ .value = &set }));
    }
    // The waker was still waking the wait when its limit ran out.
    try std.testing.expect(waker.wakes.load(.seq_cst) > 0);
    try std.testing.expect(!waker.gave_up.load(.seq_cst));
}

test "a waker whose thread does not start leaves no wait watched" {
    const io = std.testing.io;
    var condition: std.Io.Condition = .init;
    var mutex: std.Io.Mutex = .init;
    var waker: TestWaker = .{ .condition = &condition, .mutex = &mutex };
    const Refuse = struct {
        fn spawn(_: *TestWaker) std.Thread.SpawnError!std.Thread {
            return error.SystemResources;
        }
    };
    try std.testing.expectError(error.SystemResources, waker.startWith(Refuse.spawn));
    try std.testing.expect(test_before_wait.load(.acquire) == null);
    try std.testing.expect(TestWaker.watched.load(.acquire) == null);
    try std.testing.expect(waker.thread == null);
    // A later wait runs with no waker watching it.
    const set = false;
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    try std.testing.expect(!try waitUntil(io, &condition, &mutex, test_limit, Flag{ .value = &set }));
}
