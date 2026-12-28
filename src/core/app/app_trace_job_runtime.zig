//! `/trace` off the terminal's thread (`RULES.md` H3). The command takes a snapshot of what fx holds in memory on
//! that thread, with reads that never wait (`trace_report.snapshot`), and starts one job: an `std.Io` task that runs
//! `ps` and git, writes the trace file, and copies it to the clipboard. The footer says "Preparing trace…" while it runs,
//! and the tick shows the result when it ends. One job runs at a time. The App owns the job: it starts it, takes its
//! result, and cancels and awaits it on shutdown (RULES D7). The job owns copies of all it reads, so a session or screen
//! switch leaves it be, and its result shows on the screen then in view.

const std = @import("std");
const builtin = @import("builtin");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const close_latch = @import("../shared/close_latch.zig");
const testing_listener = @import("../shared/testing_listener.zig");
const host = @import("../hosts/host.zig");
const trace_report = @import("trace_report.zig");

/// The footer's working line while a job runs.
pub const status_text = "Preparing trace…";

/// How often the exit's wait for a cancelled job looks again.
const exit_poll_ms: u64 = 5;

/// What a job does off the terminal's thread, in order: finish the report, write it, and copy the file. `start` takes
/// it, so a test can pass steps that wait or fail.
pub const Steps = struct {
    context: ?*anyopaque = null,
    /// Reads the files and runs `ps` and git into the snapshot and returns the finished report, whose bytes the
    /// caller owns. Returns error.Canceled once `cancel` is set.
    finish_fn: *const fn (context: ?*anyopaque, alloc: std.mem.Allocator, taken: *const trace_report.Snapshot, cancel: *std.atomic.Value(bool)) anyerror!trace_report.BuiltTrace,
    /// Writes the report under a temporary name and returns it with the name it takes once published. The caller
    /// owns both paths.
    write_fn: *const fn (context: ?*anyopaque, alloc: std.mem.Allocator, report: []const u8) anyerror!trace_report.WrittenTrace,
    /// Gives the written report its final name in one rename, so a reader finds no file there or a whole one.
    publish_fn: *const fn (context: ?*anyopaque, written: *const trace_report.WrittenTrace) anyerror!void,
    /// Removes a written report that the job does not publish.
    discard_fn: *const fn (context: ?*anyopaque, written: *const trace_report.WrittenTrace) void,
    clipboard: host.Clipboard,
};

/// The steps of a `/trace` job: `trace_report.finish`, `trace_report.writeTrace` and its publish or discard, and
/// `clipboard`'s file copy.
pub fn traceSteps(clipboard: host.Clipboard) Steps {
    return .{ .finish_fn = finishReport, .write_fn = writeReport, .publish_fn = publishReport, .discard_fn = discardReport, .clipboard = clipboard };
}

fn finishReport(_: ?*anyopaque, alloc: std.mem.Allocator, taken: *const trace_report.Snapshot, cancel: *std.atomic.Value(bool)) anyerror!trace_report.BuiltTrace {
    return trace_report.finish(alloc, taken, cancel);
}

fn writeReport(_: ?*anyopaque, alloc: std.mem.Allocator, report: []const u8) anyerror!trace_report.WrittenTrace {
    return trace_report.writeTrace(alloc, report);
}

fn publishReport(_: ?*anyopaque, written: *const trace_report.WrittenTrace) anyerror!void {
    return trace_report.publishTrace(written);
}

fn discardReport(_: ?*anyopaque, written: *const trace_report.WrittenTrace) void {
    trace_report.discardTrace(written);
}

/// How a job ended.
pub const Outcome = union(enum) {
    /// The report could not be finished.
    build_failed,
    /// The report was finished, but the file could not be written.
    write_failed: WriteFailed,
    /// The file is at `path`, which the job owns, and `copied` says whether the clipboard took it.
    written: struct { path: []u8, copied: bool },
    /// Shutdown cancelled the job before it wrote the file.
    cancelled,
};

/// Why a trace file could not be written: its cause, and the error's name, static text.
pub const WriteFailed = struct {
    reason: trace_report.WriteFailure,
    error_name: []const u8,

    fn of(err: anyerror) WriteFailed {
        return .{ .reason = .of(err), .error_name = @errorName(err) };
    }
};

