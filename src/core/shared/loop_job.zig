//! One call that can wait on a child process, such as a browser opener or a
//! clipboard tool, run as an `std.Io` task so the input loop never waits for
//! it (`RULES.md` R2.1). The loop starts the call with `begin` and returns at
//! once, sees it end with `poll`, and takes it with `take`, whose wait on the
//! task returns at once because the task has set its done flag. One call runs
//! at a time. Its owner cancels and awaits a running task on shutdown, so no
//! task outlives fx (R3.9). A build with no threads runs the call inside
//! `begin`; such a host starts no child.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("io.zig");
const input_loop_guard = @import("input_loop_guard.zig");

const Allocator = std.mem.Allocator;

/// How often the exit's wait for a running call looks again.
const exit_poll_ms: u64 = 5;

const has_wake_fd = builtin.target.os.tag != .windows and builtin.target.os.tag != .wasi;
pub const WakeFd = if (has_wake_fd) ?std.posix.fd_t else void;
pub const no_wake_fd: WakeFd = if (has_wake_fd) null else {};

/// Options for starting a job with `beginBackground`.
pub const Options = struct {
    cancel_on_exit: bool = false,
    /// Optional non-blocking pipe write end signaled after `done.store(true, .release)`
    /// (copied to a local variable before the store).
    wake_fd: WakeFd = no_wake_fd,
};

fn signalWakeFd(wake_fd: WakeFd) void {
    if (comptime !has_wake_fd) return;
    const fd = wake_fd orelse return;
    if (fd < 0) return;
    const byte = [_]u8{1};
    while (true) {
        const rc = std.c.write(fd, &byte, 1);
        if (rc >= 0) return;
        switch (std.posix.errno(rc)) {
            .INTR => continue,
            // A full non-blocking pipe (EAGAIN) already holds a wake; ignore other errors.
            else => return,
        }
    }
}

