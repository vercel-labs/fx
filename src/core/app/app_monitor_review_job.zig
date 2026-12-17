//! The auto-mode safety review of one paused monitor's restart, off the
//! terminal's thread (`RULES.md` R2.1): the review is a network request. The
//! loop copies everything the review reads into the job, starts it as one
//! `std.Io` task, and takes its result on a later pass
//! (`app_monitor_actions.Runtime.takeReviews`). The monitor's registry owns
//! the job meanwhile (`monitor.ReviewTask`), so closing the session or the
//! agent cancels it and waits for it (R3.9). The task touches nothing but the
//! job: no agent, session, or registry.

const std = @import("std");
const builtin = @import("builtin");
const command_admission = @import("../permissions/command_admission.zig");
const loop_wake = @import("../agent/loop_wake.zig");
const monitor = @import("../monitor/monitor.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const io_mod = @import("../shared/io.zig");
const input_loop_guard = @import("../shared/input_loop_guard.zig");

const Allocator = std.mem.Allocator;

/// What asked for the review: a session reopen or a menu Resume.
pub const Origin = enum { restore, resume_control };

pub const Job = struct {
    /// Owns the job.
    alloc: Allocator,
    /// Owns every copy the review reads and every slice of its result: the
    /// request, the call, the rules, the saved-session state, the tools, and
    /// the sign-in.
    arena: std.heap.ArenaAllocator,
    origin: Origin,
    /// The registry's conversation when the review started; another one by
    /// the time it ends makes the result stale, even for a monitor of the
    /// same ID and definition.
    conversation: u64,
    /// The live authority's stamp when the review started
    /// (`tool_admission.monitorAuthorityStamp`); another one by the time it
    /// ends, such as a deny rule added meanwhile, makes the result stale.
    authority: u64 = 0,
    req: monitor.AdmissionRequest = undefined,
    call: types.ToolCall = undefined,
    input: tool_admission.MonitorReadmissionInput = undefined,
    review: tool_admission.MonitorReview = undefined,
    /// Admission takes a worker it never calls without a prompter; the job's
    /// own keeps the agent's out of the task.
    worker: worker_runtime.WorkerRuntime = .{},
    /// The review's cancel flag (`auto_classifier.ProviderInput.cancel_flag`).
    cancel: std.atomic.Value(bool) = .init(false),
    /// Set by the task when it returns. The loop reads `result` only after.
    done: std.atomic.Value(bool) = .init(false),
    result: anyerror!command_admission.PermissionOutcome = error.ReviewNotRun,
    future: ?std.Io.Future(void) = null,

    /// A job whose `req`, `call`, `input`, and `review` the caller fills from
    /// `arena` before `start`. Free it with `destroy`.
    pub fn create(alloc: Allocator, origin: Origin, conversation: u64) Allocator.Error!*Job {
        const job = try alloc.create(Job);
        job.* = .{ .alloc = alloc, .arena = .init(alloc), .origin = origin, .conversation = conversation };
        return job;
    }

    pub fn arenaAllocator(job: *Job) Allocator {
        return job.arena.allocator();
    }

    fn run(job: *Job) void {
        job.result = tool_admission.monitorAutoReviewOutcome(job.input, job.review, job.arena.allocator(), job.call);
        job.done.store(true, .release);
        loop_wake.notify();
    }

    pub fn start(job: *Job) !void {
        job.input.worker = &job.worker;
        if (comptime builtin.single_threaded) {
            job.run();
        } else {
            job.future = try io_mod.getIo().concurrent(run, .{job});
        }
    }

    pub fn finished(job: *const Job) bool {
        return job.done.load(.acquire);
    }

    /// Whether the review was cancelled; its result, if any, is dropped.
    pub fn cancelled(job: *const Job) bool {
        return job.cancel.load(.acquire);
    }

    /// Waits for the task and frees the job and everything its result holds.
    /// The loop calls it only once the task finished, so the wait returns at
    /// once (`input_loop_guard.beginFinishedWait`).
    pub fn destroy(job: *Job) void {
        const wait = input_loop_guard.beginFinishedWait(job.finished());
        defer wait.end();
        if (job.future) |*future| future.await(io_mod.getIo());
        job.worker.deinit(job.alloc);
        job.arena.deinit();
        job.alloc.destroy(job);
    }

    /// The registry's handle: ending it cancels the review and frees the job.
    pub fn task(job: *Job) monitor.ReviewTask {
        return .{ .context = job, .cancel_fn = cancelTask, .end_fn = endTask };
    }

    fn cancelTask(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.cancel.store(true, .release);
    }

    fn endTask(context: *anyopaque) void {
        const job: *Job = @ptrCast(@alignCast(context));
        job.cancel.store(true, .release);
        job.destroy();
    }
};

test "a monitor review job frees what it copied whether it ran or was ended first" {
    const alloc = std.testing.allocator;
    var fixture_tools = [_]@import("../tooling/tool_dispatch.zig").Tool{};
    for ([_]bool{ false, true }) |end_first| {
        const job = try Job.create(alloc, .restore, 7);
        const arena = job.arenaAllocator();
        job.req = try (monitor.AdmissionRequest{ .monitor_id = "mon-1", .kind = .reminder, .label = "daily", .body = "Check PRs" }).clone(arena);
        job.call = .{ .id = "mon-1", .name = "monitor", .arguments_json = try arena.dupe(u8, "{\"action\":\"start\"}") };
        job.input = .{ .workspace_root = "", .permission_mode = .auto, .tool_registry = .{ .tools = &fixture_tools }, .worker = undefined };
        job.review = .{ .classifier = .disabled(), .model = "" };
        try job.start();
        if (end_first) {
            const handle = job.task();
            handle.end_fn(handle.context);
            continue;
        }
        if (job.future) |*future| future.await(io_mod.getIo());
        job.future = null;
        try std.testing.expect(job.finished());
        // An empty workspace holds before any review.
        const outcome = try job.result;
        try std.testing.expectEqual(types.ToolPermissionDecision.permission_required, outcome.decision);
        job.destroy();
    }
}
