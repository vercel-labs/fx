const builtin = @import("builtin");
const std = @import("std");
const managed_execution = @import("../execution/managed_execution.zig");
const permission_request = @import("../permissions/permission_request.zig");
const permission_prompter = @import("../permissions/permission_prompter.zig");
const shell_snapshot = @import("../terminal/shell_snapshot.zig");
const runtime_deps = @import("../agent/runtime/deps.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const authority_mod = @import("authority.zig");
const approval_registry_mod = @import("approval_registry.zig");
const child_state = @import("child_state.zig");
const domain = @import("domain.zig");
const live_metrics = @import("live_metrics.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const session = @import("../session/session.zig");
const session_adapter = @import("../session/session_adapter.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const session_child_store = @import("../session/session_child_store.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const text_utils = @import("../shared/text_utils.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const types = @import("../shared/types.zig");
const history_range = @import("../shared/history_range.zig");

const Allocator = std.mem.Allocator;

/// What a child reads when its approval request could not be announced.
const unannounced_approval_feedback = "fx could not tell your parent about this request, so it was refused.";

/// What a child reads when fx could not hold the request for an answer.
const unheld_approval_feedback = "fx could not hold this request for your parent's answer, so it was refused.";

/// What a child reads when the approval screen for its request could not
/// open, so fx denied the request without asking (`failApprovalScreen` in
/// `src/core/app/app_render_runtime.zig`).
pub const unshown_approval_feedback = "fx could not show this request, so it was refused.";

/// The permission mode child `child_id`'s tool calls are decided in now, as
/// `resolveLiveToolActionFor` resolves it, so its hooks report the mode its
/// actions run under. Keeps nothing in `alloc`.
pub fn livePermissionModeFor(
    resolver: *authority_mod.Resolver,
    child_id: []const u8,
    user_mode: ?types.PermissionMode,
    alloc: Allocator,
) !types.PermissionMode {
    return resolver.liveMode(alloc, child_id, user_mode);
}

fn liveSnapshot(
    resolver: *authority_mod.Resolver,
    child_id: []const u8,
    user_mode: ?types.PermissionMode,
    alloc: Allocator,
) !authority_mod.Snapshot {
    return if (user_mode) |mode|
        try resolver.resolveForUser(alloc, child_id, mode)
    else
        try resolver.resolve(alloc, child_id);
}

/// Decides one tool call against a subagent's live authority, resolved fresh
/// from `resolver` for `child_id`. The child engine and child agents both use
/// it, so a subagent is held to its admission's tools and integrations
/// whichever runs its turn: a name outside them, such as `subagent`, is
/// unavailable.
/// `user_mode` decides a turn no work of main's started (`Resolver.resolveForUser`).
pub fn resolveLiveToolActionFor(
    resolver: *authority_mod.Resolver,
    child_id: []const u8,
    user_mode: ?types.PermissionMode,
    alloc: Allocator,
    call: types.ToolCall,
    workspace_root: []const u8,
    target: []const u8,
    target_kind: tool_dispatch.PermissionTargetKind,
) !runtime_deps.ResolvedLiveToolAuthority {
    const snapshot = try liveSnapshot(resolver, child_id, user_mode, alloc);
    const decision = try authority_mod.decideToolAuthority(
        alloc,
        snapshot.view(),
        workspace_root,
        call.name,
        target,
        target_kind,
    );
    const permission_state = try alloc.create(session_permission_state.State);
    permission_state.* = snapshot.permission_state;
    return .{
        .authority = .{
            .generation = snapshot.generation,
            .root_id = snapshot.root_id,
            .tools = snapshot.tools,
            .integrations = snapshot.integrations,
            .rules = snapshot.rules,
            .grants = snapshot.grants,
            .permission_state = permission_state,
            .permission_mode = snapshot.permission_mode,
        },
        .decision = switch (decision) {
            .allow => .allow,
            .ask => .ask,
            .deny => .deny,
            .unavailable => .unavailable,
        },
    };
}

test "a hosted run's turn context leaves saving to the child's own agent" {
    var turn = TurnContext.initHosted(std.testing.allocator, 8);
    defer turn.deinit();
    try std.testing.expect(turn.isHosted());
    try turn.beginTurn();
    try std.testing.expectError(error.ChildCapabilityUnavailable, turn.childCapability());
    const saved: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("task"), .work_id = @constCast("work-1") },
        .assistant = @constCast("answer"),
    } };
    try std.testing.expectError(error.SessionCommitFailed, turn.commit("work-1", saved));
    try std.testing.expect(!turn.committed);
}

test "child compaction preserves work identity and permits final commit" {
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const child = try parent.openChild("child-compaction", &.{});
    defer child.close();
    var turn = try TurnContext.init(alloc, child, 0);
    defer turn.deinit();
    turn.active_work_id = "work-checkpoint";
    try turn.beginTurn();
    try turn.commitContextCompaction(.{
        .summary = @constCast("<context_handoff>continue child work</context_handoff>"),
        .removed_turn_count = 0,
        .compaction_count = 1,
    }, .{ .user = .{ .text = @constCast("child request") }, .assistant = @constCast("") }, null);
    try std.testing.expect(!turn.committed);
    try turn.commit("work-checkpoint", .{ .assistant = .{
        .user = .{ .text = @constCast("child request") },
        .assistant = @constCast("child done"),
    } });
    try std.testing.expect(turn.committed);
    // The compaction's active prefix and the final turn are one request.
    const history = try parent.store.childHistory(alloc, "child-compaction");
    defer types.freeHistoryTurnSlice(alloc, history);
    var requests: usize = 0;
    for (history) |entry| switch (entry) {
        .assistant => |done| if (std.mem.eql(u8, done.user.text, "child request")) {
            requests += 1;
            try std.testing.expectEqualStrings("work-checkpoint", done.user.work_id.?);
            try std.testing.expectEqualStrings("child done", done.assistant);
        },
        else => {},
    };
    try std.testing.expectEqual(@as(usize, 1), requests);
}

pub const TurnPreferences = struct {
    provider: @import("../config/model_provider.zig").ProviderId = .gateway,
    model: []const u8,
    effort: types.ReasoningEffort,
    /// The durable child preference wins when work resumes. Parent defaults are
    /// used only while creating a new child session.
    ultrafast_mode: bool = false,
};

pub const CaptureRequest = struct {
    child_id: []const u8,
    parent_id: []const u8,
    source_id: []const u8,
    preferences: TurnPreferences,
};

pub const RunOutcome = enum { completed, awaiting_approval, paused };

pub const ServiceError = error{
    OutOfMemory,
    AdmissionFailed,
    ProviderFailed,
    Cancelled,
    /// The child's worker refused the run's message before its turn began,
    /// as it refuses another agent's message while fx waits to restart for
    /// an upgrade. The work's report names this cause.
    ReceiverRestarting,
};

pub const Services = struct {
    context: ?*anyopaque = null,
    /// Binds a run's turn to the child agent that will run it, setting its
    /// `hosted_worker` and `hosted_release`. Absent where the host runs turns
    /// itself. Blocks until bound.
    bind_fn: ?*const fn (
        ?*anyopaque,
        *TurnContext,
        *std.atomic.Value(bool),
    ) ServiceError!void = null,
    capture_fn: *const fn (
        ?*anyopaque,
        Allocator,
        CaptureRequest,
    ) ServiceError!domain.AdmissionSnapshot,
    run_fn: *const fn (
        ?*anyopaque,
        *TurnContext,
        domain.QueuedMessage,
        domain.AdmissionSnapshot,
        *std.atomic.Value(bool),
    ) ServiceError!RunOutcome,

    /// Binds `turn` to its child agent's worker, where the host has one.
    pub fn bind(self: Services, turn: *TurnContext, cancel: *std.atomic.Value(bool)) ServiceError!void {
        const bind_fn = self.bind_fn orelse return;
        return bind_fn(self.context, turn, cancel);
    }

    pub fn capture(
        self: Services,
        alloc: Allocator,
        request: CaptureRequest,
    ) ServiceError!domain.AdmissionSnapshot {
        return self.capture_fn(self.context, alloc, request);
    }

    pub fn run(
        self: Services,
        turn: *TurnContext,
        message: domain.QueuedMessage,
        admission: domain.AdmissionSnapshot,
        cancel: *std.atomic.Value(bool),
    ) ServiceError!RunOutcome {
        return self.run_fn(self.context, turn, message, admission, cancel);
    }
};

pub const CommitError = error{
    OutOfMemory,
    InvalidWorkId,
    TurnAlreadyCommitted,
    SessionCommitFailed,
};

/// Counts the slot-thread turns that hold a child agent's worker, so the
/// main loop frees the agent only once none is left, and wakes the main loop
/// when the last one lets go.
pub const HostedRelease = struct {
    count: std.atomic.Value(u32) = .init(0),
    released: std.Io.Event = .unset,
    /// Tests only: set once `waitReleased` waits for a hold, for a test that
    /// lets go only after the waiter waits.
    waiting: if (builtin.is_test) std.Io.Event else void = if (builtin.is_test) .unset else {},

    pub fn hold(self: *HostedRelease) void {
        _ = self.count.fetchAdd(1, .acq_rel);
    }

    /// Lets go of one hold. Wakes the waiter before the count drops: once it
    /// reads zero it may free this, so nothing touches it afterwards.
    pub fn release(self: *HostedRelease) void {
        self.released.set(io_mod.getIo());
        _ = self.count.fetchSub(1, .release);
    }

    pub fn held(self: *const HostedRelease) bool {
        return self.count.load(.acquire) > 0;
    }

    /// Blocks until no hold is left, or `timeout_ms` passes. False on the
    /// timeout, when a slot thread still holds the agent.
    pub fn waitReleased(self: *HostedRelease, timeout_ms: i64) bool {
        const deadline = io_mod.milliTimestamp() + timeout_ms;
        while (true) {
            if (!self.held()) return true;
            if (io_mod.milliTimestamp() >= deadline) return false;
            self.released.reset();
            // A release between the check and the reset is not lost.
            if (!self.held()) return true;
            if (comptime builtin.is_test) self.waiting.set(io_mod.getIo());
            self.released.waitTimeout(io_mod.getIo(), .{ .duration = .{
                .raw = .fromMilliseconds(50),
                .clock = .awake,
            } }) catch {};
        }
    }
};

test "a hosted agent's waiter wakes when the last hold lets go, or times out" {
    var hosted: HostedRelease = .{};
    try std.testing.expect(hosted.waitReleased(0));
    hosted.hold();
    try std.testing.expect(!hosted.waitReleased(20));
    // That wait set `waiting`: the releaser lets go only once the next wait
    // waits. Its own limit is longer than the waiter's, so a waiter that never
    // says it waits fails the test at the waiter's limit.
    hosted.waiting.reset();
    const Releaser = struct {
        fn run(target: *HostedRelease) void {
            // A timeout lets go anyway: by then the waiter's own, shorter
            // limit has failed the test, and the release lets it end.
            target.waiting.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch {};
            target.release();
        }
    };
    const thread = try std.Thread.spawn(.{}, Releaser.run, .{&hosted});
    defer thread.join();
    try std.testing.expect(hosted.waitReleased(5_000));
}

/// The grant a subagent's approval offers when the call offers none: its tool
/// and target, under the shell approval epoch it was made in.
fn offeredChildGrant(call_name: []const u8, target: []const u8) types.PermissionGrant {
    return .{
        .tool_name = @constCast(call_name),
        .target_path = @constCast(target),
        .shell_epoch = shell_snapshot.processOwner().approvalEpoch(),
    };
}

pub const TurnContext = struct {
    alloc: Allocator,
    runtime: session.SessionRuntime,
    worker: worker_runtime.WorkerRuntime = .{},
    /// In the interactive app, the child agent's own worker runs the turn, so
    /// approvals, cancel, and steering go to it instead of `worker`.
    hosted_worker: ?*worker_runtime.WorkerRuntime = null,
    /// Counts this turn as using its child agent until `deinit`, so the agent
    /// is not freed while a slot thread still holds its worker.
    hosted_release: ?*HostedRelease = null,
    managed_executions: managed_execution.Runtime,
    /// The child session the turn writes, through the adapter. Null
    /// for a hosted run, whose child's own agent saves its turns.
    child: ?*session_adapter.Session,
    live_authority: ?*authority_mod.Resolver = null,
    approval_registry: ?*approval_registry_mod.Registry = null,
    approval_worker_route: ?approval_registry_mod.WorkerRoute = null,
    child_id: ?[]const u8 = null,
    /// The name the parent gave the child, such as `reviewer`, or null for a
    /// one-off. Borrowed for the turn.
    child_name: ?[]const u8 = null,
    /// What the child is for (`Child.purpose`), or null when it has none.
    /// Borrowed for the turn.
    child_purpose: ?[]const u8 = null,
    active_work_id: ?[]const u8 = null,
    phase_context: ?*anyopaque = null,
    phase_fn: ?*const fn (
        *anyopaque,
        []const u8,
        []const u8,
        child_state.Phase,
    ) anyerror!void = null,
    /// Asked when a hosted turn is about to begin, by the host that runs it
    /// (the app's main loop, as it starts the run): whether it may begin.
    /// False when the work's cancel is already set, so the turn must not
    /// begin and the stop that set it has counted the work's unread messages.
    /// Null where no slot owns the turn.
    begin_context: ?*anyopaque = null,
    begin_fn: ?*const fn (*anyopaque) bool = null,
    /// Called by that host as it builds the hosted turn's prompt, before
    /// the child's worker can take it, with the prompt's turn: from then on
    /// a stop of the work stops that turn alone. Shares `begin_context`;
    /// null where no slot owns the turn.
    named_fn: ?*const fn (*anyopaque, u64) void = null,
    /// Called by that host once the child's worker took the hosted turn, and
    /// never for a start that failed: from then on the turn has begun.
    /// Shares `begin_context`; null where no slot owns the turn.
    taken_fn: ?*const fn (*anyopaque) void = null,
    /// Called once a child's approval request is registered, so its parent
    /// hears that the child waits on it. Null when nothing listens.
    approval_note_context: ?*anyopaque = null,
    approval_note_fn: ?*const fn (*anyopaque, []const u8, []const u8, []const u8) bool = null,
    /// A person answers the prompts at the tree's root (`Owner.person_at_root`).
    person_at_root: bool = false,
    live_metrics: ?*live_metrics.LiveMetrics = null,
    /// The record in which a stop, a cancel, or a close of this turn's work
    /// asks for the mark of turn `host_turn`, never a shutdown. The child's
    /// log keeps the cancel by it (D108). Borrowed from the work's slot,
    /// which outlives the turn and the child's session; null where no slot
    /// owns the turn.
    turn_marks: ?*session_adapter.TurnMarks = null,
    /// This work's turn id in `turn_marks`: each work of the slot takes the
    /// next (`Owner.markNext`).
    host_turn: u64 = 0,
    /// This child's event queue, which only the main loop drains.
    /// Borrowed from the subagent host for the turn.
    failure_diagnostic: ?types.ModelFailureDiagnostic = null,
    committed: bool = false,
    /// Where the child's workspace captures go while
    /// `experimental.workspace_capture` is on; null when it is off. A hosted
    /// run's own agent captures instead (D98).
    workspace_capture: ?turn_capture.Target = null,
    /// The run's cancel flag, which ends the child's capture in flight;
    /// borrowed for the turn.
    capture_cancel: ?*const std.atomic.Value(bool) = null,
    turn_capture: turn_capture.TurnCapture = .{},
    /// Orders capture saves with each other; the child's commits run on the
    /// turn's own thread.
    capture_lock: std.Io.Mutex = .init,

    /// A turn over a child, restored from its log.
    pub fn init(
        alloc: Allocator,
        child: *session_adapter.Session,
        max_history_turns: usize,
    ) !TurnContext {
        var restored = try child.restore(alloc);
        defer restored.deinit(alloc);
        var runtime = session.SessionRuntime{ .max_history_turns = max_history_turns };
        errdefer runtime.deinit(alloc);
        try runtime.restoreWithPermissionState(
            alloc,
            restored.language,
            restored.history,
            restored.permission_state orelse .{},
        );
        return .{
            .alloc = alloc,
            .runtime = runtime,
            .managed_executions = managed_execution.Runtime.init(alloc),
            .child = child,
        };
    }

    /// A run whose child's own agent holds the session: the host keeps
    /// the run's admission, approvals, phases, and result, and the agent saves
    /// its turns itself, so nothing here touches the session.
    pub fn initHosted(alloc: Allocator, max_history_turns: usize) TurnContext {
        return .{
            .alloc = alloc,
            .runtime = .{ .max_history_turns = max_history_turns },
            .managed_executions = managed_execution.Runtime.init(alloc),
            .child = null,
        };
    }

    fn workspaceCaptureContext(self: *TurnContext) ?turn_capture.Context {
        if (comptime !turn_capture.supported) return null;
        const target = self.workspace_capture orelse return null;
        return target.context(self.child orelse return null, self.capture_cancel);
    }

    /// Whether the child's turns capture its workspace.
    pub fn capturesWorkspace(self: *TurnContext) bool {
        return self.workspaceCaptureContext() != null;
    }

    /// The child's turn starts: its start capture (D98).
    pub fn startWorkspaceCapture(self: *TurnContext, fresh: bool, step: runtime_deps.AgentRuntimeDeps.WorkspaceCaptureStep) void {
        if (comptime !turn_capture.supported) return;
        if (step == .settle) return self.turn_capture.settle();
        const context = self.workspaceCaptureContext() orelse return;
        switch (step) {
            .begin => self.turn_capture.begin(context, fresh),
            .capture => self.turn_capture.start(context, &self.capture_lock),
            .settle => unreachable,
        }
    }

    /// A child's tool is about to act in `dir` (D98).
    pub fn reachWorkspace(self: *TurnContext, dir: []const u8, tool_name: []const u8) void {
        if (comptime !turn_capture.supported) return;
        const context = self.workspaceCaptureContext() orelse return;
        self.turn_capture.reach(context, dir, tool_name, &self.capture_lock);
    }

    /// True when the child's own agent holds the session.
    pub fn isHosted(self: *const TurnContext) bool {
        return self.child == null;
    }

    /// Whether a hosted turn may begin now (`begin_fn`). True when nothing asks.
    pub fn hostedTurnBegins(self: *TurnContext) bool {
        const begin = self.begin_fn orelse return true;
        return begin(self.begin_context orelse return true);
    }

    /// The hosted turn's prompt is built as turn `prompt_turn_id`, and the
    /// child's worker does not have it yet (`named_fn`).
    pub fn hostedPromptNamed(self: *TurnContext, prompt_turn_id: u64) void {
        const named = self.named_fn orelse return;
        named(self.begin_context orelse return, prompt_turn_id);
    }

    /// The child's worker took the hosted turn (`taken_fn`).
    pub fn hostedTurnTaken(self: *TurnContext) void {
        const taken = self.taken_fn orelse return;
        taken(self.begin_context orelse return);
    }

    pub fn deinit(self: *TurnContext) void {
        if (self.hosted_release) |hosted| hosted.release();
        self.managed_executions.deinit();
        self.worker.deinit(self.alloc);
        self.runtime.deinit(self.alloc);
        self.turn_capture.deinit();
        self.* = undefined;
    }

    pub fn setFailureDiagnostic(
        self: *TurnContext,
        code: []const u8,
        detail: []const u8,
    ) void {
        if (self.failure_diagnostic != null) return;
        self.failure_diagnostic = failureDiagnosticValue(code, detail);
    }

    pub fn failureDiagnostic(self: *const TurnContext) ?types.ModelFailureDiagnostic {
        return self.failure_diagnostic;
    }

    pub fn sessionRuntime(self: *TurnContext) *session.SessionRuntime {
        return &self.runtime;
    }

    /// Opens the child's turn on disk as its work starts, so a body its
    /// tools store is a blob of a session on disk (D44).
    pub fn beginTurn(self: *TurnContext) !void {
        // A hosted run's turns are opened by the child's own agent.
        const child = self.child orelse return;
        try child.beginTurn();
    }

    pub fn childCapability(
        self: *TurnContext,
    ) !*session_child_store.SessionChildCapability {
        const child = self.child orelse return error.ChildCapabilityUnavailable;
        return child.childCapability();
    }

    pub fn workerRuntime(self: *TurnContext) *worker_runtime.WorkerRuntime {
        return self.hosted_worker orelse &self.worker;
    }

    pub fn appendLiveText(_: *TurnContext, _: []const u8) void {}

    pub fn appendLiveEvent(
        _: *TurnContext,
        _: worker_runtime.WorkerEvent,
    ) void {}

    pub fn resolveLiveAuthority(
        self: *TurnContext,
        alloc: Allocator,
    ) authority_mod.Error!authority_mod.Snapshot {
        const resolver = self.live_authority orelse
            return error.HostAuthorityUnavailable;
        return resolver.resolve(
            alloc,
            self.child_id orelse return error.ChildNotAttached,
        );
    }

    pub fn liveToolAuthorityProvider(
        self: *TurnContext,
    ) runtime_deps.LiveToolAuthorityProvider {
        return .{ .context = self, .resolve_fn = resolveLiveToolAction, .permission_mode_fn = livePermissionMode };
    }

    fn livePermissionMode(raw: *anyopaque, alloc: Allocator) anyerror!types.PermissionMode {
        const self: *TurnContext = @ptrCast(@alignCast(raw));
        const resolver = self.live_authority orelse return error.HostAuthorityUnavailable;
        return livePermissionModeFor(resolver, self.child_id orelse return error.ChildNotAttached, null, alloc);
    }

    pub fn toolActivityRecorder(self: *TurnContext) runtime_deps.ToolActivityRecorder {
        return .{ .context = self, .record_fn = recordToolActivity };
    }

    /// The parent answers, and its approval only runs the exact call through
    /// its own permission check (`tests/tla/subagent/ParentApproval.tla`).
    pub fn permissionPrompter(self: *TurnContext) permission_prompter.Prompter {
        return .{ .context = self, .request_fn = requestChildPermission, .parent_checks = true, .person_at_root = self.person_at_root };
    }

    /// Everything needed to register one subagent tool approval on its parent host,
    /// notify the parent, wait on the child's worker, and clear the wait on exit.
    pub const ApprovalRoute = struct {
        alloc: Allocator,
        worker: *worker_runtime.WorkerRuntime,
        live_authority: ?*authority_mod.Resolver = null,
        approval_registry: ?*approval_registry_mod.Registry = null,
        worker_route: ?approval_registry_mod.WorkerRoute = null,
        child_id: []const u8,
        child_name: ?[]const u8 = null,
        work_id: []const u8,
        phase_context: ?*anyopaque = null,
        phase_fn: ?*const fn (
            *anyopaque,
            []const u8,
            []const u8,
            child_state.Phase,
        ) anyerror!void = null,
        /// False only when an own-turn work has not opened in the parent's state
        /// store yet, so `phase_fn` would reject it with `StaleWork`.
        update_phase: bool = true,
        approval_note_context: ?*anyopaque = null,
        approval_note_fn: ?*const fn (*anyopaque, []const u8, []const u8, []const u8) bool = null,
    };

    /// Registers a subagent tool approval on `route`, waits on `route.worker`, and
    /// unconditionally withdraws the registry entry and resets `child.phase` back
    /// to `.running` before returning.
    pub fn requestRoutedPermission(
        route: ApprovalRoute,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const @import("../output/diff.zig").FileReview,
        grant_offer: ?[]const types.PermissionGrant,
    ) !permission_request.OwnedPermissionResponse {
        const prepared = approval_registry_mod.preparedRequestFingerprint(request);
        const grant = offeredChildGrant(call.name, request.command orelse call.name);
        var context = PermissionObservation{
            .route = route,
            .stable_id = approval_registry_mod.stableApprovalId(
                route.child_id,
                route.work_id,
                prepared,
            ),
            .call = call,
            .grants = grant_offer orelse &.{grant},
        };
        defer {
            if (context.registered) {
                if (route.approval_registry) |registry| registry.withdraw(&context.stable_id);
            }
            if (context.phase_entered) clearApprovalPhase(route);
        }
        return route.worker.requestPermissionBlockingObserved(
            alloc,
            request,
            review,
            .{ .context = &context, .observe_fn = PermissionObservation.observe },
        ) catch |err| switch (err) {
            // A request whose note went nowhere, or that fx could not hold for
            // an answer, is refused at once with the reason the subagent reads
            // (RULES.md R4.2): waiting would be for ever.
            error.PermissionRegistrationFailed, error.PermissionCapacityExceeded => return permission_request.OwnedPermissionResponse.init(
                alloc,
                .deny,
                try alloc.dupe(u8, if (context.note_failed) unannounced_approval_feedback else unheld_approval_feedback),
            ),
            else => return err,
        };
    }

    const PermissionObservation = struct {
        route: ApprovalRoute,
        stable_id: [64]u8,
        /// The exact call the request is for, which the parent's answer checks.
        call: types.ToolCall,
        /// Set when the note to the parent could not be posted, so the refusal
        /// names that reason instead of a request fx could not hold.
        note_failed: bool = false,
        registered: bool = false,
        phase_entered: bool = false,
        grants: []const types.PermissionGrant,

        fn observe(
            raw: *anyopaque,
            _: *worker_runtime.WorkerRuntime,
            request: permission_request.PermissionRequest,
        ) error{
            OutOfMemory,
            PermissionRegistrationFailed,
            PermissionCapacityExceeded,
        }!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            registerRoutedApproval(
                self.route,
                self.route.alloc,
                &self.stable_id,
                request,
                self.call,
                self.grants,
                &self.phase_entered,
            ) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.CapacityExceeded => error.PermissionCapacityExceeded,
                else => error.PermissionRegistrationFailed,
            };
            self.registered = true;
            // The request is registered first, so the parent's answer finds it.
            // Only a posted note counts as noted (`ParentApproval.tla` `Note`),
            // and a note that could not be posted refuses the request at once
            // (RULES.md R4.2), so the subagent never waits on a note nobody got.
            if (self.route.approval_note_fn) |note| {
                const context = self.route.approval_note_context orelse return;
                var label_buf: [1024]u8 = undefined;
                const label = formatApprovalLabel(&label_buf, request, self.call.name);
                if (!note(context, self.route.child_id, self.route.child_name orelse self.route.child_id, label)) {
                    // Not `resolve` here: withdrawing and failing clears the
                    // worker's request before it waits, and
                    // `requestRoutedPermission` answers it with the refusal the
                    // subagent reads.
                    self.note_failed = true;
                    self.registered = false;
                    if (self.route.approval_registry) |registry| registry.withdraw(&self.stable_id);
                    return error.PermissionRegistrationFailed;
                }
                if (self.route.approval_registry) |registry| registry.markNoted(&self.stable_id);
            }
        }
    };

    /// Formats a short action label for the parent's approval note, including the
    /// target path or MCP tool when `request.label` omits it (for example,
    /// `"file_mutation"` becomes `"write_file: test.txt"`). Shell requests
    /// keep `request.label` as-is because it already carries the command and
    /// `request.command` is the raw canonical string (`# shell.run ...`).
    /// Never truncates raw text before `tool_host.noteChildApproval` masks
    /// secrets via `live_metrics.storeLabel`: if the formatted string does not
    /// fit whole in `buf`, falls back to `request.label` (RULES.md R4.8).
    fn formatApprovalLabel(buf: []u8, request: permission_request.PermissionRequest, tool_name: []const u8) []const u8 {
        var writer = std.Io.Writer.fixed(buf);
        if (request.file) |file| {
            if (file.preview.path.len > 0) {
                const kind = if (tool_name.len > 0) tool_name else switch (file.kind) {
                    .write => "write_file",
                    .edit => "edit_file",
                };
                // Never truncate raw text before masking; fall back to request.label on overflow.
                writer.print("{s}: {s}", .{ kind, file.preview.path }) catch |err| switch (err) {
                    error.WriteFailed => return request.label,
                };
                return writer.buffered();
            }
        }
        if (request.mcp_tool) |mcp| {
            if (mcp.tool.len > 0 and std.mem.find(u8, request.label, mcp.tool) == null) {
                const write_res = if (mcp.server.len > 0)
                    writer.print("{s}/{s}", .{ mcp.server, mcp.tool })
                else
                    writer.print("{s}", .{mcp.tool});
                // Never truncate raw text before masking; fall back to request.label on overflow.
                write_res catch |err| switch (err) {
                    error.WriteFailed => return request.label,
                };
                return writer.buffered();
            }
        }
        return request.label;
    }

    fn registerRoutedApproval(
        route: ApprovalRoute,
        alloc: Allocator,
        stable_request_id: []const u8,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        grants: []const types.PermissionGrant,
        phase_entered: ?*bool,
    ) (approval_registry_mod.Error || authority_mod.Error)!void {
        const registry = route.approval_registry orelse
            return error.RegistryClosed;
        const worker_route = route.worker_route orelse
            return error.RegistryClosed;
        const resolver = route.live_authority orelse
            return error.HostAuthorityUnavailable;
        var authority = if (route.update_phase)
            try resolver.resolve(alloc, route.child_id)
        else
            try resolver.resolveForUser(alloc, route.child_id, .ask);
        defer authority.deinit(alloc);
        if (route.update_phase) {
            try applyPhaseTransition(route, .awaiting_approval);
            if (phase_entered) |entered| entered.* = true;
        }
        registry.registerTool(
            stable_request_id,
            route.child_id,
            authority.root_id,
            route.work_id,
            request,
            call,
            grants,
            worker_route,
            io_mod.milliTimestamp(),
        ) catch |err| {
            if (route.update_phase) {
                if (phase_entered) |entered| entered.* = false;
                try applyPhaseTransition(route, .running);
            }
            return err;
        };
        debug_trace.eventf("subagent", "approval_wait_registered", .{}, "child={s} work_id={s}", .{ route.child_id, route.work_id });
    }

    fn applyPhaseTransition(
        route: ApprovalRoute,
        phase: child_state.Phase,
    ) approval_registry_mod.Error!void {
        const apply = route.phase_fn orelse return error.CommitFailed;
        apply(
            route.phase_context orelse return error.CommitFailed,
            route.child_id,
            route.work_id,
            phase,
        ) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
    }

    fn clearApprovalPhase(route: ApprovalRoute) void {
        const apply = route.phase_fn orelse return;
        const context = route.phase_context orelse return;
        apply(context, route.child_id, route.work_id, .running) catch |err| {
            // The turn already finished or the child closed; its final phase is already stored.
            if (err == error.StaleWork or err == error.ChildUnavailable) return;
            debug_trace.logf("subagent", "approval phase reset failed child={s} work_id={s} err={s}", .{ route.child_id, route.work_id, @errorName(err) });
        };
    }

    fn approvalRoute(self: *TurnContext, child_id: []const u8, work_id: []const u8) ApprovalRoute {
        return .{
            .alloc = self.alloc,
            .worker = self.workerRuntime(),
            .live_authority = self.live_authority,
            .approval_registry = self.approval_registry,
            .worker_route = self.approval_worker_route,
            .child_id = child_id,
            .child_name = self.child_name,
            .work_id = work_id,
            .phase_context = self.phase_context,
            .phase_fn = self.phase_fn,
            .approval_note_context = self.approval_note_context,
            .approval_note_fn = self.approval_note_fn,
        };
    }

    fn requestChildPermission(
        raw: *anyopaque,
        alloc: Allocator,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        review: ?*const @import("../output/diff.zig").FileReview,
        grant_offer: ?[]const types.PermissionGrant,
    ) !permission_request.OwnedPermissionResponse {
        const self: *TurnContext = @ptrCast(@alignCast(raw));
        const child_id = self.child_id orelse return error.ChildNotAttached;
        const work_id = self.active_work_id orelse return error.StaleRequest;
        return requestRoutedPermission(self.approvalRoute(child_id, work_id), alloc, request, call, review, grant_offer);
    }

    fn resolveLiveToolAction(
        raw: *anyopaque,
        alloc: Allocator,
        call: types.ToolCall,
        workspace_root: []const u8,
        target: []const u8,
        target_kind: tool_dispatch.PermissionTargetKind,
    ) !runtime_deps.ResolvedLiveToolAuthority {
        const self: *TurnContext = @ptrCast(@alignCast(raw));
        const resolver = self.live_authority orelse return error.HostAuthorityUnavailable;
        return resolveLiveToolActionFor(
            resolver,
            self.child_id orelse return error.ChildNotAttached,
            null,
            alloc,
            call,
            workspace_root,
            target,
            target_kind,
        );
    }

    fn recordToolActivity(
        _: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: runtime_deps.ToolActivityPhase,
    ) !void {}

    pub fn registerApproval(
        self: *TurnContext,
        alloc: Allocator,
        stable_request_id: []const u8,
        request: permission_request.PermissionRequest,
        call: types.ToolCall,
        grants: []const types.PermissionGrant,
    ) (approval_registry_mod.Error || authority_mod.Error)!void {
        const child_id = self.child_id orelse return error.ChildNotAttached;
        const work_id = self.active_work_id orelse return error.StaleRequest;
        return registerRoutedApproval(self.approvalRoute(child_id, work_id), alloc, stable_request_id, request, call, grants, null);
    }

    pub fn commit(self: *TurnContext, work_id: []const u8, turn: types.HistoryTurn) CommitError!void {
        // The child's own agent saves a hosted run's turns.
        if (self.child == null) return error.SessionCommitFailed;
        if (self.committed) return error.TurnAlreadyCommitted;
        try self.appendCommittedHistory(work_id, turn);
        self.committed = true;
    }

    fn appendCommittedHistory(self: *TurnContext, work_id: []const u8, turn: types.HistoryTurn) CommitError!void {
        var committed_turn = session.dupeHistoryTurn(self.alloc, turn) catch
            return error.OutOfMemory;
        defer session.freeHistoryTurn(self.alloc, committed_turn);
        session.copyWorkIdToTurn(self.alloc, &committed_turn, work_id) catch |err| {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidWorkId, error.ConflictingWorkId => error.InvalidWorkId,
            };
        };
        var prepared = self.runtime.prepareHistoryEntry(self.alloc, committed_turn) catch
            return error.OutOfMemory;
        var prepared_owned = true;
        defer if (prepared_owned) session.freeHistoryTurn(self.alloc, prepared);
        // The work id rides on the turn.
        const child = self.child orelse return error.SessionCommitFailed;
        // The repository as the child's turn left it, saved with the commit
        // that uses the turn's token.
        if (comptime turn_capture.supported) {
            if (self.workspaceCaptureContext()) |context| _ = self.turn_capture.end(context, &self.capture_lock);
        }
        child.prepareTurn(&prepared) catch |err| return commitFailed(child, work_id, "prepare", err);
        const capture_token = self.turn_capture.token();
        const committed = if (capture_token) |token|
            child.commitTurnWithCaptures(prepared, self.runtime.languageSnapshot(), token)
        else
            child.commitTurn(prepared, self.runtime.languageSnapshot());
        committed catch |err| return commitFailed(child, work_id, "commit", err);
        self.turn_capture.committed(capture_token);
        self.runtime.commitPreparedHistoryEntry(self.alloc, prepared);
        prepared_owned = false;
    }

    pub fn commitContextCompaction(
        self: *TurnContext,
        summary: types.CompactedSummaryHistoryTurn,
        active_prefix: ?types.AssistantHistoryTurn,
        retained_from: ?types.ContextHistoryCut,
    ) !void {
        // The child's own agent compacts a hosted run's session.
        const child = self.child orelse return error.SessionCommitFailed;
        var prefix: ?types.HistoryTurn = if (active_prefix) |value|
            try session.dupeHistoryTurn(self.alloc, .{ .assistant = value })
        else
            null;
        defer if (prefix) |value| session.freeHistoryTurn(self.alloc, value);
        if (prefix) |*value| {
            try session.copyWorkIdToTurn(self.alloc, value, self.active_work_id orelse return error.InvalidWorkId);
        }
        const prepared = try session.prepareCompactedHistory(self.alloc, self.runtime.agent.history.items, summary, retained_from orelse .{ .turns = history_range.rawHistoryTurnCount(self.runtime.agent.history.items) });
        errdefer types.freeHistoryTurnSlice(self.alloc, prepared);
        // The active prefix reaches the log with the turn's commit.
        try child.commitCompaction(summary, prefix != null, retained_from);
        self.runtime.commitCompactedHistory(self.alloc, prepared);
    }
};

