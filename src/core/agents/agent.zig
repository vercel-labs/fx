//! One conversation's own state. The app that shows an agent owns the screen,
//! the terminal, and every shared service; an agent holds none of them.

const std = @import("std");
const io_mod = @import("../shared/io.zig");
const types = @import("../shared/types.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const context_contract = @import("../workspace/context_contract.zig");
const diff = @import("../output/diff.zig");
const approval_prompt = @import("../permissions/approval_prompt.zig");
const question_prompt = @import("../agent/question_prompt.zig");
const wait_card = @import("../agent/wait_card.zig");
const submission_state = @import("../app/submission_state.zig");
const session_runtime = @import("../session/session.zig");
const session_persistence = @import("../app/session_persistence.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const child_run_mod = @import("child_run.zig");
const profiles = @import("../profiles/profiles.zig");
const tool_set = @import("../tooling/tool_set.zig");

/// How many history turns an agent's session keeps in memory.
pub const max_history_turns: usize = 8;

/// Thread-safe accumulator of one session's token and gateway cost totals.
/// Written by the worker on each completed step and read by the main loop.
pub const SessionUsageTracker = struct {
    mutex: std.Io.Mutex = .init,
    value: types.SessionUsage = .{},

    pub fn observe(self: *SessionUsageTracker, step: types.StepUsage) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.value.observe(step);
    }

    pub fn restore(self: *SessionUsageTracker, restored: types.SessionUsage) void {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.value = restored;
    }

    pub fn snapshot(self: *SessionUsageTracker) types.SessionUsage {
        const io = io_mod.getIo();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.value;
    }
};

/// What an agent is to its host: a top-level fx instance, or a subagent an
/// instance or another subagent started.
pub const Role = enum { instance, subagent };

pub const Agent = struct {
    /// The app that owns this agent, opaque because this folder never
    /// imports the app. Set when the app creates the agent; null for the
    /// first instance, which the app finds as its `main_agent` field.
    app: ?*anyopaque = null,
    session: session_runtime.SessionRuntime = session_runtime.SessionRuntime.init(max_history_turns),
    session_persistence: session_persistence.Persistence = .{},
    worker_thread: ?std.Thread = null,
    worker: worker_runtime.WorkerRuntime = .{},
    stream: types.StreamState = .{},
    approval_prompt: approval_prompt.ApprovalPrompt = .{},
    question_prompt: question_prompt.QuestionPrompt = .{},
    /// The card a view shows for a wait only the person can continue, while
    /// the view holds it; empty on the subagent that waits.
    wait_card_prompt: wait_card.WaitCardPrompt = .{},
    /// The work id the next prompt queued for this agent carries: main's
    /// message to a subagent, so its saved turn can be found. Set only
    /// while that prompt is queued. Borrowed.
    prompt_work_id: ?[]const u8 = null,
    /// This agent's own permission mode. An instance's is always set: at
    /// startup or launch, then from its screen. A subagent's is null
    /// until chosen on its screen. Written under the app's permission
    /// authority lock, which its readers on other threads take.
    permission_mode: ?types.PermissionMode = null,
    /// An instance's session approvals: what "always" allowed in its current
    /// session. A subagent records none; its go to the instance at the
    /// top of its tree (`root_instance`). Each entry owns its strings,
    /// allocated with the app's allocator. Guarded by the app's permission
    /// authority lock: every agent's worker adds to it, so every write and every
    /// read holds the lock, and a reader that keeps what it reads takes a copy
    /// (`copyGrants`). Only freeing it, after the instance's tree has stopped,
    /// takes no lock.
    session_grants: std.ArrayList(types.PermissionGrant) = .empty,
    submission: submission_state.State = .{},
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    next_image_id: usize = 1,
    managed_executions: managed_execution.Runtime = managed_execution.Runtime.init(std.heap.c_allocator),
    change_tracker: change_tracker.ChangeTracker = .{},
    context_snapshot: context_contract.GatheredContextSnapshot = .{},
    effort: types.ReasoningEffort = .auto,
    diff_entries: std.ArrayList(diff.DiffEntry) = .empty,
    next_diff_id: u32 = 1,
    /// Resolved display title for this agent's session. The agent owns these
    /// bytes; empty means no title has been derived or restored yet.
    session_title: std.ArrayList(u8) = .empty,
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_web_search_requests: u64 = 0,
    session_usage: SessionUsageTracker = .{},
    /// A top-level instance, every one alike, or a subagent.
    role: Role = .instance,
    /// Names this agent's screen for the app's whole run. Unlike the agent's
    /// address, which an agent created after this one closes can take, no
    /// later agent gets it again. 0 for the first instance; the app gives
    /// every other agent the next number when it creates it.
    screen_id: u64 = 0,
    /// Whether one of its turns was going when the host last looked, so the
    /// host can tell when one ends. Main loop only.
    was_working: bool = false,
    /// One of its turns ended while it wasn't on screen, and it hasn't been
    /// shown since. Main loop only.
    finished_unseen: bool = false,
    /// For a subagent, the instance at the top of its tree, whose provider,
    /// approvals, and authority its tree starts from. Set once on the main
    /// loop, under the app's permission authority lock, before the
    /// subagent's first turn runs, and never changed. Null for an instance,
    /// and for a subagent not yet bound to the host that started it, which
    /// falls back to the first instance. Borrowed: an instance outlives
    /// every subagent in its tree.
    root_instance: ?*Agent = null,
    /// A subagent's current run, which sets its turns' model, effort, and
    /// authority. Null for an instance. Owned.
    child_run: ?child_run_mod.ChildRun = null,
    /// The profile this agent runs in, `main` until one is loaded.
    profile: profiles.Held = .{},
    /// fx's tools narrowed to `profile`, in its arena, or null for all of them.
    profile_tools: ?tool_set.ToolSet = null,
};

test "SessionUsageTracker serializes observe, snapshot, and restore across two threads" {
    _ = io_mod.getIo();
    const step_count: usize = 2000;
    const step: types.StepUsage = .{
        .tokens = .{ .input_tokens = 3, .output_tokens = 2, .cache_read_tokens = 1 },
        .gateway_cost_usd = 0.001,
    };

    var tracker: SessionUsageTracker = .{};
    var done = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(t: *SessionUsageTracker, finished: *std.atomic.Value(bool)) void {
            defer finished.store(true, .release);
            for (0..step_count) |_| {
                t.observe(step);
            }
        }
    }.run, .{ &tracker, &done });

    while (!done.load(.acquire)) {
        const snap = tracker.snapshot();
        try std.testing.expect(snap.step_count <= step_count);
        try std.testing.expectEqual(snap.step_count * 3, snap.input_tokens);
        try std.testing.expectEqual(snap.step_count * 2, snap.output_tokens);
        try std.testing.expectEqual(snap.step_count, snap.cache_read_tokens);
    }
    worker.join();

    const final = tracker.snapshot();
    try std.testing.expectEqual(@as(u64, step_count), final.step_count);
    try std.testing.expectEqual(@as(u64, step_count * 3), final.input_tokens);
    try std.testing.expectEqual(@as(u64, step_count * 2), final.output_tokens);
    try std.testing.expectEqual(@as(u64, step_count), final.cache_read_tokens);
    try std.testing.expectEqual(types.SessionCostStatus.known, final.cost_status);
    try std.testing.expectApproxEqAbs(@as(f64, @as(f64, @floatFromInt(step_count)) * 0.001), final.cost_usd, 1e-9);

    // Exercise restore concurrently with snapshot and observe so TSan covers every lock path.
    var restore_tracker: SessionUsageTracker = .{};
    const seed_a: types.SessionUsage = .{ .input_tokens = 11, .output_tokens = 7, .step_count = 1, .cost_status = .known, .cost_usd = 0.25 };
    const seed_b: types.SessionUsage = .{ .totals_unknown = true, .cost_status = .unknown };
    var restore_done = std.atomic.Value(bool).init(false);
    const restore_worker = try std.Thread.spawn(.{}, struct {
        fn run(t: *SessionUsageTracker, a: types.SessionUsage, b: types.SessionUsage, finished: *std.atomic.Value(bool)) void {
            defer finished.store(true, .release);
            for (0..500) |i| {
                t.restore(if (i % 2 == 0) a else b);
            }
        }
    }.run, .{ &restore_tracker, seed_a, seed_b, &restore_done });

    while (!restore_done.load(.acquire)) {
        const snap = restore_tracker.snapshot();
        try std.testing.expect(
            snap.step_count == 0 or
                (snap.step_count == 1 and snap.input_tokens == 11 and snap.cost_status == .known) or
                (snap.totals_unknown and snap.cost_status == .unknown),
        );
    }
    restore_worker.join();
    restore_tracker.restore(final);
    try std.testing.expectEqual(@as(u64, step_count), restore_tracker.snapshot().step_count);
}
