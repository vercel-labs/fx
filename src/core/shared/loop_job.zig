//! One call that can wait on a child process, such as a browser opener or a
//! clipboard tool, run as an `std.Io` task so the input loop never waits for
//! it (`RULES.md` H3). The loop starts the call with `begin` and returns at
//! once, sees it end with `poll`, and takes it with `take`, whose wait on the
//! task returns at once because the task has set its done flag. One call runs
//! at a time. Its owner cancels and awaits a running task on shutdown, so no
//! task outlives fx (RULES D7). A build with no threads runs the call inside
//! `begin`; such a host starts no child.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const input_loop_guard = @import("input_loop_guard.zig");

const Allocator = std.mem.Allocator;

/// How often the exit's wait for a running call looks again.
const exit_poll_ms: u64 = 5;

/// A job for one `Work` at a time. `Work.run(*Work) void` makes the call and
/// keeps its result in the work, and `Work.deinit(*Work) void` frees what the
/// work owns. The task touches only its own `Work`, so the work must own
/// copies of what it reads, in an allocator any thread may use.
pub fn Job(comptime Work: type) type {
    return struct {
        const Self = @This();

        const Task = struct {
            alloc: Allocator,
            work: Work,
            /// Set by the task as its last step. The loop reads `work` only
            /// after it is set.
            done: std.atomic.Value(bool) = .init(false),
            future: ?std.Io.Future(void) = null,

            fn run(self: *Task) void {
                defer self.done.store(true, .release);
                self.work.run();
            }
        };

        /// The running or finished call, or null. Only the loop sets it.
        task: ?*Task = null,

        /// Starts `work` as a task and returns at once. On success the job
        /// owns `work`; on error it stays the caller's. Returns
        /// `error.JobBusy` while an earlier call runs or waits to be taken.
        /// `alloc` holds the job's own record, which the loop frees.
        pub fn begin(self: *Self, alloc: Allocator, work: Work) !void {
            if (self.task != null) return error.JobBusy;
            const task = try alloc.create(Task);
            task.* = .{ .alloc = alloc, .work = work };
            if (comptime builtin.single_threaded) {
                task.run();
            } else {
                task.future = io_mod.getIo().concurrent(Task.run, .{task}) catch |err| {
                    alloc.destroy(task);
                    return err;
                };
            }
            self.task = task;
        }

        /// Whether a call runs or waits to be taken.
        pub fn running(self: *const Self) bool {
            return self.task != null;
        }

        /// The finished call, or null while it runs or when none was begun.
        /// Valid until `take`.
        pub fn poll(self: *const Self) ?*const Work {
            const task = self.task orelse return null;
            if (!task.done.load(.acquire)) return null;
            return &task.work;
        }

        /// The finished call, which the caller then owns and frees with its
        /// `deinit`, or null while it runs or when none was begun.
        pub fn take(self: *Self) ?Work {
            const task = self.task orelse return null;
            if (!task.done.load(.acquire)) return null;
            if (task.future) |*future| {
                const finished_wait = input_loop_guard.beginFinishedWait(true);
                future.await(io_mod.getIo());
                finished_wait.end();
            }
            const work = task.work;
            self.task = null;
            task.alloc.destroy(task);
            return work;
        }

        /// The process's exit: waits for a running call until `deadline_ms`
        /// on the awake clock, and frees it once it ends. A call that has not
        /// ended by then, such as an opener that never exits, is left: the
        /// exit stops its child with every other (`process_group.stopEvery`).
        pub fn leaveForExit(self: *Self, deadline_ms: i64) void {
            const task = self.task orelse return;
            while (!task.done.load(.acquire)) {
                if (io_mod.awakeMilliTimestamp() >= deadline_ms) return;
                io_mod.sleep(exit_poll_ms * std.time.ns_per_ms);
            }
            var work = self.take().?;
            work.deinit();
        }

        /// Shutdown of an owner that the process outlives: cancels a running
        /// call's task, awaits it, and frees the call. The cancel ends the
        /// wait for the child's output, but the child then gets SIGTERM and
        /// is reaped with no deadline (`std.process.Child.kill`), so a child
        /// that ignores SIGTERM holds this. The process's exit calls
        /// `leaveForExit` instead.
        pub fn deinit(self: *Self) void {
            const task = self.task orelse return;
            if (task.future) |*future| future.cancel(io_mod.getIo());
            self.task = null;
            task.work.deinit();
            task.alloc.destroy(task);
        }
    };
}