/// A v2 child's turn that did not reach its log is dropped; the trace names
/// the cause the commit error hides.
fn commitFailed(child: *session_adapter.Session, work_id: []const u8, stage: []const u8, err: anyerror) CommitError {
    debug_trace.logf("subagent", "child turn dropped child_id={s} work_id={s} stage={s} err={s}", .{ child.id(), work_id, stage, @errorName(err) });
    return if (err == error.OutOfMemory) error.OutOfMemory else error.SessionCommitFailed;
}

pub fn failureDiagnosticValue(code: []const u8, detail: []const u8) types.ModelFailureDiagnostic {
    const max_bytes = types.ModelFailureDiagnostic.max_bytes;
    const prefix = text_utils.utf8PrefixByBytes(code, max_bytes);
    var detail_buffer: [max_bytes]u8 = undefined;
    const safe_detail = if (text_utils.isTerminalSafe(detail))
        text_utils.cutOutsideLinks(detail_buffer[0..max_bytes -| prefix.len -| 2], detail)
    else
        "";
    if (safe_detail.len == 0) return types.ModelFailureDiagnostic.init(prefix);
    var buffer: [max_bytes]u8 = undefined;
    const text = buffer[0 .. prefix.len + 2 + safe_detail.len];
    @memcpy(text[0..prefix.len], prefix);
    @memcpy(text[prefix.len..][0..2], ": ");
    @memcpy(text[prefix.len + 2 ..], safe_detail);
    return types.ModelFailureDiagnostic.init(text);
}