/// A finished job: how it ended, and the saved crash report the trace includes, if any. Valid until `State.finish`.
pub const Result = struct {
    outcome: Outcome,
    crash: ?trace_report.IncludedCrash,
};

const Job = struct {
    alloc: std.mem.Allocator,
    snapshot: trace_report.Snapshot,
    steps: Steps,
    /// Set by shutdown. The job reads it before each step, and the steps before each child process.
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set by the job's task when it returns. The terminal's thread reads `outcome` only after this is set.
    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .cancelled,
    /// The saved crash report the finished trace includes. Set with `outcome`.
    crash: ?trace_report.IncludedCrash = null,
    /// The task that runs the steps. `finish` and `deinit` await it.
    future: ?std.Io.Future(void) = null,

    /// The job's task: the steps write `outcome`, then `done` tells the terminal's thread it may read it.
    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        self.outcome = self.runSteps();
    }

    fn runSteps(self: *Job) Outcome {
        if (self.cancelled()) return .cancelled;
        const built = self.steps.finish_fn(self.steps.context, self.alloc, &self.snapshot, &self.cancel) catch |err| {
            if (err == error.Canceled) return .cancelled;
            debug_trace.logf("core", "trace job could not finish the trace err={s}", .{@errorName(err)});
            return .build_failed;
        };
        defer self.alloc.free(built.bytes);
        self.crash = built.crash;
        if (self.cancelled()) return .cancelled;
        // Once a close began, the job holds here until fx ends, so it writes no trace after the close
        // (`tests/tla/recovery/HeadlessClose.tla` NoStepAfterClose).
        close_latch.holdWhileClosing("trace_write");
        // The file is written under a temporary name, so a close whose exit ends fx during the write leaves no
        // file under the final name, only the temporary one, which a later trace removes.
        var written = self.steps.write_fn(self.steps.context, self.alloc, built.bytes) catch |err| {
            // Shutdown cancelled the job before the write: it wrote nothing.
            if (err == error.Canceled) return .cancelled;
            debug_trace.logf("core", "trace job could not write the trace err={s}", .{@errorName(err)});
            return .{ .write_failed = .of(err) };
        };
        defer self.alloc.free(written.temp_path);
        // A cancel or a close that came while the file was written: it is never published, so a cancelled job
        // leaves no trace, and none is left from a write that a close interrupted.
        if (self.cancelled() or close_latch.isClosing()) {
            self.steps.discard_fn(self.steps.context, &written);
            self.alloc.free(written.final_path);
            close_latch.holdWhileClosing("trace_write");
            return .cancelled;
        }
        // The last step: the whole file takes its final name at once.
        self.steps.publish_fn(self.steps.context, &written) catch |err| {
            self.steps.discard_fn(self.steps.context, &written);
            self.alloc.free(written.final_path);
            // Shutdown cancelled the job during the rename: it published nothing.
            if (err == error.Canceled) return .cancelled;
            debug_trace.logf("core", "trace job could not publish the trace err={s}", .{@errorName(err)});
            return .{ .write_failed = .of(err) };
        };
        const path = written.final_path;
        const copied = self.steps.clipboard.copy_file(self.alloc, path) catch false;
        return .{ .written = .{ .path = path, .copied = copied } };
    }

    fn cancelled(self: *const Job) bool {
        return self.cancel.load(.acquire);
    }

    fn destroy(self: *Job) void {
        switch (self.outcome) {
            .written => |written| self.alloc.free(written.path),
            .build_failed, .write_failed, .cancelled => {},
        }
        self.snapshot.deinit(self.alloc);
        self.alloc.destroy(self);
    }
};