// --- tests ---

const testing = std.testing;

/// A call that waits until the test releases it, then keeps `input * 2`.
const HeldCall = struct {
    gate: *Gate,
    input: u32,
    result: u32 = 0,
    freed: *u32,

    const Gate = struct {
        entered: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
    };

    pub fn run(self: *HeldCall) void {
        const io = io_mod.getIo();
        self.gate.entered.set(io);
        self.gate.release.waitUncancelable(io);
        self.result = self.input * 2;
    }

    pub fn deinit(self: *HeldCall) void {
        self.freed.* += 1;
    }
};

test "a loop job runs its call off the calling thread and hands it over once it ends" {
    const io = io_mod.getIo();
    var gate: HeldCall.Gate = .{};
    var freed: u32 = 0;
    var job: Job(HeldCall) = .{};
    defer job.deinit();
    // The call's wait ignores the deinit's cancel, so the release comes
    // before it when a check fails first.
    defer gate.release.set(io);

    try job.begin(testing.allocator, .{ .gate = &gate, .input = 21, .freed = &freed });
    gate.entered.waitUncancelable(io);
    // The call waits for the test, and `begin` already returned.
    try testing.expect(job.running());
    try testing.expectEqual(@as(?*const HeldCall, null), job.poll());
    try testing.expectEqual(@as(?HeldCall, null), job.take());
    try testing.expectError(error.JobBusy, job.begin(testing.allocator, .{ .gate = &gate, .input = 1, .freed = &freed }));

    gate.release.set(io);
    while (job.poll() == null) std.atomic.spinLoopHint();
    try testing.expectEqual(@as(u32, 42), job.poll().?.result);
    var taken = job.take().?;
    try testing.expect(!job.running());
    try testing.expectEqual(@as(u32, 42), taken.result);
    taken.deinit();
    try testing.expectEqual(@as(u32, 1), freed);
}

test "a loop job's take does not count as an input loop wait" {
    const io = io_mod.getIo();
    var gate: HeldCall.Gate = .{};
    var freed: u32 = 0;
    var job: Job(HeldCall) = .{};
    defer job.deinit();

    input_loop_guard.enter();
    defer input_loop_guard.leave();
    const reports = input_loop_guard.reportCountForTest();
    try job.begin(testing.allocator, .{ .gate = &gate, .input = 2, .freed = &freed });
    gate.release.set(io);
    while (job.poll() == null) std.atomic.spinLoopHint();
    var taken = job.take().?;
    taken.deinit();
    try testing.expectEqual(reports, input_loop_guard.reportCountForTest());
}

test "a loop job frees a call left at shutdown and one that ends before the exit's deadline" {
    const io = io_mod.getIo();
    var freed: u32 = 0;

    var finished_gate: HeldCall.Gate = .{};
    var finished: Job(HeldCall) = .{};
    try finished.begin(testing.allocator, .{ .gate = &finished_gate, .input = 3, .freed = &freed });
    // Frees the call when the exit did not; it is released, so this ends.
    defer finished.deinit();
    finished_gate.release.set(io);
    finished.leaveForExit(io_mod.awakeMilliTimestamp() + 10_000);
    try testing.expect(!finished.running());
    try testing.expectEqual(@as(u32, 1), freed);

    // A call that has not ended at the deadline is left for `deinit`.
    var held_gate: HeldCall.Gate = .{};
    var held: Job(HeldCall) = .{};
    try held.begin(testing.allocator, .{ .gate = &held_gate, .input = 4, .freed = &freed });
    // Frees the call when a check fails first; its deinit awaits the task,
    // so the release comes before it.
    defer held.deinit();
    defer held_gate.release.set(io);
    held_gate.entered.waitUncancelable(io);
    held.leaveForExit(io_mod.awakeMilliTimestamp());
    try testing.expect(held.running());
    held_gate.release.set(io);
    held.deinit();
    try testing.expect(!held.running());
    try testing.expectEqual(@as(u32, 2), freed);
}