test "subagent failure capture is bounded and keeps the first cause without allocation" {
    var turn: TurnContext = undefined;
    turn.failure_diagnostic = null;
    turn.setFailureDiagnostic("agent_turn_failed", "SessionCommitFailed");
    turn.setFailureDiagnostic("cleanup", "OutOfMemory");
    const retained = turn.failureDiagnostic().?;
    turn.failure_diagnostic = null;
    try std.testing.expectEqualStrings("agent_turn_failed: SessionCommitFailed", retained.view());
    const long = failureDiagnosticValue("stage", text_utils.repeat("界", 200));
    try std.testing.expect(long.view().len <= types.ModelFailureDiagnostic.max_bytes);
    try std.testing.expect(std.unicode.utf8ValidateSlice(long.view()));
    const unsafe = failureDiagnosticValue("provider_http_error", "unsafe\x1b[31m");
    try std.testing.expectEqualStrings("provider_http_error", unsafe.view());
}

test "a subagent failure diagnostic leaves out a link that its cut would split" {
    const filler = text_utils.repeat("x", 200);
    const detail = filler ++ " https://platform.openai.com/settings/organization/status-and-access then retry.";
    const diagnostic = failureDiagnosticValue("provider_http_error", detail);
    try std.testing.expectEqualStrings("provider_http_error: " ++ filler ++ "...", diagnostic.view());
}