pub const State = struct {
    /// The running or finished job, or null. Only the terminal's thread sets it.
    job: ?*Job = null,

    /// Starts a job that finishes `taken` with `steps`, as an `std.Io` task. On success the job owns `taken`, which
    /// `alloc` must own; on error it stays the caller's. Returns error.TraceJobBusy while another job runs.
    pub fn start(self: *State, alloc: std.mem.Allocator, taken: trace_report.Snapshot, steps: Steps) !void {
        if (self.job != null) return error.TraceJobBusy;
        const job = try alloc.create(Job);
        job.* = .{ .alloc = alloc, .snapshot = taken, .steps = steps };
        if (comptime builtin.single_threaded) {
            // No thread to run it on: the steps run here. Such a build starts no child process.
            job.run();
        } else {
            job.future = io_mod.getIo().concurrent(Job.run, .{job}) catch |err| {
                alloc.destroy(job);
                return err;
            };
        }
        self.job = job;
    }

    /// Whether a job runs or has a result the tick has not shown yet.
    pub fn running(self: *const State) bool {
        return self.job != null;
    }

    /// The footer's working line, or "" when no job runs.
    pub fn statusText(self: *const State) []const u8 {
        return if (self.job != null) status_text else "";
    }

    /// The finished job's result, or null while it runs. The result is valid until `finish`.
    pub fn finished(self: *const State) ?Result {
        const job = self.job orelse return null;
        if (!job.done.load(.acquire)) return null;
        return .{ .outcome = job.outcome, .crash = job.crash };
    }

    /// Awaits the job and frees it. Call it after the result has been shown.
    pub fn finish(self: *State) void {
        const job = self.job orelse return;
        if (job.future) |*future| future.await(io_mod.getIo());
        self.job = null;
        job.destroy();
    }

    /// Asks a running job to stop, without waiting for it: it stops before its next step, writes no file from then
    /// on, and ends the git command that runs. `deinit` awaits it.
    pub fn cancel(self: *State) void {
        const job = self.job orelse return;
        if (job.cancel.swap(true, .acq_rel) or job.done.load(.acquire)) return;
        debug_trace.logf("shutdown", "event=trace_job_cancel", .{});
    }

    /// The process's exit: cancels a running job, waits for it until `deadline_ms` on the awake clock, and frees
    /// nothing, since the process ends next. A job that ended by then is joined. One that has not, such as one whose
    /// git does not end, is left to the exit: its git and `ps` stop with every other child (`process_group.stopEvery`),
    /// and the close latch holds its write, so it never publishes a trace. A `.partial` file it may leave is removed
    /// by a later `/trace` (RULES D7, `tests/tla/tui_close/TuiClose.tla` ExitWithinBudget).
    pub fn leaveForExit(self: *State, deadline_ms: i64) void {
        const job = self.job orelse return;
        self.cancel();
        while (!job.done.load(.acquire)) {
            if (io_mod.awakeMilliTimestamp() >= deadline_ms) {
                debug_trace.logf("shutdown", "event=trace_job_left reason=exit_deadline", .{});
                return;
            }
            io_mod.sleep(exit_poll_ms * std.time.ns_per_ms);
        }
        // The task returned, so its await does not wait.
        if (job.future) |*future| future.await(io_mod.getIo());
        job.future = null;
    }

    /// Shutdown: cancels a running job and awaits it. The flag stops the job before its next step and ends the git
    /// command that runs, and the task's cancel ends the wait for `ps`, so exit does not wait for either.
    pub fn deinit(self: *State) void {
        const job = self.job orelse return;
        self.cancel();
        if (job.future) |*future| future.cancel(io_mod.getIo());
        job.future = null;
        self.finish();
    }
};

// --- tests ---

const testing = std.testing;