/// A job for one `Work` at a time. `Work.run` accepts either `(*Work) void` or
/// `(*Work, *const std.atomic.Value(bool)) void` to observe cooperative
/// cancellation, makes the call, and keeps its result in the work;
/// `Work.deinit(*Work) void` frees what the work owns. The task touches only
/// its own `Work`, so the work must own copies of what it reads, in an
/// allocator any thread may use.
pub fn Job(comptime Work: type) type {
    const run_params = @typeInfo(@TypeOf(Work.run)).@"fn".param_types;
    const accepts_cancel = switch (run_params.len) {
        1 => false,
        2 => blk: {
            if (run_params[1] != *const std.atomic.Value(bool)) {
                @compileError("Work.run second parameter must be *const std.atomic.Value(bool)");
            }
            break :blk true;
        },
        else => @compileError("Work.run must take (*Work) or (*Work, *const std.atomic.Value(bool))"),
    };

    return struct {
        const Self = @This();

        const Task = struct {
            alloc: Allocator,
            work: Work,
            cancel_on_exit: bool,
            wake_fd: WakeFd,
            /// Cooperative cancel flag set by `requestCancel`, `leaveForExit`
            /// (when `cancel_on_exit` is set), or `deinit`.
            cancel: std.atomic.Value(bool) = .init(false),
            /// Set by the task as its last step before signaling `wake_fd`. The
            /// loop reads `work` only after it is set.
            done: std.atomic.Value(bool) = .init(false),
            future: ?std.Io.Future(void) = null,

            fn run(self: *Task) void {
                // Copy before storing `done` so `self` is never touched after
                // the caller can observe completion, and write after storing
                // `done` so a waiter can never miss the wake.
                const wake_fd = self.wake_fd;
                defer {
                    self.done.store(true, .release);
                    signalWakeFd(wake_fd);
                }
                if (comptime accepts_cancel) {
                    self.work.run(&self.cancel);
                } else {
                    self.work.run();
                }
            }
        };

        /// The running or finished call, or null. Only the loop sets it.
        task: ?*Task = null,

        /// Starts `work` as a task and returns at once. On success the job
        /// owns `work`; on error it stays the caller's. Returns
        /// `error.JobBusy` while an earlier call runs or waits to be taken.
        /// `alloc` holds the job's own record, which the loop frees.
        pub fn begin(self: *Self, alloc: Allocator, work: Work) !void {
            return self.beginWithOptions(alloc, work, .{});
        }

        /// Starts `work` as a task with `opts`. Runs inline on single-threaded
        /// builds; use `beginBackground` when an off-thread task is required.
        fn beginWithOptions(self: *Self, alloc: Allocator, work: Work, opts: Options) !void {
            if (self.task != null) return error.JobBusy;
            const task = try alloc.create(Task);
            task.* = .{
                .alloc = alloc,
                .work = work,
                .cancel_on_exit = opts.cancel_on_exit,
                .wake_fd = opts.wake_fd,
            };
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

        /// Like `beginWithOptions`, returning `error.ThreadsUnsupported` when
        /// `builtin.single_threaded` is true instead of running inline.
        pub fn beginBackground(self: *Self, alloc: Allocator, work: Work, opts: Options) !void {
            if (comptime builtin.single_threaded) return error.ThreadsUnsupported;
            return self.beginWithOptions(alloc, work, opts);
        }

        /// Whether a call runs or waits to be taken.
        pub fn running(self: *const Self) bool {
            return self.task != null;
        }

        /// Whether a call is active and has not yet finished.
        pub fn cancelable(self: *const Self) bool {
            const task = self.task orelse return false;
            return !task.done.load(.acquire);
        }

        /// Requests cancellation of an active, unfinished call. Returns false
        /// when no call is active, the call has finished, or cancellation was
        /// already requested; returns true once for the first request.
        pub fn requestCancel(self: *Self) bool {
            const task = self.task orelse return false;
            if (task.done.load(.acquire)) return false;
            return !task.cancel.swap(true, .seq_cst);
        }

        /// Whether cancellation was requested for the current call.
        pub fn wasCancelled(self: *const Self) bool {
            const task = self.task orelse return false;
            return task.cancel.load(.acquire);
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
            if (task.cancel_on_exit) _ = task.cancel.swap(true, .seq_cst);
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
            _ = task.cancel.swap(true, .seq_cst);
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

const exit_test_timeout_ms: i64 = 10_000;
const wake_test_timeout_ms: i32 = 5_000;
const wake_test_iterations: usize = 32;

const CancelableCall = struct {
    gate: *HeldCall.Gate,
    saw_cancel: *std.atomic.Value(bool),
    freed: *u32,
    wait_for_cancel: bool = false,

    pub fn run(self: *CancelableCall, cancel: *const std.atomic.Value(bool)) void {
        const io = io_mod.getIo();
        self.gate.entered.set(io);
        if (self.wait_for_cancel) {
            while (!cancel.load(.acquire)) {
                // A failed yield only makes this wait look again sooner.
                std.Thread.yield() catch {};
            }
        } else {
            self.gate.release.waitUncancelable(io);
        }
        self.saw_cancel.store(cancel.load(.acquire), .release);
    }

    pub fn deinit(self: *CancelableCall) void {
        self.freed.* += 1;
    }
};

test "a loop job's cancelable and requestCancel require not done and return true once" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const io = io_mod.getIo();
    var freed: u32 = 0;

    var job: Job(CancelableCall) = .{};
    defer job.deinit();
    try testing.expect(!job.cancelable());
    try testing.expect(!job.requestCancel());
    try testing.expect(!job.wasCancelled());

    var gate: HeldCall.Gate = .{};
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    defer gate.release.set(io);
    try job.beginWithOptions(testing.allocator, .{
        .gate = &gate,
        .saw_cancel = &saw_cancel,
        .freed = &freed,
    }, .{});
    gate.entered.waitUncancelable(io);
    try testing.expect(job.cancelable());
    try testing.expect(!job.wasCancelled());
    try testing.expect(job.requestCancel());
    try testing.expect(job.wasCancelled());
    try testing.expect(job.cancelable());
    try testing.expect(!job.requestCancel());

    gate.release.set(io);
    while (job.poll() == null) std.atomic.spinLoopHint();
    try testing.expect(!job.cancelable());
    try testing.expect(!job.requestCancel());
    try testing.expect(job.wasCancelled());
    try testing.expect(saw_cancel.load(.acquire));
    var taken = job.take().?;
    taken.deinit();
    try testing.expect(!job.cancelable());
    try testing.expect(!job.wasCancelled());

    // A call that finishes before any cancel request is neither cancelable nor cancelled.
    var gate2: HeldCall.Gate = .{};
    var saw_cancel2: std.atomic.Value(bool) = .init(false);
    defer gate2.release.set(io);
    try job.beginWithOptions(testing.allocator, .{
        .gate = &gate2,
        .saw_cancel = &saw_cancel2,
        .freed = &freed,
    }, .{});
    gate2.release.set(io);
    while (job.poll() == null) std.atomic.spinLoopHint();
    try testing.expect(!job.cancelable());
    try testing.expect(!job.requestCancel());
    try testing.expect(!job.wasCancelled());
    try testing.expect(!saw_cancel2.load(.acquire));
    var taken2 = job.take().?;
    taken2.deinit();
    try testing.expectEqual(@as(u32, 2), freed);
}

test "a loop job's leaveForExit respects cancel_on_exit true and false" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const io = io_mod.getIo();
    var freed: u32 = 0;

    // cancel_on_exit = true signals cancel before waiting so the task exits promptly.
    var cancel_gate: HeldCall.Gate = .{};
    var saw_cancel_true: std.atomic.Value(bool) = .init(false);
    var cancel_job: Job(CancelableCall) = .{};
    defer cancel_job.deinit();
    try cancel_job.beginBackground(testing.allocator, .{
        .gate = &cancel_gate,
        .saw_cancel = &saw_cancel_true,
        .freed = &freed,
        .wait_for_cancel = true,
    }, .{ .cancel_on_exit = true });
    cancel_gate.entered.waitUncancelable(io);
    cancel_job.leaveForExit(io_mod.awakeMilliTimestamp() + exit_test_timeout_ms);
    try testing.expect(!cancel_job.running());
    try testing.expect(saw_cancel_true.load(.acquire));
    try testing.expectEqual(@as(u32, 1), freed);

    // cancel_on_exit = false does not set cancel when leaveForExit waits or times out.
    var keep_gate: HeldCall.Gate = .{};
    var saw_cancel_false: std.atomic.Value(bool) = .init(false);
    var keep_job: Job(CancelableCall) = .{};
    defer keep_job.deinit();
    defer keep_gate.release.set(io);
    try keep_job.beginBackground(testing.allocator, .{
        .gate = &keep_gate,
        .saw_cancel = &saw_cancel_false,
        .freed = &freed,
    }, .{ .cancel_on_exit = false });
    keep_gate.entered.waitUncancelable(io);
    keep_job.leaveForExit(io_mod.awakeMilliTimestamp());
    try testing.expect(keep_job.running());
    try testing.expect(!keep_job.wasCancelled());
    keep_gate.release.set(io);
    while (keep_job.poll() == null) std.atomic.spinLoopHint();
    try testing.expect(!keep_job.wasCancelled());
    try testing.expect(!saw_cancel_false.load(.acquire));
    var taken = keep_job.take().?;
    taken.deinit();
    try testing.expectEqual(@as(u32, 2), freed);
}

test "a loop job's leaveForExit timeout leaves running true until deinit" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const io = io_mod.getIo();
    var freed: u32 = 0;
    var gate: HeldCall.Gate = .{};
    var saw_cancel: std.atomic.Value(bool) = .init(false);
    var job: Job(CancelableCall) = .{};
    defer job.deinit();
    defer gate.release.set(io);

    try job.beginBackground(testing.allocator, .{
        .gate = &gate,
        .saw_cancel = &saw_cancel,
        .freed = &freed,
    }, .{ .cancel_on_exit = true });
    gate.entered.waitUncancelable(io);
    job.leaveForExit(io_mod.awakeMilliTimestamp());
    try testing.expect(job.running());
    try testing.expect(job.wasCancelled());
    try testing.expectEqual(@as(u32, 0), freed);

    gate.release.set(io);
    job.deinit();
    try testing.expect(!job.running());
    try testing.expectEqual(@as(u32, 1), freed);
}

test "a loop job's wake_fd becomes readable only after done is true" {
    if (comptime builtin.single_threaded or !has_wake_fd) return error.SkipZigTest;
    const io = io_mod.getIo();
    const fds = try std.Io.Threaded.pipe2(.{ .CLOEXEC = true, .NONBLOCK = true });
    defer _ = std.c.close(fds[0]);
    defer _ = std.c.close(fds[1]);

    var freed: u32 = 0;
    for (0..wake_test_iterations) |i| {
        var gate: HeldCall.Gate = .{};
        var job: Job(HeldCall) = .{};
        defer job.deinit();
        defer gate.release.set(io);

        try job.beginBackground(testing.allocator, .{
            .gate = &gate,
            .input = @intCast(i),
            .freed = &freed,
        }, .{ .wake_fd = fds[1] });
        gate.entered.waitUncancelable(io);

        var byte: [1]u8 = undefined;
        const before_rc = std.c.read(fds[0], &byte, 1);
        try testing.expectEqual(@as(isize, -1), before_rc);
        try testing.expectEqual(std.posix.E.AGAIN, std.posix.errno(before_rc));

        gate.release.set(io);
        var poll_fds = [_]std.posix.pollfd{.{ .fd = fds[0], .events = std.posix.POLL.IN, .revents = 0 }};
        try testing.expectEqual(@as(usize, 1), try std.posix.poll(&poll_fds, wake_test_timeout_ms));
        try testing.expectEqual(@as(isize, 1), std.c.read(fds[0], &byte, 1));
        try testing.expect(job.poll() != null);
        try testing.expect(!job.cancelable());
        var taken = job.take().?;
        taken.deinit();
    }
    try testing.expectEqual(@as(u32, wake_test_iterations), freed);
}