test "a subagent's tool calls are decided against its admission, whichever engine runs its turn" {
    // Hiding a tool from the model does not stop a call to it. This shared
    // decision is what refuses any tool the host does not grant, for the
    // subagent engine and for child agents alike. `subagent` is decided like
    // any other tool the host grants.
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(alloc, &.{ "read_file", "subagent" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const store = parent.stateStore();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-one"),
        .message = try alloc.dupe(u8, "review"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try registry.appendPersistent(alloc, "authority-child", "worker", "", work);
    try store.save(alloc, registry);
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };

    // The decision's authority borrows its allocator, as the agent runtime's
    // per-action arena does.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const Case = struct { name: []const u8, available: bool };
    for ([_]Case{
        .{ .name = "subagent", .available = true },
        .{ .name = "write_file", .available = false },
        .{ .name = "read_file", .available = true },
    }) |case| {
        const resolved = try resolveLiveToolActionFor(
            &resolver,
            "authority-child",
            null,
            arena.allocator(),
            .{ .id = "call-1", .name = case.name, .arguments_json = "{}" },
            home,
            "",
            .none,
        );
        errdefer std.debug.print("tool {s}: decision {s}\n", .{ case.name, @tagName(resolved.decision) });
        try std.testing.expectEqual(case.available, resolved.decision != .unavailable);
        try std.testing.expectEqual(types.PermissionMode.ask, resolved.authority.permission_mode);
    }
    try std.testing.expectError(
        error.ChildNotAttached,
        resolveLiveToolActionFor(&resolver, "missing-child", null, arena.allocator(), .{ .id = "call-2", .name = "read_file", .arguments_json = "{}" }, home, "", .none),
    );
}

test "resolveLiveToolActionFor distinguishes subagent shell run from interact and stop" {
    const alloc = std.testing.allocator;
    const Host = struct {
        var current_rules: []types.PermissionRule = &.{};
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{"shell"}, &.{}, .{ .rules = current_rules }, &.{}) catch
                return error.OutOfMemory;
        }
    };
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    const home = parent.home;
    const store = parent.stateStore();
    {
        var lock = store.acquireLock();
        defer lock.release();
        var registry = try store.load(alloc);
        defer registry.deinit(alloc);
        var work = child_state.ActiveWork{
            .id = try alloc.dupe(u8, "work-1"),
            .message = try alloc.dupe(u8, "run shell"),
            .permission_mode = .ask,
            .created_at_ms = 1,
        };
        defer work.deinit(alloc);
        try registry.appendPersistent(alloc, "shell-child", "worker", "", work);
        try store.save(alloc, registry);
    }
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    var rules_allow_term_deny_cmd = [_]types.PermissionRule{
        .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .allow },
        .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .deny },
    };
    Host.current_rules = &rules_allow_term_deny_cmd;
    const run_target = try arena.allocator().print("{s}::echo hi", .{home});
    const run_denied = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-run", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" },
        home,
        run_target,
        .command_cwd,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.deny, run_denied.decision);
    const interact_allowed = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-int", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"s1\",\"chars\":\"x\\n\"}" },
        home,
        "",
        .none,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.allow, interact_allowed.decision);
    const stop_allowed = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-stop", .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"s1\"}" },
        home,
        "",
        .none,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.allow, stop_allowed.decision);

    var rules_deny_term_allow_cmd = [_]types.PermissionRule{
        .{ .permission = @constCast("terminal"), .pattern = @constCast("*"), .action = .deny },
        .{ .permission = @constCast("run_command"), .pattern = @constCast("*"), .action = .allow },
    };
    Host.current_rules = &rules_deny_term_allow_cmd;
    const run_allowed = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-run-2", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" },
        home,
        run_target,
        .command_cwd,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.allow, run_allowed.decision);
    const interact_denied = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-int-2", .name = "shell", .arguments_json = "{\"action\":\"interact\",\"session_id\":\"s1\",\"chars\":\"x\\n\"}" },
        home,
        "",
        .none,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.deny, interact_denied.decision);
    const stop_denied = try resolveLiveToolActionFor(
        &resolver,
        "shell-child",
        null,
        arena.allocator(),
        .{ .id = "c-stop-2", .name = "shell", .arguments_json = "{\"action\":\"stop\",\"session_id\":\"s1\"}" },
        home,
        "",
        .none,
    );
    try std.testing.expectEqual(runtime_deps.LiveToolAuthorityDecision.deny, stop_denied.decision);
}