/// Steps for a test job: `finish` waits until the test lets it go or the job's task is cancelled, and `write` and the
/// clipboard count their calls.
const HeldSteps = struct {
    release: std.atomic.Value(u32) = .init(0),
    finish_started: std.atomic.Value(bool) = .init(false),
    finish_fails: bool = false,
    write_fails: bool = false,
    /// When set, `write` returns shutdown's cancel, as the real write does when the job's task is cancelled first.
    write_cancels: bool = false,
    /// When set, `publish` returns shutdown's cancel, as the rename does when the job's task is cancelled first.
    publish_cancels: bool = false,
    copies: bool = true,
    write_calls: std.atomic.Value(u32) = .init(0),
    copy_calls: std.atomic.Value(u32) = .init(0),
    /// When set, `finish` waits for the release alone, as a git that does not end on the cancel.
    ignores_cancel: bool = false,
    /// When set, `write` writes a real file in this folder and returns its path.
    write_dir: ?[]const u8 = null,
    /// What comes while `write` writes the file, after the job's checks: a cancel of `state`'s job, or a close.
    during_write: enum { nothing, cancel, close } = .nothing,
    /// Set when the real write left a file under the final name before the job's last check.
    final_seen_before_check: std.atomic.Value(bool) = .init(false),
    state: ?*State = null,

    fn steps(self: *HeldSteps) Steps {
        return .{
            .context = self,
            .finish_fn = finish,
            .write_fn = write,
            .publish_fn = publish,
            .discard_fn = discard,
            .clipboard = .{ .context = self, .copy_fn = copyText, .copy_file_fn = copyFile },
        };
    }

    fn finish(context: ?*anyopaque, alloc: std.mem.Allocator, _: *const trace_report.Snapshot, cancel: *std.atomic.Value(bool)) anyerror!trace_report.BuiltTrace {
        const self: *HeldSteps = @ptrCast(@alignCast(context.?));
        self.finish_started.store(true, .release);
        // As git does in a real job: the task's cancel ends the wait.
        while (self.release.load(.acquire) == 0 and (self.ignores_cancel or !cancel.load(.acquire))) {
            io_mod.getIo().futexWait(u32, &self.release.raw, 0) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
            };
        }
        if (self.finish_fails) return error.InjectedBuildFailure;
        return .{ .bytes = try alloc.dupe(u8, "{\"type\":\"end\",\"records\":0}\n"), .crash = null };
    }

    /// With `write_dir`, the real write; without it, paths that name no file.
    fn write(context: ?*anyopaque, alloc: std.mem.Allocator, report: []const u8) anyerror!trace_report.WrittenTrace {
        const self: *HeldSteps = @ptrCast(@alignCast(context.?));
        _ = self.write_calls.fetchAdd(1, .acq_rel);
        if (self.write_fails) return error.InjectedWriteFailure;
        if (self.write_cancels) return error.Canceled;
        const written: trace_report.WrittenTrace = if (self.write_dir) |dir|
            try trace_report.writeTraceIn(alloc, dir, report)
        else blk: {
            const final_path = try alloc.dupe(u8, "/tmp/fx-trace-test.jsonl");
            errdefer alloc.free(final_path);
            break :blk .{ .temp_path = try alloc.dupe(u8, "/tmp/fx-trace-test.jsonl.partial"), .final_path = final_path };
        };
        // An fx that ends here, before the job's last check, must leave nothing under the final name.
        if (self.write_dir != null) {
            if (std.Io.Dir.cwd().access(io_mod.getIo(), written.final_path, .{})) |_| {
                self.final_seen_before_check.store(true, .release);
            } else |_| {}
        }
        switch (self.during_write) {
            .nothing => {},
            .cancel => self.state.?.cancel(),
            .close => close_latch.close(),
        }
        return written;
    }

    fn publish(context: ?*anyopaque, written: *const trace_report.WrittenTrace) anyerror!void {
        const self: *HeldSteps = @ptrCast(@alignCast(context.?));
        if (self.publish_cancels) return error.Canceled;
        if (self.write_dir != null) try trace_report.publishTrace(written);
    }

    fn discard(context: ?*anyopaque, written: *const trace_report.WrittenTrace) void {
        const self: *HeldSteps = @ptrCast(@alignCast(context.?));
        if (self.write_dir != null) trace_report.discardTrace(written);
    }

    fn copyText(_: ?*anyopaque, _: []const u8) host.ClipboardError!bool {
        return false;
    }

    fn copyFile(context: ?*anyopaque, _: std.mem.Allocator, _: []const u8) host.ClipboardError!bool {
        const self: *HeldSteps = @ptrCast(@alignCast(context.?));
        _ = self.copy_calls.fetchAdd(1, .acq_rel);
        return self.copies;
    }

    fn letGo(self: *HeldSteps) void {
        self.release.store(1, .release);
        io_mod.getIo().futexWake(u32, &self.release.raw, std.math.maxInt(u32));
    }
};

fn emptySnapshot(alloc: std.mem.Allocator) !trace_report.Snapshot {
    return trace_report.Snapshot.initForTest(alloc, "{\"type\":\"end\",\"records\":0}\n");
}

/// Fails unless `dir` holds no file: no trace under its final name and no temporary one.
fn expectNoFiles(dir: std.Io.Dir) !void {
    var opened = try dir.openDir(testing.io, ".", .{ .iterate = true });
    defer opened.close(testing.io);
    var entries = opened.iterate();
    if (try entries.next(testing.io)) |entry| {
        try testing.expectEqualStrings("", entry.name);
    }
}

fn waitDone(state: *State) !Result {
    const job = state.job orelse return error.JobDidNotFinish;
    if (!testing_listener.waitFor(&job.done, 5000)) return error.JobDidNotFinish;
    return state.finished() orelse error.JobDidNotFinish;
}