test "a request whose note cannot be posted is refused at once and withdrawn" {
    const alloc = std.testing.allocator;
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{ "read_file", "shell" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "task"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var approvals = approval_registry_mod.Registry{ .alloc = alloc };
    defer approvals.deinit();
    const Route = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            response: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            var owned = response;
            owned.deinit();
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    const Phase = struct {
        fn apply(_: *anyopaque, _: []const u8, _: []const u8, _: child_state.Phase) anyerror!void {}
    };
    const NoNote = struct {
        fn note(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            return false;
        }
    };
    var context: u8 = 0;
    var turn = TurnContext{
        .alloc = alloc,
        .runtime = undefined,
        .managed_executions = undefined,
        .child = null,
        .child_id = "child-1",
        .active_work_id = "work-1",
        .approval_registry = &approvals,
        .approval_worker_route = .{
            .context = &context,
            .submit_fn = Route.submit,
            .cancel_fn = Route.cancel,
            .pin_fn = Route.pin,
            .release_fn = Route.release,
        },
        .live_authority = &resolver,
        .phase_context = &context,
        .phase_fn = Phase.apply,
        .approval_note_context = &context,
        .approval_note_fn = NoNote.note,
    };

    var response = try turn.permissionPrompter().request(
        alloc,
        .{ .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        null,
        null,
    );
    defer response.deinit();
    // The worker's request was cleared before it waited, and the binding is
    // gone, so the parent's answer can never find a request nobody was told of.
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
    try std.testing.expect(std.mem.find(u8, response.feedback.?, "could not tell your parent") != null);
    try std.testing.expect((try approvals.firstPendingForChild(alloc, "child-1")) == null);
}

test "a request the registry cannot hold is refused with its own reason" {
    const alloc = std.testing.allocator;
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{"shell"}, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "task"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var approvals = approval_registry_mod.Registry{ .alloc = alloc };
    defer approvals.deinit();
    const Route = struct {
        fn submit(
            _: *anyopaque,
            _: u64,
            response: permission_request.OwnedPermissionResponse,
            _: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            var owned = response;
            owned.deinit();
            return .accepted;
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    const Phase = struct {
        fn apply(_: *anyopaque, _: []const u8, _: []const u8, _: child_state.Phase) anyerror!void {}
    };
    var context: u8 = 0;
    const route = approval_registry_mod.WorkerRoute{
        .context = &context,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    // `max_pending` is 64: fill it so the next registration cannot be held.
    var slot: [16]u8 = undefined;
    for (0..approval_registry_mod.max_pending) |index| {
        const id = try std.mem.print(&slot, "fill-{d}", .{index});
        try approvals.registerTool(id, "child-fill", parent.parent.id(), "work", .{ .id = index + 1, .label = "fill" }, .{ .id = "call-fill", .name = "shell", .arguments_json = "{}" }, &.{}, route, 1);
    }
    var turn = TurnContext{
        .alloc = alloc,
        .runtime = undefined,
        .managed_executions = undefined,
        .child = null,
        .child_id = "child-1",
        .active_work_id = "work-1",
        .approval_registry = &approvals,
        .approval_worker_route = route,
        .live_authority = &resolver,
        .phase_context = &context,
        .phase_fn = Phase.apply,
    };

    var response = try turn.permissionPrompter().request(
        alloc,
        .{ .label = "Allow?" },
        .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
        null,
        null,
    );
    defer response.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
    try std.testing.expect(std.mem.find(u8, response.feedback.?, "could not hold this request") != null);
}

test "a request is not counted as noted while its note is being posted" {
    const alloc = std.testing.allocator;
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{ "read_file", "shell" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "task"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var approvals = approval_registry_mod.Registry{ .alloc = alloc };
    defer approvals.deinit();
    const Route = struct {
        fn submit(
            raw: *anyopaque,
            request_id: u64,
            response: permission_request.OwnedPermissionResponse,
            commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            // The answer reaches the turn's own worker, which is what wakes it.
            const worker: *worker_runtime.WorkerRuntime = @ptrCast(@alignCast(raw));
            return worker.submitPermissionResponseAfterCommit(request_id, response, commit);
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    const Phase = struct {
        fn apply(_: *anyopaque, _: []const u8, _: []const u8, _: child_state.Phase) anyerror!void {}
    };
    // The note reads the registry from inside its own post, before the mark.
    // `allPendingNoted` takes only the registry mutex, which the observer does
    // not hold, so this cannot deadlock.
    const Posting = struct {
        approvals: *approval_registry_mod.Registry,
        root_id: []const u8,
        noted_while_posting: ?bool = null,

        fn note(raw: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.noted_while_posting = self.approvals.allPendingNoted(self.root_id);
            return true;
        }
    };
    var note_context = Posting{ .approvals = &approvals, .root_id = parent.parent.id() };
    var context: u8 = 0;
    var turn = TurnContext{
        .alloc = alloc,
        .runtime = undefined,
        .managed_executions = undefined,
        .child = null,
        .child_id = "child-1",
        .active_work_id = "work-1",
        .approval_registry = &approvals,
        .live_authority = &resolver,
        .phase_context = &context,
        .phase_fn = Phase.apply,
        .approval_note_context = &note_context,
        .approval_note_fn = Posting.note,
    };
    // The route answers through the turn's own worker, so the request wakes.
    turn.approval_worker_route = .{
        .context = &turn.worker,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };

    // The request waits for its answer, so it runs on its own thread, as it
    // does on the subagent's.
    const Runner = struct {
        fn run(prompter: permission_prompter.Prompter, out: *?permission_request.OwnedPermissionResponse, done: *std.Io.Event) void {
            out.* = prompter.request(
                std.testing.allocator,
                .{ .label = "Allow?" },
                .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
                null,
                null,
            ) catch null;
            done.set(io_mod.getIo());
        }
    };
    // An answer is accepted only while the worker runs a turn.
    _ = turn.worker.beginDirectProcessing(1);
    defer turn.worker.finishProcessing();
    var response: ?permission_request.OwnedPermissionResponse = null;
    var done: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ turn.permissionPrompter(), &response, &done });

    // Once the note returned, its mark is visible to the fallback.
    var marked_seen = false;
    var attempts: usize = 0;
    while (attempts < 500) : (attempts += 1) {
        if (approvals.allPendingNoted(parent.parent.id())) {
            marked_seen = true;
            break;
        }
        io_mod.sleep(10 * std.time.ns_per_ms);
    }
    var pending = (try approvals.firstPendingForChild(alloc, "child-1")) orelse {
        thread.join();
        return error.TestUnexpectedResult;
    };
    defer pending.deinit(alloc);
    _ = try approvals.resolve(pending.request_id, pending.child_id, .once, null, io_mod.milliTimestamp());
    done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } }) catch {
        thread.join();
        return error.Timeout;
    };
    thread.join();

    var answered = response orelse return error.TestUnexpectedResult;
    defer answered.deinit();
    // The note's post never saw its own request counted as noted.
    try std.testing.expectEqual(false, note_context.noted_while_posting.?);
    try std.testing.expect(marked_seen);
    try std.testing.expectEqual(types.ToolPermissionDecision.once, answered.decision);
}

test "a refused stop answer ends a child's permission wait with the reason" {
    const alloc = std.testing.allocator;
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{ "read_file", "shell" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
    };
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer child_registry.deinit(alloc);
    var work = child_state.ActiveWork{
        .id = try alloc.dupe(u8, "work-1"),
        .message = try alloc.dupe(u8, "task"),
        .permission_mode = .ask,
        .created_at_ms = 1,
    };
    defer work.deinit(alloc);
    try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
    try parent.stateStore().save(alloc, child_registry);
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .resolve_fn = Host.resolve },
    };
    var approvals = approval_registry_mod.Registry{ .alloc = alloc };
    defer approvals.deinit();
    const Route = struct {
        fn submit(
            raw: *anyopaque,
            request_id: u64,
            response: permission_request.OwnedPermissionResponse,
            commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            const worker: *worker_runtime.WorkerRuntime = @ptrCast(@alignCast(raw));
            return worker.submitPermissionResponseAfterCommit(request_id, response, commit);
        }

        fn cancel(_: *anyopaque) void {}

        fn pin(_: *anyopaque) bool {
            return true;
        }

        fn release(_: *anyopaque) void {}
    };
    const Phase = struct {
        fn apply(_: *anyopaque, _: []const u8, _: []const u8, _: child_state.Phase) anyerror!void {}
    };
    // The note signals that the request is registered, so the refusal below
    // meets it without polling.
    const Note = struct {
        registered: *std.Io.Event,

        fn post(raw: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.registered.set(io_mod.getIo());
            return true;
        }
    };
    var context: u8 = 0;
    var registered: std.Io.Event = .unset;
    var note = Note{ .registered = &registered };
    var turn = TurnContext{
        .alloc = alloc,
        .runtime = undefined,
        .managed_executions = undefined,
        .child = null,
        .child_id = "child-1",
        .active_work_id = "work-1",
        .approval_registry = &approvals,
        .live_authority = &resolver,
        .phase_context = &context,
        .phase_fn = Phase.apply,
        .approval_note_context = &note,
        .approval_note_fn = Note.post,
    };
    turn.approval_worker_route = .{
        .context = &turn.worker,
        .submit_fn = Route.submit,
        .cancel_fn = Route.cancel,
        .pin_fn = Route.pin,
        .release_fn = Route.release,
    };
    _ = turn.worker.beginDirectProcessing(1);
    defer turn.worker.finishProcessing();

    const Runner = struct {
        fn run(prompter: permission_prompter.Prompter, out: *?permission_request.OwnedPermissionResponse, done: *std.Io.Event) void {
            out.* = prompter.request(
                std.testing.allocator,
                .{ .label = "Allow?" },
                .{ .id = "call-1", .name = "shell", .arguments_json = "{}" },
                null,
                null,
            ) catch null;
            done.set(io_mod.getIo());
        }
    };
    var response: ?permission_request.OwnedPermissionResponse = null;
    var done: std.Io.Event = .unset;
    const thread = try std.Thread.spawn(.{}, Runner.run, .{ turn.permissionPrompter(), &response, &done });
    registered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
        thread.join();
        return error.Timeout;
    };

    const refused = approvals.refuseChild("child-1", "Your parent stopped you before answering this request. Do not retry it.");
    try std.testing.expectEqual(@as(usize, 1), refused.accepted);
    done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
        thread.join();
        return error.Timeout;
    };
    thread.join();

    var answered = response orelse return error.TestUnexpectedResult;
    defer answered.deinit();
    try std.testing.expectEqual(types.ToolPermissionDecision.deny, answered.decision);
    try std.testing.expect(std.mem.find(u8, answered.feedback.?, "Your parent stopped you before answering this request") != null);
}