test "a trace job shows its working line while it runs, and a second start is refused" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    var held: HeldSteps = .{};
    var state: State = .{};
    defer state.deinit();
    try testing.expectEqualStrings("", state.statusText());

    try state.start(alloc, try emptySnapshot(alloc), held.steps());
    try testing.expect(state.running());
    try testing.expectEqualStrings("Preparing trace…", state.statusText());
    try testing.expect(state.finished() == null);

    // The second snapshot stays the caller's when the start is refused.
    var second = try emptySnapshot(alloc);
    defer second.deinit(alloc);
    try testing.expectError(error.TraceJobBusy, state.start(alloc, second, held.steps()));

    held.letGo();
    const result = try waitDone(&state);
    try testing.expectEqualStrings("/tmp/fx-trace-test.jsonl", result.outcome.written.path);
    try testing.expect(result.outcome.written.copied);
    try testing.expectEqual(@as(u32, 1), held.write_calls.load(.acquire));
    state.finish();
    try testing.expect(!state.running());
    try testing.expectEqualStrings("", state.statusText());
}

test "shutdown cancels a running trace job and awaits it, and the job writes nothing after the cancel" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    var held: HeldSteps = .{};
    var state: State = .{};
    try state.start(alloc, try emptySnapshot(alloc), held.steps());
    try testing.expect(testing_listener.waitFor(&held.finish_started, 5000));

    // `finish` returns only once it sees the cancel, so a deinit that did not cancel would never return.
    state.deinit();
    try testing.expect(!state.running());
    try testing.expectEqual(@as(u32, 0), held.write_calls.load(.acquire));
    try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
}

test "a trace job says when the trace could not be built or written, and when the clipboard copy failed" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    {
        var held: HeldSteps = .{ .finish_fails = true };
        held.letGo();
        var state: State = .{};
        defer state.deinit();
        try state.start(alloc, try emptySnapshot(alloc), held.steps());
        try testing.expectEqual(Outcome.build_failed, (try waitDone(&state)).outcome);
        try testing.expectEqual(@as(u32, 0), held.write_calls.load(.acquire));
    }
    {
        var held: HeldSteps = .{ .write_fails = true };
        held.letGo();
        var state: State = .{};
        defer state.deinit();
        try state.start(alloc, try emptySnapshot(alloc), held.steps());
        // The failure keeps the write's error, so the notice can name its cause.
        const failed = (try waitDone(&state)).outcome.write_failed;
        try testing.expectEqual(trace_report.WriteFailure.other, failed.reason);
        try testing.expectEqualStrings("InjectedWriteFailure", failed.error_name);
        try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
    }
    {
        // A write that shutdown's cancel stopped is a cancelled job, not a failed write.
        var held: HeldSteps = .{ .write_cancels = true };
        held.letGo();
        var state: State = .{};
        defer state.deinit();
        try state.start(alloc, try emptySnapshot(alloc), held.steps());
        try testing.expectEqual(Outcome.cancelled, (try waitDone(&state)).outcome);
        try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
    }
    {
        // A rename that shutdown's cancel stopped is a cancelled job too, not a failed write.
        var held: HeldSteps = .{ .publish_cancels = true };
        held.letGo();
        var state: State = .{};
        defer state.deinit();
        try state.start(alloc, try emptySnapshot(alloc), held.steps());
        try testing.expectEqual(Outcome.cancelled, (try waitDone(&state)).outcome);
        try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
    }
    {
        var held: HeldSteps = .{ .copies = false };
        held.letGo();
        var state: State = .{};
        defer state.deinit();
        try state.start(alloc, try emptySnapshot(alloc), held.steps());
        const result = try waitDone(&state);
        try testing.expect(!result.outcome.written.copied);
        try testing.expectEqual(@as(u32, 1), held.copy_calls.load(.acquire));
    }
}

test "a cancel that comes while the trace file is written leaves no file" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var state: State = .{};
    defer state.deinit();
    var held: HeldSteps = .{ .write_dir = dir, .during_write = .cancel, .state = &state };
    try state.start(alloc, try emptySnapshot(alloc), held.steps());
    // Only now: the job's `write` reads `state.job`, which `start` set, and the release orders the two.
    held.letGo();

    try testing.expectEqual(Outcome.cancelled, (try waitDone(&state)).outcome);
    try testing.expectEqual(@as(u32, 1), held.write_calls.load(.acquire));
    try expectNoFiles(tmp.dir);
    try testing.expect(!held.final_seen_before_check.load(.acquire));
    try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
}