test "subagent approval resets phase to running after answer and after note failure" {
    const alloc = std.testing.allocator;
    const Host = struct {
        fn resolve(_: ?*anyopaque, a: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(a, &.{"shell"}, &.{}, .{}, &.{}) catch return error.OutOfMemory;
        }
    };
    const Route = struct {
        fn submit(
            raw: *anyopaque,
            request_id: u64,
            response: permission_request.OwnedPermissionResponse,
            commit: ?worker_runtime.WorkerRuntime.PermissionCommit,
        ) worker_runtime.WorkerRuntime.PermissionCommitError!worker_runtime.PermissionSubmissionResult {
            const worker: *worker_runtime.WorkerRuntime = @ptrCast(@alignCast(raw));
            return worker.submitPermissionResponseAfterCommit(request_id, response, commit);
        }
        fn cancel(_: *anyopaque) void {}
        fn pin(_: *anyopaque) bool {
            return true;
        }
        fn release(_: *anyopaque) void {}
    };
    const PhaseLog = struct {
        last: child_state.Phase = .running,
        count: usize = 0,
        fn apply(raw: *anyopaque, _: []const u8, _: []const u8, phase: child_state.Phase) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.last = phase;
            self.count += 1;
        }
    };
    const Note = struct {
        allow_post: bool,
        registered: ?*std.Io.Event = null,
        fn post(raw: *anyopaque, _: []const u8, _: []const u8, _: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.registered) |ev| ev.set(io_mod.getIo());
            return self.allow_post;
        }
    };

    // Case 1: note fails to post -> denied, withdrawn, phase returns to running.
    {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer child_registry.deinit(alloc);
        var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "task"), .permission_mode = .ask, .created_at_ms = 1 };
        defer work.deinit(alloc);
        try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
        try parent.stateStore().save(alloc, child_registry);
        var resolver = authority_mod.Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve } };
        var approvals = approval_registry_mod.Registry{ .alloc = alloc };
        defer approvals.deinit();
        var phase_log = PhaseLog{};
        var note = Note{ .allow_post = false };
        var turn = TurnContext{
            .alloc = alloc,
            .runtime = undefined,
            .managed_executions = undefined,
            .child = null,
            .child_id = "child-1",
            .active_work_id = "work-1",
            .approval_registry = &approvals,
            .live_authority = &resolver,
            .phase_context = &phase_log,
            .phase_fn = PhaseLog.apply,
            .approval_note_context = &note,
            .approval_note_fn = Note.post,
        };
        turn.approval_worker_route = .{ .context = &turn.worker, .submit_fn = Route.submit, .cancel_fn = Route.cancel, .pin_fn = Route.pin, .release_fn = Route.release };
        _ = turn.worker.beginDirectProcessing(1);
        defer turn.worker.finishProcessing();

        var response = try turn.permissionPrompter().request(alloc, .{ .label = "Allow?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null);
        defer response.deinit();
        try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
        try std.testing.expectEqual(child_state.Phase.running, phase_log.last);
        try std.testing.expectEqual(@as(usize, 2), phase_log.count);
        try std.testing.expect((try approvals.firstPendingForChild(alloc, "child-1")) == null);
    }

    // Case 2: answered directly on worker (e.g. user on child screen) -> withdrawn, phase returns to running.
    {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer child_registry.deinit(alloc);
        var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "task"), .permission_mode = .ask, .created_at_ms = 1 };
        defer work.deinit(alloc);
        try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
        try parent.stateStore().save(alloc, child_registry);
        var resolver = authority_mod.Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve } };
        var approvals = approval_registry_mod.Registry{ .alloc = alloc };
        defer approvals.deinit();
        var phase_log = PhaseLog{};
        var registered: std.Io.Event = .unset;
        var note = Note{ .allow_post = true, .registered = &registered };
        var turn = TurnContext{
            .alloc = alloc,
            .runtime = undefined,
            .managed_executions = undefined,
            .child = null,
            .child_id = "child-1",
            .active_work_id = "work-1",
            .approval_registry = &approvals,
            .live_authority = &resolver,
            .phase_context = &phase_log,
            .phase_fn = PhaseLog.apply,
            .approval_note_context = &note,
            .approval_note_fn = Note.post,
        };
        turn.approval_worker_route = .{ .context = &turn.worker, .submit_fn = Route.submit, .cancel_fn = Route.cancel, .pin_fn = Route.pin, .release_fn = Route.release };
        _ = turn.worker.beginDirectProcessing(1);
        defer turn.worker.finishProcessing();

        const Runner = struct {
            fn run(prompter: permission_prompter.Prompter, out: *?permission_request.OwnedPermissionResponse, done: *std.Io.Event) void {
                out.* = prompter.request(std.testing.allocator, .{ .label = "Allow?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null) catch null;
                done.set(io_mod.getIo());
            }
        };
        var response: ?permission_request.OwnedPermissionResponse = null;
        var done: std.Io.Event = .unset;
        const thread = try std.Thread.spawn(.{}, Runner.run, .{ turn.permissionPrompter(), &response, &done });
        registered.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
            turn.worker.requestCancel();
            thread.join();
            return error.Timeout;
        };
        const req_id = turn.worker.awaitedPermissionRequestId() orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(worker_runtime.PermissionSubmissionResult.accepted, turn.worker.submitPermissionResponse(req_id, permission_request.OwnedPermissionResponse.init(alloc, .once, null)));
        done.waitTimeout(io_mod.getIo(), .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {
            turn.worker.requestCancel();
            thread.join();
            return error.Timeout;
        };
        thread.join();
        var answered = response orelse return error.TestUnexpectedResult;
        defer answered.deinit();
        try std.testing.expectEqual(types.ToolPermissionDecision.once, answered.decision);
        try std.testing.expectEqual(child_state.Phase.running, phase_log.last);
        try std.testing.expectEqual(@as(usize, 2), phase_log.count);
        try std.testing.expect((try approvals.firstPendingForChild(alloc, "child-1")) == null);
    }

    // Case 3: StaleWork returned on exit (turn already ended) is ignored without failing.
    {
        var parent: child_state.TestParent = undefined;
        try parent.init(alloc);
        defer parent.deinit();
        var child_registry = try child_state.Registry.init(alloc, parent.parent.id());
        defer child_registry.deinit(alloc);
        var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "task"), .permission_mode = .ask, .created_at_ms = 1 };
        defer work.deinit(alloc);
        try child_registry.appendPersistent(alloc, "child-1", "worker", "", work);
        try parent.stateStore().save(alloc, child_registry);
        var resolver = authority_mod.Resolver{ .children = &parent.children, .root_id = parent.parent.id(), .host = .{ .resolve_fn = Host.resolve } };
        var approvals = approval_registry_mod.Registry{ .alloc = alloc };
        defer approvals.deinit();
        const StaleOnReset = struct {
            resets: usize = 0,
            fn apply(raw: *anyopaque, _: []const u8, _: []const u8, phase: child_state.Phase) anyerror!void {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (phase == .running) {
                    self.resets += 1;
                    return error.StaleWork;
                }
            }
        };
        var stale = StaleOnReset{};
        var note = Note{ .allow_post = false };
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        _ = worker.beginDirectProcessing(2);
        defer worker.finishProcessing();
        var response = try TurnContext.requestRoutedPermission(.{
            .alloc = alloc,
            .worker = &worker,
            .live_authority = &resolver,
            .approval_registry = &approvals,
            .worker_route = .{ .context = &worker, .submit_fn = Route.submit, .cancel_fn = Route.cancel, .pin_fn = Route.pin, .release_fn = Route.release },
            .child_id = "child-1",
            .work_id = "work-1",
            .phase_context = &stale,
            .phase_fn = StaleOnReset.apply,
            .approval_note_context = &note,
            .approval_note_fn = Note.post,
        }, alloc, .{ .label = "Allow?" }, .{ .id = "call-1", .name = "shell", .arguments_json = "{}" }, null, null);
        defer response.deinit();
        try std.testing.expectEqual(types.ToolPermissionDecision.deny, response.decision);
        try std.testing.expectEqual(@as(usize, 1), stale.resets);
    }
}