test "a close that begins while the trace file is written leaves no file, and the job holds" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    close_latch.resetForTest();
    defer close_latch.resetForTest();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var state: State = .{};
    defer state.deinit();
    var held: HeldSteps = .{ .write_dir = dir, .during_write = .close };
    try state.start(alloc, try emptySnapshot(alloc), held.steps());
    held.letGo();

    // The job holds until fx ends; a test's reset ends the hold.
    const job = state.job.?;
    while (close_latch.heldForTest() == 0 and !job.done.load(.acquire)) {
        // A failed yield only makes this wait look again sooner.
        std.Thread.yield() catch {};
    }
    try expectNoFiles(tmp.dir);
    try testing.expect(!held.final_seen_before_check.load(.acquire));
    close_latch.resetForTest();
    try testing.expectEqual(Outcome.cancelled, (try waitDone(&state)).outcome);
    try testing.expectEqual(@as(u32, 0), held.copy_calls.load(.acquire));
}

test "a finished trace job publishes the whole file under its final name, and its result names only that name" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(dir);
    var state: State = .{};
    defer state.deinit();
    var held: HeldSteps = .{ .write_dir = dir };
    try state.start(alloc, try emptySnapshot(alloc), held.steps());
    held.letGo();

    const result = try waitDone(&state);
    const path = result.outcome.written.path;
    try testing.expect(std.mem.endsWith(u8, path, ".jsonl"));
    try testing.expect(!held.final_seen_before_check.load(.acquire));
    var file = try std.Io.Dir.openFileAbsolute(testing.io, path, .{});
    defer file.close(testing.io);
    try testing.expectEqual(@as(u64, "{\"type\":\"end\",\"records\":0}\n".len), (try file.stat(testing.io)).size);
    const temp = try std.mem.concat(alloc, u8, &.{ path, ".partial" });
    defer alloc.free(temp);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, temp, .{}));
}

test "the exit joins a trace job that its cancel ends, and leaves one that does not end by the deadline" {
    if (comptime builtin.single_threaded) return error.SkipZigTest;
    const alloc = testing.allocator;
    {
        var state: State = .{};
        defer state.deinit();
        var held: HeldSteps = .{};
        try state.start(alloc, try trace_report.Snapshot.initForTest(alloc, ""), held.steps());
        try testing.expect(testing_listener.waitFor(&held.finish_started, 10_000));
        const job = state.job.?;
        const exit = try std.Thread.spawn(.{}, State.leaveForExit, .{ &state, io_mod.awakeMilliTimestamp() + 10_000 });
        // The exit cancelled the job; its step then ends, as git ends on the cancel.
        const cancelled = testing_listener.waitFor(&job.cancel, 10_000);
        held.release.store(1, .release);
        io_mod.getIo().futexWake(u32, &held.release.raw, std.math.maxInt(u32));
        // Joined before a failed check returns, since the exit reads the
        // state, which the deinit frees.
        exit.join();
        try testing.expect(cancelled);
        try testing.expect(job.done.load(.acquire));
        try testing.expectEqual(Outcome.cancelled, job.outcome);
        try testing.expect(job.future == null);
    }
    {
        var state: State = .{};
        var held: HeldSteps = .{ .ignores_cancel = true };
        // Outside tests fx ends after the exit left the job. The test lets the job go and frees it.
        defer {
            held.release.store(1, .release);
            io_mod.getIo().futexWake(u32, &held.release.raw, std.math.maxInt(u32));
            state.deinit();
        }
        try state.start(alloc, try trace_report.Snapshot.initForTest(alloc, ""), held.steps());
        try testing.expect(testing_listener.waitFor(&held.finish_started, 10_000));
        const before = io_mod.awakeMilliTimestamp();
        state.leaveForExit(before + 30);
        const waited = io_mod.awakeMilliTimestamp() - before;
        try testing.expect(waited >= 30);
        try testing.expect(waited < 5_000);
        try testing.expect(!state.job.?.done.load(.acquire));
        try testing.expectEqual(@as(u32, 0), held.write_calls.load(.acquire));
    }
}