test "a subagent's approval offer records the shell epoch it was made under" {
    shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    defer shell_snapshot.resetProcessOwnerForTest(shell_snapshot.real_capture_fn);
    shell_snapshot.processOwner().markDirty(.user_reload);

    const grant = offeredChildGrant("run_command", "npm test");
    try std.testing.expectEqual(@as(u64, 1), grant.shell_epoch);
    try std.testing.expectEqualStrings("npm test", grant.target_path);
}

test "a child's live permission mode is read without a leak and follows its parent, its screen, and a typed turn" {
    const Host = struct {
        fn resolve(_: ?*anyopaque, alloc: Allocator, _: []const u8) authority_mod.HostResolveError!authority_mod.HostAuthority {
            return authority_mod.HostAuthority.capture(alloc, &.{ "read_file", "write_file" }, &.{}, .{}, &.{}) catch
                return error.OutOfMemory;
        }
        fn parentMode(context: ?*anyopaque, _: Allocator, _: []const u8) ?types.PermissionMode {
            const mode: *const ?types.PermissionMode = @ptrCast(@alignCast(context.?));
            return mode.*;
        }
    };
    // std.testing.allocator, so a snapshot the lookup left behind fails the test.
    const alloc = std.testing.allocator;
    var parent: child_state.TestParent = undefined;
    try parent.init(alloc);
    defer parent.deinit();
    var registry = try child_state.Registry.init(alloc, parent.parent.id());
    defer registry.deinit(alloc);
    var work = child_state.ActiveWork{ .id = try alloc.dupe(u8, "work-1"), .message = try alloc.dupe(u8, "look"), .permission_mode = .ask, .created_at_ms = 1 };
    defer work.deinit(alloc);
    try registry.appendOneOff(alloc, "child", work);
    try parent.stateStore().save(alloc, registry);

    var parent_mode: ?types.PermissionMode = .auto;
    var resolver = authority_mod.Resolver{
        .children = &parent.children,
        .root_id = parent.parent.id(),
        .host = .{ .context = &parent_mode, .resolve_fn = Host.resolve, .parent_permission_mode_fn = Host.parentMode },
    };

    try std.testing.expectEqual(types.PermissionMode.auto, try livePermissionModeFor(&resolver, "child", null, alloc));
    // Where the host can't say the parent's mode, a typed turn keeps the user's
    // and the work keeps the mode it was sent under.
    parent_mode = null;
    try std.testing.expectEqual(types.PermissionMode.yolo, try livePermissionModeFor(&resolver, "child", .yolo, alloc));
    try std.testing.expectEqual(types.PermissionMode.ask, try livePermissionModeFor(&resolver, "child", null, alloc));
    try std.testing.expectError(error.ChildNotAttached, livePermissionModeFor(&resolver, "missing", null, alloc));
}

test "approval label includes target path or MCP tool and never appends raw shell command" {
    var buf: [1024]u8 = undefined;
    const file_req: permission_request.PermissionRequest = .{
        .label = "file_mutation",
        .file = .{
            .kind = .write,
            .intent = .mutation,
            .preview = .{ .path = "test.txt", .lines = &.{}, .additions = 0, .deletions = 0, .truncated = false },
            .scope = .workspace_files,
        },
    };
    try std.testing.expectEqualStrings("write_file: test.txt", TurnContext.formatApprovalLabel(&buf, file_req, "write_file"));
    try std.testing.expectEqualStrings("write_file: test.txt", TurnContext.formatApprovalLabel(&buf, file_req, ""));

    // Real shell requests carry a canonical header in `command`; keep `request.label` so
    // the command is neither duplicated nor truncated raw before masking.
    const long_secret: [300]u8 = @splat('Z');
    const canonical = "# shell.run profile=user shell=/bin/zsh\ncurl -s https://exampleuser:" ++ long_secret ++ "@example.com";
    const shell_req: permission_request.PermissionRequest = .{
        .label = "shell.run curl -s https://exampleuser:" ++ long_secret ++ "@example.com",
        .command = canonical,
    };
    const formatted_shell = TurnContext.formatApprovalLabel(&buf, shell_req, "shell");
    try std.testing.expectEqualStrings(shell_req.label, formatted_shell);
    try std.testing.expect(std.mem.find(u8, formatted_shell, "# shell.run profile=") == null);

    // Passing the full un-truncated label to live_metrics.storeLabel masks the password.
    var masked_buf: [@import("live_metrics.zig").max_label_bytes]u8 = undefined;
    const masked = masked_buf[0..@import("live_metrics.zig").storeLabel(&masked_buf, formatted_shell)];
    try std.testing.expect(std.mem.find(u8, masked, "ZZZZZZZZ") == null);

    const mcp_req: permission_request.PermissionRequest = .{ .label = "mcp", .mcp_tool = .{ .server = "linear", .tool = "get_issue" } };
    try std.testing.expectEqualStrings("linear/get_issue", TurnContext.formatApprovalLabel(&buf, mcp_req, "mcp"));

    // Overflow falls back to request.label instead of truncating raw bytes before masking.
    var tiny: [10]u8 = undefined;
    try std.testing.expectEqualStrings("file_mutation", TurnContext.formatApprovalLabel(&tiny, file_req, "write_file"));
}
