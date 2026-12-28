const std = @import("std");
const builtin = @import("builtin");
const session_notices = @import("../session/session.zig");
const agents = @import("../agents/agents.zig");
const monitor_supported = @import("../monitor/monitor.zig").supported;
const turn_marks = @import("../session/turn_marks.zig");
const question_ui = @import("../../ui/footer/question_ui.zig");
const credentials = @import("../auth/credentials.zig");
const activity_status = @import("../output/activity_status.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const turn_clock = @import("../output/turn_clock.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const app_hooks_runtime = @import("app_hooks_runtime.zig");
const token_pass_runtime = @import("token_pass_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_render_runtime = @import("app_render_runtime.zig");
const app_commands = @import("app_commands.zig");
const authoritative_start_test_controls = @import("authoritative_start_test_controls.zig");
const personal_shortcut_runtime = @import("personal_shortcut_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const loop_trace = @import("../shared/loop_trace.zig");
const diff_mod = @import("../output/diff.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const io_mod = @import("../shared/io.zig");
const permission_request = @import("../permissions/permission_request.zig");
const text_utils = @import("../shared/text_utils.zig");
const shared_theme = @import("../shared/theme.zig");
const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const full_transcript_metadata = @import("../output/full_transcript_metadata.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const own_draft = @import("../input/own_draft.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const ui_render = @import("../../ui/render.zig");
const activity_runtime = @import("../output/activity_runtime.zig");
const worker_status = @import("../output/worker_status.zig");
const core_input_runtime = @import("../input/runtime.zig");
const composer_stash = @import("../input/composer_stash.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const interaction_state = @import("../../ui/footer/interaction_state.zig");
const render_request = @import("../../ui/render_request.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");
const program_status = @import("../../ui/terminal/program_status.zig");
const terminal_progress = @import("../../ui/terminal/terminal_progress.zig");
const approval_ui = @import("../../ui/footer/approval_ui.zig");

const WorkerEvent = worker_runtime.WorkerEvent;
const HeadSegmentScan = worker_runtime.HeadSegmentScan;
const HeadSegmentProgress = worker_runtime.HeadSegmentProgress;

pub const AuthoritativeStartHold = authoritative_start_test_controls.Hold;

/// How long one interactive drain applies worker events before it lets the
/// loop read keys and paint. Late in a long session an event costs several
/// milliseconds, and hundreds can be queued at once. Every slice costs a
/// frame, so a shorter budget makes the whole turn slower.
pub const interactive_drain_budget_ns: i128 = 32 * std.time.ns_per_ms;

/// What one agent's drain may apply in a loop pass.
pub const DrainAllowance = union(enum) {
    /// Events until this many nanoseconds pass; the first is always applied.
    budget_ns: i128,
    /// Only events whose cost estimate fits in this many nanoseconds, the
    /// first one too: an agent the pass does not guarantee an event.
    fitting_ns: i128,
    /// No event this pass; the queue waits for a later one.
    none,
};

/// One loop pass's drain budget, shared by every agent the pass ticks, so N
/// busy subagents cannot hold keys N times longer than one. The agent on
/// screen and one hidden agent, which the caller rotates from pass to pass,
/// still apply one event after it is spent, so no agent's queue stalls.
/// Every other agent applies only events that fit in what is left, so N
/// hidden agents cannot each start a costly event just before the deadline.
pub const DrainPass = struct {
    deadline_ns: i128,
    screen_key: usize,
    guaranteed_key: ?usize,

    pub fn begin(now_ns: i128, budget_ns: i128, screen_key: usize, guaranteed_key: ?usize) DrainPass {
        return .{ .deadline_ns = now_ns + budget_ns, .screen_key = screen_key, .guaranteed_key = guaranteed_key };
    }

    pub fn allowanceFor(self: DrainPass, now_ns: i128, agent_key: usize) DrainAllowance {
        const left_ns = self.deadline_ns - now_ns;
        const guaranteed = agent_key == self.screen_key or agent_key == self.guaranteed_key;
        if (guaranteed) return .{ .budget_ns = @max(left_ns, 0) };
        if (left_ns > 0) return .{ .fitting_ns = left_ns };
        return .none;
    }
};

/// What each kind of worker event recently cost a drain, so a drain starts
/// an event only when the budget it has left covers it. A tool's end or a
/// command's end can take tens of milliseconds, and one that starts just
/// before the deadline holds the keys that much past it. Each estimate is a
/// decaying maximum: a higher cost replaces it at once, and each lower one
/// takes an eighth off, so a rare spike stops counting after a few events.
pub const EventCosts = struct {
    ns: [kind_count]i128 = @splat(0),

    const Kind = std.meta.Tag(WorkerEvent);
    const kind_count = @typeInfo(Kind).@"enum".field_names.len;
    /// Each lower cost takes this fraction of the estimate off.
    const decay_divisor: i128 = 8;

    fn estimate(self: *const EventCosts, kind: Kind) i128 {
        return self.ns[@backingInt(kind)];
    }

    /// A negative cost is a step back of the real clock, not a measurement.
    fn observe(self: *EventCosts, kind: Kind, cost_ns: i128) void {
        if (cost_ns < 0) return;
        const slot = &self.ns[@backingInt(kind)];
        slot.* = @max(cost_ns, slot.* - @divTrunc(slot.*, decay_divisor));
    }
};

/// Whether a drain with `deadline_ns` starts, at `now_ns`, an event expected
/// to cost `estimate_ns`. A drain with no deadline starts every event.
fn eventFitsBudget(now_ns: i128, deadline_ns: ?i128, estimate_ns: i128) bool {
    const deadline = deadline_ns orelse return true;
    return now_ns + estimate_ns < deadline;
}

test "an event starts only while the budget left covers its estimate" {
    try std.testing.expect(eventFitsBudget(0, null, std.math.maxInt(i64)));
    try std.testing.expect(eventFitsBudget(100, 200, 99));
    try std.testing.expect(!eventFitsBudget(100, 200, 100));
    try std.testing.expect(!eventFitsBudget(200, 200, 0));
}

test "an event cost estimate takes a new high at once and decays by an eighth" {
    var costs: EventCosts = .{};
    const kind: EventCosts.Kind = .command_output_complete;
    costs.observe(kind, 800);
    try std.testing.expectEqual(@as(i128, 800), costs.estimate(kind));
    costs.observe(kind, 10);
    try std.testing.expectEqual(@as(i128, 700), costs.estimate(kind));
    costs.observe(kind, 900);
    try std.testing.expectEqual(@as(i128, 900), costs.estimate(kind));
    try std.testing.expectEqual(@as(i128, 0), costs.estimate(.command_output));
}

test "an event cost measured across a backward clock step leaves the estimate" {
    var costs: EventCosts = .{};
    const kind: EventCosts.Kind = .command_output_complete;
    costs.observe(kind, 800);
    costs.observe(kind, -5);
    try std.testing.expectEqual(@as(i128, 800), costs.estimate(kind));
}

/// The hidden agent whose drain a pass guarantees: one of the `waiting_count`
/// hidden agents with queued events, a different one each pass in turn.
pub fn guaranteedDrainIndex(waiting_count: usize, pass_number: u64) ?usize {
    if (waiting_count == 0) return null;
    return @intCast(pass_number % waiting_count);
}

test "a drain pass shares one budget and still lets the screen and one hidden agent apply an event" {
    const pass = DrainPass.begin(1_000, 32, 7, 9);
    try std.testing.expectEqual(DrainAllowance{ .budget_ns = 22 }, pass.allowanceFor(1_010, 7));
    try std.testing.expectEqual(DrainAllowance{ .fitting_ns = 22 }, pass.allowanceFor(1_010, 8));
    try std.testing.expectEqual(DrainAllowance{ .budget_ns = 0 }, pass.allowanceFor(1_032, 7));
    try std.testing.expectEqual(DrainAllowance{ .budget_ns = 0 }, pass.allowanceFor(1_040, 9));
    try std.testing.expectEqual(DrainAllowance.none, pass.allowanceFor(1_032, 8));
    const no_guarantee = DrainPass.begin(0, 0, 7, null);
    try std.testing.expectEqual(DrainAllowance.none, no_guarantee.allowanceFor(0, 8));
}

test "the guaranteed hidden drain visits every waiting agent in turn" {
    try std.testing.expectEqual(@as(?usize, null), guaranteedDrainIndex(0, 5));
    var seen: [3]bool = @splat(false);
    for (0..3) |pass| seen[guaranteedDrainIndex(3, pass).?] = true;
    try std.testing.expect(seen[0] and seen[1] and seen[2]);
}
const InputRuntime = core_input_runtime.Runtime;

const CancelledEventAdmission = enum {
    admit,
    drop,
    defer_until_closure,
};

const reset_style = ui_render.reset_style;

test {
    _ = activity_runtime;
}

fn discardTable(_: *anyopaque, table: assistant_presentation.TablePayload) !void {
    var owned = table;
    owned.deinit(std.heap.c_allocator);
}

fn discardCodeBlock(_: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
    var owned = block;
    owned.deinit(std.heap.c_allocator);
}

fn discardThematicRule(_: *anyopaque) !void {}
fn discardPicker(_: *anyopaque) !void {}
fn discardAssistantTail(_: *anyopaque, update: assistant_presentation.AssistantTailUpdate, _: i128) !void {
    update.deinit(std.heap.c_allocator);
}
fn discardContextCompaction(_: *anyopaque, _: worker_runtime.ContextCompaction) !void {}
fn discardCredentialRefresh(_: *anyopaque, _: credentials.Credential) !CredentialEvent {
    return .taken;
}

/// What the app did with a worker's refreshed credential event.
pub const CredentialEvent = enum {
    /// The selection took it, or the request that refreshed it sends it
    /// alone.
    taken,
    /// The event is stale: the person signed out or chose another authority
    /// since the worker read the selection, so the selection stays as the
    /// person left it.
    dropped,
};
fn holdNoModelCall(_: *anyopaque, _: types.ModelCallRecord) !bool {
    return false;
}

/// A retained delivery owns its own payload; a settled delivery acknowledges history.
pub const HistoryDelivery = union(enum) {
    retained,
    commit_failed: anyerror,
    settled: assistant_pacer.FinishResult,
};

pub const WorkerEventHandlers = struct {
    ctx: *anyopaque,
    tool_lifecycle: activity_runtime.LifecyclePresenter,
    write_user_prompt: *const fn (*anyopaque, types.UserTurn) anyerror!void,
    write_user_prompt_with_skill_bindings: ?*const fn (*anyopaque, types.UserTurn, []const worker_runtime.SkillBinding, []const worker_runtime.SkillDisplaySpan) anyerror!void = null,
    append_text: *const fn (*anyopaque, []const u8) anyerror!void,
    append_restart_notice: ?*const fn (*anyopaque, []const u8) anyerror!void = null,
    append_table: *const fn (*anyopaque, assistant_presentation.TablePayload) anyerror!void = discardTable,
    append_code_block: *const fn (*anyopaque, assistant_presentation.CodeBlockPayload) anyerror!void = discardCodeBlock,
    append_thematic_rule: *const fn (*anyopaque) anyerror!void = discardThematicRule,
    append_assistant_tail: *const fn (*anyopaque, assistant_presentation.AssistantTailUpdate, i128) anyerror!void = discardAssistantTail,
    drain_assistant_text: *const fn (*anyopaque) anyerror!AssistantTextDrainResult,
    /// Holds a call's Ctrl+O line until the paced text before it is shown;
    /// false when nothing is pending and the line is written now.
    hold_model_call: *const fn (*anyopaque, types.ModelCallRecord) anyerror!bool = holdNoModelCall,
    open_model_picker: *const fn (*anyopaque) anyerror!void,
    open_google_api_key_picker: *const fn (*anyopaque) anyerror!void = discardPicker,
    open_provider_picker: *const fn (*anyopaque) anyerror!void = discardPicker,
    semantic_notice: *const fn (*anyopaque, types.SemanticNotice) anyerror!void,
    credential_refreshed: *const fn (*anyopaque, credentials.Credential) anyerror!CredentialEvent = discardCredentialRefresh,
    command_output: *const fn (*anyopaque, ?types.ToolLifecycleId, command_output_content.Stream, []const u8) anyerror!void,
    command_output_complete: *const fn (*anyopaque, ?types.ToolLifecycleId) anyerror!void,
    diff_block: *const fn (*anyopaque, diff_mod.DiffEntryPayload) anyerror!void,
    context_compaction: worker_runtime.ContextCompactionHandler = discardContextCompaction,
    append_history_turn: *const fn (*anyopaque, types.FinishedPrompt) anyerror!HistoryDelivery,
    session_grant: *const fn (*anyopaque, types.PermissionGrant) anyerror!void,
    error_text: *const fn (*anyopaque, types.SemanticNotice) anyerror!void,
};

pub const AssistantTextDrainResult = enum {
    drained,
    blocked,
};

/// Writes the full-only notice for a terminal route recovery outcome, which
/// keeps the failure in Ctrl+O where it happened. The recovery module's
/// statuses live only in the status row and refresh every second, so they
/// are never recorded.
fn recordRouteRecoveryNotice(app: anytype, status: types.RouteRecoveryStatus) !void {
    if (status.fromModule() or status.kind == .recovered or status.kind == .failed) return;
    var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer body.deinit();
    try writeRouteRecoveryBody(&body.writer, status);
    try app.writeDomainNotice(.{
        .topic = "recovery",
        .tone = routeRecoveryNoticeTone(status),
        .body = body.written(),
        .visibility = .full_only,
    }, true);
}

/// One settled model call as the full-only notice Ctrl+O shows where it
/// happened (`full_transcript_metadata.modelCallTone`). `of_stopped_turn`
/// says that the call is of the turn the person stopped, whose `Cancelled`
/// line fx already wrote (`types.SemanticNotice.of_stopped_turn`).
pub fn writeModelCallNotice(
    ctx: *anyopaque,
    write: *const fn (*anyopaque, types.SemanticNotice) anyerror!void,
    record: types.ModelCallRecord,
    of_stopped_turn: bool,
) !void {
    var body: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
    defer body.deinit();
    try full_transcript_metadata.writeModelCallText(&body.writer, record);
    try write(ctx, .{
        .topic = full_transcript_metadata.model_call_topic,
        .tone = full_transcript_metadata.modelCallTone(record),
        .body = body.written(),
        .visibility = .full_only,
        // The line can show well after the call settled, once fx knows
        // what came of it; it keeps the call's time, as a resume shows it.
        .at_ms = record.at_ms,
        .of_stopped_turn = of_stopped_turn,
    });
}

fn routeRecoveryNoticeTone(status: types.RouteRecoveryStatus) types.NoticeTone {
    return switch (status.tone()) {
        .live => .neutral,
        .warning => .warning,
        .success => .success,
        .danger => .@"error",
    };
}

/// Pure formatter for the recovery record body: footer label, then the
/// structured facts the label cannot carry.
fn writeRouteRecoveryBody(
    writer: *std.Io.Writer,
    status: types.RouteRecoveryStatus,
) !void {
    var label_buf: [types.RouteRecoveryStatus.label_max_bytes]u8 = undefined;
    try writer.writeAll(status.label(&label_buf));
    try writer.print("\nkind: {s}", .{@tagName(status.kind)});
    if (status.cause) |cause| try writer.print(" · cause: {s}", .{@tagName(cause)});
    if (status.attempt > 0) try writer.print(" · attempt: {d}", .{status.attempt});
    if (status.diagnostic) |diagnostic| {
        try writer.print(" · diagnostic: {s}", .{diagnostic.view()});
    }
}

/// Identifies a shown route recovery status without its countdown text or
/// free-form diagnostic, so 1 s countdown ticks do not spam `/trace` (RULES D9, RULES S3).
const RouteRecoveryStatusKey = struct {
    kind: types.RouteRecoveryStatus.Kind,
    attempt: usize,
    failure: @FieldType(types.RouteRecoveryStatus, "failure"),
    cause: ?types.ModelRecoveryCause,
    need: @FieldType(types.RouteRecoveryStatus, "need"),

    fn from(status: types.RouteRecoveryStatus) RouteRecoveryStatusKey {
        return .{
            .kind = status.kind,
            .attempt = status.attempt,
            .failure = status.failure,
            .cause = status.cause,
            .need = status.need,
        };
    }

    fn fromState(state: *const worker_status.State) ?RouteRecoveryStatusKey {
        return switch (state.*) {
            .route_recovery => |*current| from(current.status),
            .none, .api => null,
        };
    }

    fn eql(a: RouteRecoveryStatusKey, b: RouteRecoveryStatusKey) bool {
        return a.kind == b.kind and a.attempt == b.attempt and a.failure == b.failure and a.cause == b.cause and a.need == b.need;
    }

    fn causeLabel(self: RouteRecoveryStatusKey) ?[]const u8 {
        if (self.failure) |failure| return @tagName(failure);
        if (self.cause) |cause| return @tagName(cause);
        if (self.need) |need| return @tagName(need);
        return null;
    }
};

fn recordRouteRecoveryStatusEvent(prev_key: ?RouteRecoveryStatusKey, status: types.RouteRecoveryStatus) void {
    const next_key = RouteRecoveryStatusKey.from(status);
    if (prev_key) |prev| if (prev.eql(next_key)) return;
    const kind = @tagName(next_key.kind);
    if (next_key.causeLabel()) |cause| {
        if (next_key.attempt > 0) {
            diagnostics.recordRenderEvent(.status, "{s} attempt={d} cause={s}", .{ kind, next_key.attempt, cause });
        } else {
            diagnostics.recordRenderEvent(.status, "{s} cause={s}", .{ kind, cause });
        }
    } else if (next_key.attempt > 0) {
        diagnostics.recordRenderEvent(.status, "{s} attempt={d}", .{ kind, next_key.attempt });
    } else {
        diagnostics.recordRenderEvent(.status, "{s}", .{kind});
    }
}

test "shutdown settles queued finishes once without double-saving a pacer-deferred presentation" {
    const session_runtime = @import("../session/session.zig");
    const session_adapter = @import("../session/session_adapter.zig");
    const ShutdownApp = struct {
        alloc: std.mem.Allocator,
        pacer: assistant_pacer.AssistantPacer = .{},
        main_agent: struct {
            total_input_tokens: u64 = 7,
            total_output_tokens: u64 = 11,
            session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
            session_persistence: app_session_runtime.Persistence = .{},
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const Ownership = struct {
        references: usize = 0,
        transfers: usize = 0,

        fn retain(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.references += 1;
        }
        fn release(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.references -= 1;
        }
        fn transfer(raw: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.transfers += 1;
        }
        fn handle(self: *@This()) types.SnapshotFileOwnership {
            return .{ .ctx = self, .retain_fn = retain, .release_fn = release, .transfer_fn = transfer };
        }
    };
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |pacer_owned| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        var app: ShutdownApp = .{ .alloc = alloc };
        defer app.agent().session.deinit(alloc);
        defer app.agent().session_persistence.deinit(alloc);
        defer app.agent().worker.deinit(std.heap.c_allocator);
        defer app.pacer.deinit(alloc);
        _ = try app.agent().session_persistence.adoptStore(alloc, try session_adapter.Store.open(alloc, root));
        var model = "test-model".*;
        app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, app.agent().session_persistence.v2_store.?, root, .app, .{
            .preferences = .{ .model = &model, .effort = .auto, .fast_mode = false },
            .language = .literal("en"),
            .permission_state = .{},
        });

        var ownership: Ownership = .{};
        const summary: types.TurnSummary = .{ .token_progress = .{ .input_tokens = 7, .output_tokens = 11 } };
        const finished: types.FinishedPrompt = .{
            .turn = .{ .interrupted = .{
                .user = .{ .text = @constCast("cancel this response") },
                .assistant = @constCast("partial response"),
                .terminal_reason = .failed,
            } },
            .summary = summary,
            .terminal_outcome = .interrupted,
            .snapshot_file_ownership = ownership.handle(),
        };
        if (pacer_owned) {
            try app_session_runtime.Runtime(ShutdownApp).appendFinishedPrompt(&app, (&app).agent(), finished);
            try app.pacer.enqueue(alloc, "unrendered tail");
            try std.testing.expect(app.pacer.deferFinish(assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished)));
            try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
        } else {
            try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &finished });
        }
        // Shutdown drains queued worker finishes without double-saving a turn
        // whose presentation remained deferred in the pacer. Neither a begin nor
        // a presentation event may invoke UI or admit another prompt.
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("later prompt") } });
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("do not render") } });
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("later prompt") },
            .assistant = @constCast("later answer"),
        } } } });
        app.agent().worker.requestShutdown();
        app_session_runtime.Runtime(ShutdownApp).recordShutdownFailure((&app).agent(), error.PreviousSessionSaveFailed);
        try std.testing.expectEqual(@as(usize, if (pacer_owned) 1 else 0), app.agent().session.historyLen());

        try Runtime(ShutdownApp).settleFinishedPromptsForShutdown(&app, (&app).agent());
        try Runtime(ShutdownApp).settleFinishedPromptsForShutdown(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 2), app.agent().session.historyLen());
        try std.testing.expectEqual(@as(usize, 1), ownership.transfers);
        try std.testing.expectEqual(@as(usize, 0), ownership.references);
        try std.testing.expectEqual(@as(usize, 0), app.agent().worker.worker_events.pending().len);
        try std.testing.expectEqual(pacer_owned, app.pacer.deferred_presentation != null);
        // Close the session before reloading so only what it saved can pass.
        const id = try alloc.dupe(u8, app.agent().session_persistence.v2.?.id());
        defer alloc.free(id);
        app.agent().session_persistence.v2.?.close();
        app.agent().session_persistence.v2 = null;
        const resumed = try session_adapter.Session.resumeSession(alloc, app.agent().session_persistence.v2_store.?, .{ .id = id }, root, .app);
        defer resumed.close();
        var loaded = try resumed.restore(alloc);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), loaded.history.len);
        try std.testing.expectEqualStrings("partial response", loaded.history[0].interrupted.assistant.?);
        try std.testing.expectEqualDeep(summary, types.historyTurnSummary(loaded.history[0]).?);
        try std.testing.expectEqualStrings("later answer", loaded.history[1].assistant.assistant);
    }
}

const DetachedWorkerEventBatch = struct {
    alloc: std.mem.Allocator,
    events: std.ArrayList(WorkerEvent),
    next_unvisited: usize,
    /// The drain's scan of the turn segment of the event it handles.
    segment: SegmentScan,

    fn init(
        alloc: std.mem.Allocator,
        events: std.ArrayList(WorkerEvent),
    ) DetachedWorkerEventBatch {
        return .{
            .alloc = alloc,
            .events = events,
            .next_unvisited = 0,
            .segment = SegmentScan.fresh(0),
        };
    }

    /// A drain's batch: the taken events from their start, and the scan of
    /// the segment the first of them continues, carried on from an earlier
    /// drain when it gave them back.
    fn fromTake(alloc: std.mem.Allocator, taken: worker_runtime.WorkerEventBatch) DetachedWorkerEventBatch {
        const segment = if (taken.head_segment) |progress|
            SegmentScan.carried(progress, taken.start)
        else
            SegmentScan.fresh(taken.start);
        return .{
            .alloc = alloc,
            .events = taken.events,
            .next_unvisited = taken.start,
            .segment = segment.advance(taken.events.items),
        };
    }

    fn claim(self: *DetachedWorkerEventBatch) ?WorkerEvent {
        if (self.next_unvisited >= self.events.items.len) return null;
        const event = self.events.items[self.next_unvisited];
        self.next_unvisited += 1;
        return event;
    }

    fn claimedAndRemaining(self: *const DetachedWorkerEventBatch) []const WorkerEvent {
        std.debug.assert(self.next_unvisited > 0);
        return self.events.items[self.next_unvisited - 1 ..];
    }

    /// Gives the claimed event and the rest back to `worker`, with the scan
    /// the next drain continues. On error the batch still owns them.
    fn giveBack(self: *DetachedWorkerEventBatch, worker: anytype, budget_stop: bool) !void {
        const claimed = self.next_unvisited - 1;
        try worker.giveBackEvents(self.alloc, self.events, claimed, .{
            .head_segment = self.segment.progressFrom(claimed, budget_stop, startsSegment(self.events.items[claimed])),
            .budget_stop = budget_stop,
        });
        self.events = .empty;
        self.next_unvisited = 0;
    }

    /// Starts the scan of the segment the claimed event begins.
    fn startSegmentAtClaimed(self: *DetachedWorkerEventBatch) void {
        self.segment = SegmentScan.fresh(self.next_unvisited - 1).advance(self.events.items);
    }

    fn deinit(self: *DetachedWorkerEventBatch) void {
        while (self.next_unvisited < self.events.items.len) : (self.next_unvisited += 1) {
            debug_trace.logf("worker", "undelivered worker event discarded kind={s}", .{@tagName(self.events.items[self.next_unvisited])});
            worker_runtime.freeWorkerEvent(self.alloc, self.events.items[self.next_unvisited]);
        }
        self.events.deinit(self.alloc);
        self.* = undefined;
    }
};

fn batchContainsTerminalClosure(
    events: []const WorkerEvent,
    id: types.ToolLifecycleId,
) bool {
    for (events) |event| {
        const lifecycle = switch (event) {
            .tool_lifecycle => |value| value,
            else => continue,
        };
        switch (lifecycle.*) {
            .terminal => |terminal| {
                if (terminal.id.eql(id)) return true;
            },
            .turn_finished => |finished| {
                if (finished.turn_id == id.turn_id) return true;
            },
            .provisional, .authoritative_started, .progress, .command_status => {},
        }
    }
    return false;
}

/// A drain's scan of one turn segment: its state, the batch index it read
/// up to, whether it reached the segment's end, and the batch index it began
/// at when it began fresh in this batch. A scan is a fold, so where the drain
/// stands in the segment does not change it, and a give-back carries it to
/// the next drain, which reads only the events after `end`
/// (`tests/tla/worker_queue/WorkerQueue.tla` BoundedScan, SameDecisions).
const SegmentScan = struct {
    state: HeadSegmentScan,
    end: usize,
    complete: bool,
    origin: ?usize,

    fn fresh(origin: usize) SegmentScan {
        return .{ .state = .fresh, .end = origin, .complete = false, .origin = origin };
    }

    fn carried(progress: HeadSegmentProgress, head: usize) SegmentScan {
        return .{
            .state = progress.scan,
            .end = head + progress.scanned,
            .complete = progress.complete,
            .origin = if (progress.starts_at_head) head else null,
        };
    }

    /// Reads `events` from `end` on, stopping where the next prompt begins.
    fn advance(self: SegmentScan, events: []const WorkerEvent) SegmentScan {
        var next = self;
        while (!next.complete and next.end < events.len) {
            const event = events[next.end];
            if (next.origin != next.end and startsSegment(event)) {
                next.complete = true;
                break;
            }
            next.state = scanSegmentEvent(next.state, event);
            next.end += 1;
            if (next.state == .settled) next.complete = true;
        }
        return next;
    }

    /// What a give-back at batch index `head` hands the next drain: a time
    /// budget carries the scan inside a segment, and at the drain's first
    /// event, where the scan began; a blocked event carries it only when the
    /// scan began at that event, which is the fresh scan the next drain would
    /// make. Otherwise the next drain scans fresh.
    fn progressFrom(self: SegmentScan, head: usize, budget_stop: bool, head_starts_segment: bool) ?HeadSegmentProgress {
        const starts_at_head = self.origin == head;
        if (budget_stop and head_starts_segment and !starts_at_head) return null;
        if (!budget_stop and !starts_at_head) return null;
        std.debug.assert(self.complete or self.end >= head);
        return .{
            .scan = self.state,
            .scanned = self.end -| head,
            .complete = self.complete,
            .starts_at_head = starts_at_head,
        };
    }
};

/// Whether `event` begins a new prompt, and so a new segment.
fn startsSegment(event: WorkerEvent) bool {
    return switch (event) {
        .begin_prompt, .begin_prompt_with_skill_bindings, .begin_presented_prompt, .begin_resumed_prompt, .begin_continued_prompt => true,
        else => false,
    };
}

/// Events a segment scan has read, in test builds, so a test can check that
/// a drain reads each event of a long turn a fixed number of times.
var segment_scan_steps_for_test: usize = 0;

fn scanSegmentEvent(state: HeadSegmentScan, event: WorkerEvent) HeadSegmentScan {
    if (builtin.is_test) segment_scan_steps_for_test += 1;
    if (state == .settled) return state;
    return switch (event) {
        .begin_presented_prompt => |id| .{ .turn = id },
        .begin_resumed_prompt, .begin_continued_prompt => |started| .{ .turn = started.turn_id },
        .turn_phase_update => |phase| .{ .turn = phase.turn_id },
        .tool_lifecycle => |lifecycle| switch (lifecycle.*) {
            .turn_finished => |finished| .{ .settled = finished.outcome == .interrupted },
            .provisional => |value| .{ .turn = value.id.turn_id },
            .authoritative_started => |value| .{ .turn = value.id.turn_id },
            .progress => |value| .{ .turn = value.id.turn_id },
            .command_status => |value| .{ .turn = value.id.turn_id },
            .terminal => |value| .{ .turn = value.id.turn_id },
        },
        else => state,
    };
}

fn segmentInterrupted(state: HeadSegmentScan, cancelled_turn_id: ?u64) bool {
    return switch (state) {
        .settled => |interrupted| interrupted,
        .turn => |turn_id| {
            const cancelled = cancelled_turn_id orelse return false;
            return turn_id == null or turn_id.? == cancelled;
        },
    };
}

const CancelNotice = agents.CancelNotice;

/// Gives the cancel slot to `notice`, for the turn the person just
/// cancelled. A notice of an earlier turn that is still in the slot is
/// never dropped: it waits below the later turn (`parkEarlierCancelNotice`).
/// A press that cancelled no turn has no notice, so it never reaches here
/// (`tests/tla/turn_cancel/TurnCancel.tla` HeldNoticesSettle).
/// Only the tests take a notice this way: theirs have no line, so a notice
/// it keeps nowhere has no pin to release (`takeCancelNoticeOnScreen`).
fn takeCancelNotice(agent: anytype, notice: CancelNotice) void {
    if (agent.cancel_notice) |earlier| {
        std.debug.assert(earlier.line == 0);
        if (earlier.turn != notice.turn) _ = parkEarlierCancelNotice(agent, earlier, notice.turn.id());
    }
    agent.cancel_notice = notice;
}

/// `takeCancelNotice` on the screen `app` shows: a notice that it keeps
/// nowhere, as one the full list of earlier notices refuses, never settles,
/// so its pinned line is released and keeps saying "Cancelling…". The slot
/// keeps that notice until the release returns, so a release that fails
/// leaves both notices as they were. Every caller has `agent` on the
/// screen: the keys reach the agent on screen, a lent question's answer
/// visits its subagent, and the inbox's commands run on main's screen
/// (`app_control_runtime` `applyCommand`). Off the screen, the release
/// would change nothing and the slot would still go to the new notice, the
/// person's latest cancel, so the earlier line would keep its pin with no
/// notice left to release it.
pub fn takeCancelNoticeOnScreen(app: anytype, agent: anytype, notice: CancelNotice) !void {
    if (agent.cancel_notice) |earlier| {
        const kept = earlier.turn != notice.turn and parkEarlierCancelNotice(agent, earlier, notice.turn.id());
        const same_line = earlier.turn == notice.turn and earlier.line == notice.line;
        if (!kept and !same_line) _ = try releaseCancelLine(app, agent, earlier);
    }
    agent.cancel_notice = notice;
}

/// Whether `agent`'s transcript is the one on `app`'s screen. A cancel
/// notice's line belongs to the screen that showed it, so every settle and
/// release of a pinned cancel line asks this first: another agent's
/// transcript is on the screen otherwise. This agent's own waits unchanged
/// in its screen slot until its view or a visit puts it back, so a caller
/// that keeps its notice tries again then.
fn cancelLineOnScreen(app: anytype, agent: anytype, notice: CancelNotice, action: []const u8) bool {
    if (agents.screenAgentOf(app) == agent) return true;
    debug_trace.logf("interrupt", "cancel notice {s} off screen turn_id={d} shown_on={s} reason=view_on_another_agent", .{ action, notice.turn.id(), @tagName(notice.shown_on) });
    return false;
}

/// Releases the pinned line of `notice`, which will never settle it, and
/// returns whether its line is free of the pin now: false while another
/// agent is on the screen (`cancelLineOnScreen`).
fn releaseCancelLine(app: anytype, agent: anytype, notice: CancelNotice) !bool {
    if (notice.line == 0) return true;
    if (!cancelLineOnScreen(app, agent, notice, "release")) return false;
    if (comptime @hasDecl(@TypeOf(app.shell), "releasePinnedLine")) try app.shell.releasePinnedLine(app.alloc, notice.line);
    return true;
}

/// Moves `notice`, of a turn a later turn began after, out of the cancel
/// slot: the later turn's rows and lines follow its own, so it never says
/// "Cancelled" on them, but below them once its turn is final
/// (`tests/tla/turn_cancel/TurnCancel.tla` NoticeOffLaterRows). Every such
/// notice waits there until it settles (NoticeKept), as many as the turn
/// marks' ring holds.
/// False when it keeps the notice nowhere.
/// `after` is the later turn whose begin moved it there.
fn parkEarlierCancelNotice(agent: anytype, notice: CancelNotice, after: u64) bool {
    var parked = notice;
    parked.parked_after = after;
    if (comptime !@hasField(@TypeOf(agent.*), "closing_cancel_notices")) {
        debug_trace.logf("interrupt", "cancel notice left as cancelling turn_id={d} reason=later_turn_began", .{notice.turn.id()});
        return false;
    }
    if (!agent.closing_cancel_notices.park(parked)) {
        debug_trace.logf("interrupt", "cancel notice left as cancelling turn_id={d} reason=too_many_notices_wait", .{notice.turn.id()});
        return false;
    }
    debug_trace.logf("interrupt", "cancel notice waits below a later turn turn_id={d}", .{notice.turn.id()});
    return true;
}

fn testNotice(turn_id: u64, shown_on: @FieldType(CancelNotice, "shown_on")) CancelNotice {
    return .{ .turn = agents.NoticeTurn.of(turn_id).?, .shown_on = shown_on };
}

test "a cancel takes the slot and every earlier turn's notice waits below the later turns (D108)" {
    var agent: struct { cancel_notice: ?CancelNotice = null, closing_cancel_notices: agents.ClosingCancelNotices = .{} } = .{};
    agent.cancel_notice = testNotice(40, .line);
    takeCancelNotice(&agent, testNotice(41, .line));
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 40), agent.closing_cancel_notices.slice()[0].turn.id());
    try std.testing.expectEqual(@as(u64, 41), agent.cancel_notice.?.turn.id());

    // Turn 41's notice waits below turn 42 beside turn 40's, and neither is
    // replaced (`tests/tla/turn_cancel/TurnCancel.tla` NoticeKept).
    takeCancelNotice(&agent, testNotice(42, .line));
    try std.testing.expectEqual(@as(usize, 2), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 40), agent.closing_cancel_notices.slice()[0].turn.id());
    try std.testing.expectEqual(@as(u64, 41), agent.closing_cancel_notices.slice()[1].turn.id());
    try std.testing.expectEqual(@as(u64, 42), agent.cancel_notice.?.turn.id());

    // A second press for the same turn keeps that turn's notice.
    takeCancelNotice(&agent, testNotice(42, .tool_rows));
    try std.testing.expectEqual(@as(usize, 2), agent.closing_cancel_notices.len);
    try std.testing.expect(agent.cancel_notice.?.shown_on == .tool_rows);
}

test "earlier notices wait below the later turns as many as the turn marks' ring holds" {
    var agent: struct { cancel_notice: ?CancelNotice = null, closing_cancel_notices: agents.ClosingCancelNotices = .{} } = .{};
    for (1..turn_marks.capacity + 2) |turn| takeCancelNotice(&agent, testNotice(turn, .line));
    try std.testing.expectEqual(@as(usize, turn_marks.capacity), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(u64, 1), agent.closing_cancel_notices.slice()[0].turn.id());
    try std.testing.expectEqual(@as(u64, turn_marks.capacity + 1), agent.cancel_notice.?.turn.id());
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        fn releasingCancelledHeld(agent: *const AppAgent) bool {
            if (comptime !@hasField(AppAgent, "releasing_cancelled_held_assistant")) return false;
            return agent.releasing_cancelled_held_assistant;
        }

        fn setReleasingCancelledHeld(agent: *AppAgent, active: bool) void {
            if (comptime !@hasField(AppAgent, "releasing_cancelled_held_assistant")) return;
            agent.releasing_cancelled_held_assistant = active;
        }

        fn cancelledHeldTargetLine(agent: *const AppAgent) u32 {
            if (comptime @hasField(AppAgent, "cancel_line_entry_id")) {
                if (agent.cancel_line_entry_id != 0) return agent.cancel_line_entry_id;
            }
            if (comptime !@hasField(AppAgent, "cancel_notice")) return 0;
            const notice = agent.cancel_notice orelse return 0;
            return if (notice.shown_on == .line) notice.line else 0;
        }

        fn insertCancelledHeldText(app: *App, agent: *const AppAgent, text: []const u8) !bool {
            if (!releasingCancelledHeld(agent)) return false;
            if (comptime !@hasDecl(@TypeOf(app.shell), "insertAssistantTextBeforePinnedLine")) return false;
            const line = cancelledHeldTargetLine(agent);
            if (line == 0) return false;
            return app.shell.insertAssistantTextBeforePinnedLine(app.alloc, line, text);
        }

        fn insertCancelledHeldTable(app: *App, agent: *const AppAgent, table: assistant_presentation.TablePayload) !bool {
            if (!releasingCancelledHeld(agent)) return false;
            if (comptime !@hasDecl(@TypeOf(app.shell), "insertAssistantTableBeforePinnedLine")) return false;
            const line = cancelledHeldTargetLine(agent);
            if (line == 0) return false;
            var owned = try table.clone(app.alloc);
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            const inserted = try app.shell.insertAssistantTableBeforePinnedLine(app.alloc, line, owned);
            if (!inserted) {
                owned.deinit(app.alloc);
                handed_off = true;
                return false;
            }
            handed_off = true;
            return true;
        }

        fn insertCancelledHeldCodeBlock(app: *App, agent: *const AppAgent, block: assistant_presentation.CodeBlockPayload) !bool {
            if (!releasingCancelledHeld(agent)) return false;
            if (comptime !@hasDecl(@TypeOf(app.shell), "insertAssistantCodeBlockBeforePinnedLine")) return false;
            const line = cancelledHeldTargetLine(agent);
            if (line == 0) return false;
            var owned = try block.clone(app.alloc);
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            const inserted = try app.shell.insertAssistantCodeBlockBeforePinnedLine(app.alloc, line, owned);
            if (!inserted) {
                owned.deinit(app.alloc);
                handed_off = true;
                return false;
            }
            handed_off = true;
            return true;
        }

        fn insertCancelledHeldThematicRule(app: *App, agent: *const AppAgent) !bool {
            if (!releasingCancelledHeld(agent)) return false;
            if (comptime !@hasDecl(@TypeOf(app.shell), "insertAssistantThematicRuleBeforePinnedLine")) return false;
            const line = cancelledHeldTargetLine(agent);
            if (line == 0) return false;
            return app.shell.insertAssistantThematicRuleBeforePinnedLine(app.alloc, line);
        }

        fn cancelledToolStartAdmission(
            presenter: activity_runtime.LifecyclePresenter,
            id: types.ToolLifecycleId,
            batch_events: []const WorkerEvent,
        ) CancelledEventAdmission {
            if (batchContainsTerminalClosure(batch_events, id)) return .admit;
            if (id.turn_id <= presenter.snapshot().finalized_turn_watermark) return .drop;
            return .defer_until_closure;
        }

        fn cancelledEventAdmission(
            presenter: activity_runtime.LifecyclePresenter,
            event: WorkerEvent,
            batch_events: []const WorkerEvent,
        ) CancelledEventAdmission {
            return switch (event) {
                .assistant_presentation => |presentation| switch (presentation) {
                    .cancelled_held_begin, .cancelled_held_end => .admit,
                    else => .drop,
                },
                .open_model_picker,
                .open_google_api_key_picker,
                .open_provider_picker,
                .semantic_notice,
                .command_output,
                .turn_token_update,
                .turn_phase_update,
                .turn_held_block_update,
                .diff_block,
                => .drop,
                .route_recovery_status => .drop,
                // A stopped turn's calls still show where they happened.
                .model_call => .admit,
                // The session already left the turn out, so the prompt is
                // the person's alone, also after a cancel. The turn keeps a
                // copied prompt, so a copy after a failure is dropped.
                .prompt_given_back => |given| if (given.copy == .after_failure) .drop else .admit,
                // The check stands for the turns after a stopped one.
                .launch_effort_settled => .admit,
                .command_output_complete => |lifecycle_id| if (cancelledCommandCompletionMatches(presenter, lifecycle_id))
                    .admit
                else
                    .drop,
                .tool_lifecycle => |lifecycle| switch (lifecycle.*) {
                    .provisional => |started| cancelledToolStartAdmission(presenter, started.id, batch_events),
                    .authoritative_started => |started| cancelledToolStartAdmission(presenter, started.id, batch_events),
                    .progress, .command_status => .drop,
                    .terminal => |terminal| if (presenter.record(terminal.id) == null)
                        .drop
                    else
                        .admit,
                    .turn_finished => .admit,
                },
                .begin_prompt,
                .begin_prompt_with_skill_bindings,
                .begin_presented_prompt,
                .begin_resumed_prompt,
                .begin_continued_prompt,
                .append_user_feedback,
                .append_agent_message,
                .notification,
                .question_requested,
                .clear_route_recovery_status,
                .child_failure,
                .provider_resolved,
                .api_status_text,
                .context_compaction,
                .credential_refreshed,
                .finish_prompt,
                .session_grant,
                .error_text,
                => .admit,
            };
        }

        fn cancelledCommandCompletionMatches(
            presenter: activity_runtime.LifecyclePresenter,
            lifecycle_id: ?types.ToolLifecycleId,
        ) bool {
            const id = lifecycle_id orelse return false;
            const record = presenter.record(id) orelse return false;
            return record.phase == .terminal and record.activity_kind == .command;
        }

        /// After the worker joins, persist queued finished turns without presenting output
        /// or admitting work. Any deferred presentation in the pacer belongs to a turn
        /// that was already committed at drain.
        pub fn settleFinishedPromptsForShutdown(app: *App, agent: *AppAgent) !void {
            var batch = DetachedWorkerEventBatch.init(
                std.heap.c_allocator,
                agent.worker.takeEvents(),
            );
            defer batch.deinit();
            while (batch.claim()) |event| {
                defer worker_runtime.freeWorkerEvent(batch.alloc, event);
                switch (event) {
                    .finish_prompt => |finished| {
                        app_hooks_runtime.Runtime(App).dropPrompt(app, finished.turn_id);
                        try persistFinishedPrompt(app, agent, finished.*);
                    },
                    else => debug_trace.logf("worker", "shutdown worker event dropped kind={s}", .{@tagName(event)}),
                }
            }
        }

        fn persistFinishedPrompt(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) !void {
            const appended = if (comptime agents.hasAgentField(App, "session"))
                app_session_runtime.Runtime(App).appendFinishedPrompt(app, agent, finished)
            else
                app.appendFinishedPrompt(finished);
            appended catch |err| {
                app_session_runtime.Runtime(App).recordShutdownFailure(agent, err);
                return err;
            };
        }

        /// Tells `agent`'s worker that a finished turn it pushed could not be
        /// saved, so its commit gate stops waiting for it
        /// (`WorkerRuntime.acknowledgeFinishDropped`), and a cancel of that
        /// turn learns its end is not in the log.
        pub fn acknowledgeDroppedFinish(agent: *AppAgent, finished: types.FinishedPrompt, reason: []const u8) void {
            noteTurnEnd(agent, finished.turn_id, false);
            if (comptime agents.hasAgentField(App, "worker") and
                @hasDecl(@TypeOf(agent.worker), "acknowledgeFinishDropped"))
            {
                agent.worker.acknowledgeFinishDropped(reason);
            }
        }

        /// Records that the main loop saved the end of turn `turn_id` in its
        /// session's log, or that a close held it back and writes the turn's
        /// cancel mark itself: no launch resumes the turn, so the cancel whose
        /// "Cancelling…" waits on it may say "Cancelled" (`finishCancelNotice`).
        /// An end that failed or was dropped records nothing.
        pub fn noteTurnEnd(agent: *AppAgent, turn_id: u64, saved: bool) void {
            if (comptime !@hasField(AppAgent, "worker") or !@hasField(@TypeOf(agent.worker), "turn_marks")) return;
            if (saved) agent.worker.turn_marks.noteFinal(turn_id);
        }

        /// Clears the pacer of `app`: pending presentation text, tail slots, held
        /// call lines, and any deferred presentation. History is already committed
        /// at drain, so clearing the pacer never drops an unsaved turn.
        pub fn clearPacer(app: *App, agent: *AppAgent, reason: []const u8) void {
            _ = agent;
            if (app.pacer.takeDeferredSaveFailure()) |failure| {
                app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, failure, reason);
            }
            app.pacer.clear(app.alloc);
        }

        fn preserveFinishedAfterDrainFailure(app: *App, agent: *AppAgent, batch: *DetachedWorkerEventBatch, may_persist: bool) void {
            var can_persist = may_persist;
            while (batch.claim()) |event| {
                defer worker_runtime.freeWorkerEvent(batch.alloc, event);
                switch (event) {
                    .finish_prompt => |finished| {
                        app_hooks_runtime.Runtime(App).dropPrompt(app, finished.turn_id);
                        if (can_persist) {
                            persistFinishedPrompt(app, agent, finished.*) catch {
                                can_persist = false;
                            };
                        } else {
                            debug_trace.logf("worker", "finished turn not persisted after earlier save failure", .{});
                            acknowledgeDroppedFinish(agent, finished.*, "not_persisted");
                        }
                    },
                    else => debug_trace.logf("worker", "presentation failure discarded worker event kind={s}", .{@tagName(event)}),
                }
            }
        }

        pub fn authorizeInteractiveAdmission(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasDecl(@TypeOf(agent.worker), "interactiveAdmissionSnapshot")) {
                switch (agent.worker.interactiveAdmissionSnapshot()) {
                    .open => return true,
                    .stopped => return false,
                    .finalization_failed => {
                        if (comptime @hasField(App, "should_exit")) {
                            app.should_exit = true;
                        }
                        return error.TurnFinalizationDeliveryFailed;
                    },
                }
            }
            return true;
        }

        pub fn syncQueuedPromptModel(agent: *AppAgent, model: []const u8) !void {
            try agent.worker.syncQueuedPromptModel(std.heap.c_allocator, model);
        }

        pub fn syncQueuedPromptPermissionSnapshot(agent: *AppAgent, snapshot: worker_runtime.PermissionSnapshot) void {
            agent.worker.syncQueuedPromptPermissionSnapshot(snapshot);
        }

        pub fn syncQueuedPromptPermissionState(
            app: *App,
            agent: *AppAgent,
            snapshot: worker_runtime.PermissionSnapshot,
        ) !void {
            const grants = try app_permission_runtime.Runtime(App).copyGrants(app, agent, std.heap.c_allocator);
            defer types.freePermissionGrantSlice(std.heap.c_allocator, grants);
            try agent.worker.syncQueuedPromptPermissionState(std.heap.c_allocator, grants, snapshot);
        }

        pub fn propagateHistoryTurn(app: *App, agent: *AppAgent, turn: types.HistoryTurn, max_history_turns: usize) !void {
            if (comptime @hasDecl(App, "propagateHistoryTurn")) {
                try app.propagateHistoryTurn(turn);
                return;
            }
            try agent.worker.propagateHistoryTurn(std.heap.c_allocator, turn, max_history_turns);
        }

        pub fn commitContextCompaction(
            agent: *AppAgent,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
            max_history_turns: usize,
        ) !void {
            if (comptime @hasDecl(@TypeOf(agent.worker), "commitContextCompaction")) {
                try agent.worker.commitContextCompaction(
                    std.heap.c_allocator,
                    summary,
                    active_prefix,
                    retained_from,
                    max_history_turns,
                );
                return;
            }
            return error.ContextCompactionPersistenceUnavailable;
        }

        pub fn propagateGrant(app: *App, agent: *AppAgent, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            if (comptime @hasDecl(App, "propagateGrant")) {
                try app.propagateGrant(tool_name, target_path, shell_epoch);
                return;
            }
            try app_permission_runtime.Runtime(App).allowAtOnce(app, agent, tool_name, target_path, shell_epoch);
            try agent.worker.propagateGrant(std.heap.c_allocator, tool_name, target_path, shell_epoch);
        }

        /// Shows the effort a turn settled for a launch `--effort`
        /// (`WorkerRuntime.settleLaunchEffort`) as the session's, unless the
        /// person chose an effort since. A launch effort that the model did
        /// not list is not tried again in the sessions this launch opens,
        /// also when it equals the effort the turn runs at, and no session
        /// keeps it; one the turn accepted is the session's choice, which it
        /// saves (`saveLaunchEffort`).
        fn applySettledLaunchEffort(app: *App, agent: *AppAgent, settled: model_capabilities.SettledLaunchEffort) void {
            if (comptime !agents.hasAgentField(App, "session_persistence") or !agents.hasAgentField(App, "effort")) return;
            const persistence = &agent.session_persistence;
            const launch = persistence.process_effort_override orelse return;
            // Only an app that saves sessions keeps the launch's choices.
            const keeps_choices = comptime @hasField(@TypeOf(persistence.*), "launch_choices");
            const choice: ?types.ReasoningEffort = if (comptime keeps_choices) persistence.launch_effort_choice else null;
            if (comptime keeps_choices) persistence.launch_effort_choice = null;
            if (settled.refused) persistence.process_effort_override = null;
            if (!agent.effort.eql(launch)) return;
            agent.effort = settled.effort;
            app.shell.render_requests.request(.footer);
            if (comptime keeps_choices) if (choice) |chosen| if (!settled.refused and chosen.eql(settled.effort)) {
                app_session_runtime.Runtime(App).saveLaunchEffort(app, agent, settled.effort);
            };
        }

        pub fn pushEvent(app: *App, agent: *AppAgent, event: WorkerEvent) !void {
            if (comptime @hasField(@TypeOf(agent.*), "worker")) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "setRecoverySignInWaiting")) {
                    switch (event) {
                        .route_recovery_status => |status| agent.worker.setRecoverySignInWaiting(status.kind == .need_user and status.need == .sign_in),
                        .clear_route_recovery_status => agent.worker.setRecoverySignInWaiting(false),
                        else => {},
                    }
                }
            }
            if (comptime @hasDecl(App, "pushWorkerEvent")) {
                const owned = try worker_runtime.dupeWorkerEvent(std.heap.c_allocator, event);
                errdefer worker_runtime.freeWorkerEvent(std.heap.c_allocator, owned);
                try app.pushWorkerEvent(owned);
                return;
            }
            try agent.worker.pushEvent(std.heap.c_allocator, event);
        }

        pub fn pushOwnedEvent(app: *App, agent: *AppAgent, event: WorkerEvent) !void {
            if (comptime @hasDecl(App, "pushWorkerEvent")) {
                try app.pushWorkerEvent(event);
                return;
            }
            try agent.worker.pushOwnedEvent(std.heap.c_allocator, event);
        }

        pub fn pushText(app: *App, agent: *AppAgent, text: []const u8) !void {
            if (comptime @hasDecl(App, "pushText")) {
                try app.pushText(agent, text);
            } else {
                try pushEvent(app, agent, .{ .assistant_presentation = .{
                    .text = @constCast(text),
                } });
            }
            debug_trace.eventf(
                "worker",
                "assistant_chunk_received",
                .{},
                "chunk_bytes={d}",
                .{text.len},
            );
        }

        pub fn pushTable(app: *App, agent: *AppAgent, table: assistant_presentation.TablePayload) !void {
            try pushEvent(app, agent, .{ .assistant_presentation = .{ .table = table } });
        }

        pub fn pushCodeBlock(app: *App, agent: *AppAgent, block: assistant_presentation.CodeBlockPayload) !void {
            try pushEvent(app, agent, .{ .assistant_presentation = .{ .code_block = block } });
        }

        pub fn pushThematicRule(app: *App, agent: *AppAgent) !void {
            try pushEvent(app, agent, .{ .assistant_presentation = .thematic_rule });
        }

        pub fn pushAssistantTail(app: *App, agent: *AppAgent, update: assistant_presentation.AssistantTailUpdate) !void {
            const queued_ns = io_mod.nanoTimestamp();
            if (update.mode == .replace) {
                try pushEvent(app, agent, .{ .assistant_presentation = .{ .assistant_tail = .{
                    .events = update.events,
                    .queued_ns = queued_ns,
                } } });
                return;
            }
            var staged: assistant_presentation.StagedAssistantTail = .{
                .mode = update.mode,
                .queued_ns = queued_ns,
                .prefix_delta = update.prefix_delta,
                .events = update.events,
            };
            try pushEvent(app, agent, .{ .assistant_presentation = .{ .staged_assistant_tail = &staged } });
        }

        pub fn pushTextAndAssistantTail(
            app: *App,
            agent: *AppAgent,
            text: []const u8,
            update: assistant_presentation.AssistantTailUpdate,
        ) !void {
            if (text.len == 0) return pushAssistantTail(app, agent, update);
            const queued_ns = io_mod.nanoTimestamp();
            var staged: assistant_presentation.StagedAssistantTail = .{
                .mode = update.mode,
                .queued_ns = queued_ns,
                .committed_text = @constCast(text),
                .prefix_delta = update.prefix_delta,
                .events = update.events,
            };
            try pushEvent(app, agent, .{ .assistant_presentation = .{ .staged_assistant_tail = &staged } });
            if (comptime @hasDecl(App, "pumpCooperativePresentation")) {
                try app.pumpCooperativePresentation(agent);
            }
            debug_trace.eventf(
                "worker",
                "assistant_chunk_received",
                .{},
                "chunk_bytes={d}",
                .{text.len},
            );
        }

        pub fn pushCommandOutput(
            app: *App,
            agent: *AppAgent,
            lifecycle_id: ?types.ToolLifecycleId,
            stream: command_output_content.Stream,
            chunk: []const u8,
        ) !void {
            if (chunk.len == 0) return;
            if (comptime @hasDecl(App, "pushCommandOutputWithLifecycle")) {
                try app.pushCommandOutputWithLifecycle(lifecycle_id, stream, chunk);
                return;
            }
            if (comptime @hasDecl(App, "pushCommandOutput")) {
                try app.pushCommandOutput(stream, stream.agent(), chunk);
                return;
            }
            try pushEvent(app, agent, .{ .command_output = worker_runtime.CommandOutputChunk.init(
                lifecycle_id,
                stream,
                @constCast(chunk),
            ) });
        }

        pub fn pushCommandOutputComplete(app: *App, agent: *AppAgent, lifecycle_id: ?types.ToolLifecycleId) !void {
            try pushEvent(app, agent, .{ .command_output_complete = lifecycle_id });
        }

        pub fn pushToolLifecycle(
            app: *App,
            agent: *AppAgent,
            event: types.ToolLifecycleEvent,
        ) !void {
            var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
            defer scratch.deinit();
            const lifecycle = try withMcpToolName(app, agent, scratch.allocator(), event);
            try pushEvent(app, agent, .{ .tool_lifecycle = &lifecycle });
        }

        /// `event`, with the MCP tool a starting call runs
        /// (`app_session_runtime.Runtime.liveMcpToolName`); any other event
        /// as it is. A start that already names its tool, as an `fx mcp
        /// call` row does, keeps its names, and the session still records
        /// them so a resume names the row before the servers connect. The
        /// name lives in `arena`.
        fn withMcpToolName(app: *App, agent: *AppAgent, arena: std.mem.Allocator, event: types.ToolLifecycleEvent) !types.ToolLifecycleEvent {
            if (comptime !@hasField(App, "main_agent")) return event;
            const Session = app_session_runtime.Runtime(App);
            var named = event;
            switch (named) {
                .provisional => |*started| if (started.tool_name) |name| {
                    const live = try Session.liveMcpToolName(app, agent, arena, name, started.arguments_json);
                    started.mcp_tool = started.mcp_tool orelse live;
                },
                .authoritative_started => |*started| {
                    const live = try Session.liveMcpToolName(app, agent, arena, started.tool_name, started.arguments_json);
                    started.mcp_tool = started.mcp_tool orelse live;
                },
                else => {},
            }
            return named;
        }

        pub fn pushWebSearchProgress(app: *App, agent: *AppAgent, call_id: []const u8, progress: types.WebSearchProgress) !void {
            const id = agent.worker.activeToolLifecycleId(call_id) orelse {
                debug_trace.logf(
                    "ui_activity",
                    "web search progress missing active lifecycle identity",
                    .{},
                );
                return;
            };
            const label = try formatWebSearchProgress(std.heap.c_allocator, progress);
            defer std.heap.c_allocator.free(label);
            try pushToolLifecycle(app, agent, .{ .progress = .{
                .id = id,
                .text = label,
            } });
        }

        pub fn pushWebFetchProgress(app: *App, agent: *AppAgent, call_id: []const u8, progress: types.WebFetchProgress) !void {
            const id = agent.worker.activeToolLifecycleId(call_id) orelse {
                debug_trace.logf(
                    "ui_activity",
                    "web fetch progress missing active lifecycle identity",
                    .{},
                );
                return;
            };
            const label = try formatWebFetchProgress(std.heap.c_allocator, progress);
            defer std.heap.c_allocator.free(label);
            try pushToolLifecycle(app, agent, .{ .progress = .{
                .id = id,
                .text = label,
            } });
        }

        pub fn pushSemanticNotice(app: *App, agent: *AppAgent, notice: types.SemanticNotice) !void {
            try pushEvent(app, agent, .{ .semantic_notice = &notice });
        }

        pub fn pushDiffBlock(app: *App, agent: *AppAgent, payload: diff_mod.DiffEntryPayload) !void {
            const boxed = try worker_runtime.box(std.heap.c_allocator, payload);
            errdefer std.heap.c_allocator.destroy(boxed);
            try pushOwnedEvent(app, agent, .{ .diff_block = boxed });
        }

        /// Mirrors the pending request's file review into the approval prompt.
        /// The prompt gets its own copy, taken under the worker's lock
        /// (`WorkerRuntime.copyPendingReview`): the tool call that built the
        /// review frees it as soon as its request is answered, and the answer
        /// can come from another thread, so the snapshot's pointer only tells
        /// one review from another and is never read. Returns whether the
        /// prompt's review changed.
        fn syncApprovalReview(
            app: *App,
            agent: *AppAgent,
            waiting: ?worker_runtime.PendingPermissionReview,
        ) bool {
            const prompt = &agent.approval_prompt;
            if (waiting) |pending| {
                if (prompt.reviewCopyMatches(pending.request_id, pending.review)) return false;
                const review = agent.worker.copyPendingReview(app.alloc, pending.request_id) catch |err| {
                    debug_trace.logf("approval", "review copy dropped request={d} reason={s}", .{ pending.request_id, @errorName(err) });
                    return false;
                };
                return prompt.adoptReview(app.alloc, pending.request_id, pending.review, review);
            }
            return prompt.adoptReview(app.alloc, null, null, null);
        }

        pub fn syncState(
            app: *App,
            agent: *AppAgent,
            presenter: activity_runtime.LifecyclePresenter,
        ) void {
            const snapshot = agent.worker.snapshotState(app.alloc) catch return;
            defer snapshot.deinit(app.alloc);

            // Read before the sync: one its parent was to answer did not ask
            // the person, so a replacement that waits on them signals.
            const person_was_asked = agent.approval_prompt.isActive() and approvalWaitsOnPerson(app, agent);
            // Every agent's approval comes from its own worker, a subagent's
            // as main's. A subagent's is labeled with its name, on its
            // own screen and when main's screen shows it.
            const in_child = isSubagent(app, agent);
            var pending_request: ?permission_request.PermissionRequest = if (snapshot.pending_permission_request) |*request|
                request.view()
            else
                null;
            if (comptime @hasDecl(App, "subagentDisplayName")) {
                if (in_child) if (pending_request) |*view| {
                    view.origin = .{ .subagent = app.subagentDisplayName(subagentIdOf(app, agent).?) };
                };
            }
            // An approval lent between main and a subagent stays as it is
            // until main gets its own or the subagent stops waiting on it.
            const keep_lent = if (comptime @hasDecl(App, "keepLentApproval"))
                app.keepLentApproval(agent, pending_request)
            else
                false;
            const management_active = if (comptime @hasField(
                @TypeOf(agent.approval_prompt),
                "rule_management",
            ))
                agent.approval_prompt.rule_management != null
            else
                false;
            const approval_changed = if (keep_lent or (management_active and pending_request == null))
                false
            else
                agent.approval_prompt.syncRequest(app.alloc, pending_request) catch false;
            // A command's `fx mcp call` asks the person, never main, so its
            // prompt is lent and named for the subagent even in a run main
            // started (`app_agents_runtime` parentRoutedApproval).
            if (comptime @hasField(@TypeOf(snapshot), "pending_permission_any_time") and
                @hasField(@TypeOf(agent.approval_prompt), "any_time"))
            {
                if (!keep_lent and pending_request != null and agent.approval_prompt.isActive()) {
                    agent.approval_prompt.any_time = snapshot.pending_permission_any_time;
                }
            }
            const review_changed = if (comptime @hasDecl(@TypeOf(agent.approval_prompt), "adoptReview") and
                @hasDecl(@TypeOf(agent.worker), "copyPendingReview"))
            blk: {
                if (keep_lent) break :blk false;
                const waiting: ?worker_runtime.PendingPermissionReview = if (comptime @hasField(@TypeOf(snapshot), "pending_permission_review"))
                    if (snapshot.pending_permission_review) |pending|
                        if (pending_request) |request|
                            if (pending.request_id == request.id) pending else null
                        else
                            null
                    else
                        null
                else
                    null;
                break :blk syncApprovalReview(app, agent, waiting);
            } else false;
            if (approval_changed and in_child and agent.approval_prompt.isActive()) {
                debug_trace.eventf("host", "approval_requested", .{}, "agent={s}", .{subagentIdOf(app, agent).?});
                if (comptime @hasDecl(App, "notePromptAsked")) app.notePromptAsked(agent, .approval);
            }
            // The approval screen shows the agent on screen, so a hidden
            // agent's change leaves it be.
            if (comptime @hasField(App, "approval_screen")) {
                const file_review_changed = review_changed and
                    (pending_request == null or pending_request.?.file != null);
                if ((approval_changed or file_review_changed) and !offScreen(app, agent)) {
                    app.approval_screen.clear();
                }
            }
            if (approval_changed or review_changed) {
                app.shell.render_requests.request(.modal);
            }
            // An approval its parent is to answer gets no attention signal
            // as it opens (`announceUnansweredApprovals`).
            if (!person_was_asked and agent.approval_prompt.isActive() and approvalWaitsOnPerson(app, agent)) {
                if (comptime @hasDecl(App, "dispatchAttentionRequired")) {
                    app.dispatchAttentionRequired(agent, snapshot.active_turn_id, .permission);
                }
            }

            // A subagent's question lent to main's prompt is its worker's, not
            // main's; the agents runtime ends it when that worker stops asking.
            const lent_question = if (comptime @hasDecl(App, "questionLentToMain"))
                app.questionLentToMain() and !isSubagent(app, agent)
            else
                false;
            if (agent.question_prompt.isActive() and !lent_question) {
                if (agent.worker.snapshotPendingQuestionBatch(app.alloc) catch return) |question_snapshot| {
                    question_snapshot.deinit(app.alloc);
                } else {
                    agent.question_prompt.discard(app.alloc, "worker_cleared");
                    app.shell.render_requests.request(.modal);
                }
            }

            const modal_active = agent.approval_prompt.isActive() or agent.question_prompt.isActive();
            const worker_events_pending = if (comptime @hasField(@TypeOf(snapshot), "pending_event_count"))
                snapshot.pending_event_count > 0
            else
                false;
            const cancellation_stops_turn = snapshot.cancel_requested and
                !snapshot.cancel_continues_turn;
            const visible_worker_active = agent.stream.active and
                !cancellation_stops_turn and
                (snapshot.processing or
                    worker_events_pending or
                    snapshot.queued_count > 0);
            const awaiting_tool_terminal = snapshot.cancel_requested and
                activeToolStatusCount(presenter) > 0;
            if (!modal_active and
                !visible_worker_active and
                !awaiting_tool_terminal and
                agent.stream.active)
            {
                // The worker can become idle before its final UI events reach
                // this thread. Keep any open command block until the queued
                // turn boundary finalizes it instead of discarding output.
                agent.stream = .{};
                app.shell.render_requests.request(.footer);
            } else if (modal_active and !agent.stream.active) {
                agent.stream.active = true;
                // An approval can show before the turn's begin reaches this
                // thread; the turn's clock still goes on from its prompt's.
                const turn_id = if (comptime @hasDecl(@TypeOf(agent.worker), "activeTurnId")) agent.worker.activeTurnId() else 0;
                agent.stream.turn_started_ms = presentedTurnStartMs(agent, turn_id, io_mod.milliTimestamp());
                app.shell.render_requests.request(.footer);
            }
            // Waiting on an approval, a question, or a compaction is not the
            // turn's work: freeze the elapsed clock for the duration of the
            // wait. A compaction shows a clock of its own meanwhile.
            const compaction: compaction_activity.Snapshot = if (comptime @hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot"))
                agent.worker.compactionActivitySnapshot()
            else
                .{};
            const now_ms = io_mod.milliTimestamp();
            activity_status.syncWaitingClock(&agent.stream, turn_clock.waits(modal_active, compaction), now_ms);

            if (comptime @hasField(App, "program_status")) {
                // The turn-end sound waits for the same events and paced
                // text (`runWorkGoing`), so the terminal hears "done" once.
                reportProgramStatus(app, agent, !cancellation_stops_turn and
                    (agent.stream.active or snapshot.processing or snapshot.queued_count > 0 or
                        worker_events_pending or pacerPending(app)), compaction, now_ms);
            }
        }

        /// The session id of subagent `agent`, or null for main.
        fn subagentIdOf(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime !@hasDecl(App, "subagentIdOf")) return null;
            return app.subagentIdOf(agent);
        }

        fn approvalWaitsOnPerson(app: *App, agent: *const AppAgent) bool {
            if (comptime !@hasDecl(App, "approvalWaitsOnPerson")) return true;
            return app.approvalWaitsOnPerson(agent);
        }

        fn activeWatchOnAgent(app: *App, agent: *AppAgent) bool {
            if (comptime !monitor_supported or !agents.hasAgentField(App, "monitors")) return false;
            if (comptime @hasField(App, "monitor_enabled")) {
                if (!app.monitor_enabled) return false;
            }
            return agent.monitors.activity().count > 0;
        }

        fn runWorkBesidesScreen(app: *App, agent: *AppAgent) bool {
            if (comptime @hasDecl(App, "runWorkBesidesScreen")) return app.runWorkBesidesScreen();
            return activeWatchOnAgent(app, agent);
        }

        /// Whether the screen agent's reply is still paced out.
        fn pacerPending(app: *App) bool {
            if (comptime !@hasField(App, "pacer")) return false;
            return app.pacer.hasPending();
        }

        /// Whether how `agent`'s turns end decides the terminal's program
        /// status: the agent on screen, or the instance at the top of its run.
        fn reportsRunResult(app: *App, agent: *const AppAgent) bool {
            if (comptime !@hasDecl(App, "reportsRunResult")) return !offScreen(app, agent);
            return app.reportsRunResult(agent);
        }

        /// True when `agent` is a subagent's, on screen or not.
        fn isSubagent(_: *const App, agent: *const AppAgent) bool {
            if (comptime !@hasField(App, "screen_owner")) return false;
            return agent.role == .subagent;
        }

        /// True when `agent` is not the one on screen. What fx shows app-wide,
        /// such as the terminal's program status, follows the agent on screen.
        fn offScreen(app: *const App, agent: *const AppAgent) bool {
            if (comptime !@hasField(App, "agent_on_screen")) return false;
            const on_screen: *const agents.Agent = if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
            return agent != on_screen;
        }

        /// Once fx exits, or its restart let the held turns go so it can exit,
        /// only a turn's new result changes the terminal's record: a turn
        /// that returns for the relaunch goes on after it, so its return is
        /// not news (`tests/e2e/tui-resume.test.ts` "upgrade ctrl-g during a
        /// running turn stops it between steps and continues it after the
        /// relaunch" and "upgrade ctrl-g during a turn's last request reports
        /// the turn's result before the relaunch").
        fn exiting(app: *const App) bool {
            if (comptime @hasField(App, "should_exit")) {
                if (app.should_exit) return true;
            }
            if (comptime !@hasDecl(App, "restartReleasing")) return false;
            return app.restartReleasing();
        }

        /// Tells the terminal what the user would see: a decision prompt,
        /// running work, or the result of the last turn.
        fn reportProgramStatus(
            app: *App,
            agent: *AppAgent,
            busy: bool,
            compaction: compaction_activity.Snapshot,
            now_ms: i64,
        ) void {
            if (offScreen(app, agent)) return;
            app.program_status.noteCompaction(compaction);
            var message: program_status.MessageBuilder = .{};
            const resume_pending = if (comptime @hasField(@TypeOf(agent.*), "session_persistence"))
                agent.session_persistence.pending_request_resume != null
            else
                false;
            const activity: program_status.Activity = if (agent.approval_prompt.isActive())
                .{ .blocked = .{ .kind = .permission, .message = permissionMessage(agent, &message) } }
            else if (agent.question_prompt.isActive())
                .{ .blocked = .{ .kind = .question, .message = questionMessage(agent, &message) } }
            else if (busy or resume_pending or runWorkBesidesScreen(app, agent))
                .working
            else
                .settled;
            const status_report = if (exiting(app))
                app.program_status.updateWhileExiting(activity)
            else
                app.program_status.update(activity);
            if (status_report) |report| {
                debug_trace.logf("program_status", "report activity={s} settled={s}", .{
                    @tagName(activity),
                    @tagName(app.program_status.settled),
                });
                app.writeProgramStatus(report);
            }
            if (comptime @hasField(App, "terminal_progress")) {
                const progress_state: terminal_progress.State = switch (activity) {
                    .working => .working,
                    .blocked => .blocked,
                    .settled => if (app.program_status.settled == .@"error") .@"error" else .clear,
                };
                if (app.terminal_progress.update(progress_state, now_ms)) |report| {
                    app.writeTerminalProgress(report);
                }
            }
        }

        fn permissionMessage(agent: *const AppAgent, message: *program_status.MessageBuilder) []const u8 {
            const owned = if (agent.approval_prompt.request) |*request| request else return "";
            return approval_ui.programStatusMessage(owned.view(), message);
        }

        fn questionMessage(agent: *const AppAgent, message: *program_status.MessageBuilder) []const u8 {
            return program_status.questionMessage(agent.question_prompt.projection() orelse return "", message);
        }

        /// A turn began with `author`'s prompt.
        fn noteTurnStarted(app: *App, agent: *AppAgent, author: types.MessageAuthor) void {
            if (comptime @hasDecl(App, "noteChildTurnBegun")) App.noteChildTurnBegun(app, agent, author);
            if (!reportsRunResult(app, agent)) return;
            if (comptime @hasField(App, "program_status")) app.program_status.noteTurnStarted();
        }

        fn activeToolStatusCount(
            presenter: activity_runtime.LifecyclePresenter,
        ) usize {
            return presenter.snapshot().active_tool_count;
        }

        pub fn tick(
            app: *App,
            agent: *AppAgent,
            event_handlers: WorkerEventHandlers,
        ) !void {
            try tickWithDrainBudget(app, agent, event_handlers, null);
        }

        /// `tick` for the interactive loop: once `budget_ns` has passed, the
        /// drain stops before its next event and puts the rest back, so the
        /// loop reads keys and paints before applying them.
        pub fn tickWithinBudget(
            app: *App,
            agent: *AppAgent,
            event_handlers: WorkerEventHandlers,
            budget_ns: i128,
        ) !void {
            try tickWithDrainBudget(app, agent, event_handlers, budget_ns);
        }

        /// `tickWithinBudget` with a loop pass's allowance: `none` leaves the
        /// queue for a later pass but still syncs and animates the agent.
        pub fn tickWithinAllowance(
            app: *App,
            agent: *AppAgent,
            event_handlers: WorkerEventHandlers,
            allowance: DrainAllowance,
        ) !void {
            switch (allowance) {
                .budget_ns => |budget_ns| try tickWithDrainBudget(app, agent, event_handlers, budget_ns),
                .fitting_ns => |budget_ns| try tickWithDrain(app, agent, event_handlers, .{ .fitting = budget_ns }),
                .none => try tickWithDrain(app, agent, event_handlers, .none),
            }
        }

        fn tickWithDrainBudget(
            app: *App,
            agent: *AppAgent,
            event_handlers: WorkerEventHandlers,
            budget_ns: ?i128,
        ) !void {
            try tickWithDrain(app, agent, event_handlers, .{ .events = budget_ns });
        }

        const Drain = union(enum) {
            /// Apply events, until the budget when there is one.
            events: ?i128,
            /// Apply only events that fit in the budget, the first one too.
            fitting: i128,
            none,
        };

        fn tickWithDrain(
            app: *App,
            agent: *AppAgent,
            event_handlers: WorkerEventHandlers,
            drain: Drain,
        ) !void {
            if (!try authorizeInteractiveAdmission(app, agent)) return;
            switch (drain) {
                .events => |budget_ns| try drainEvents(app, agent, event_handlers, budget_ns, .always),
                .fitting => |budget_ns| try drainEvents(app, agent, event_handlers, budget_ns, .when_it_fits),
                // The loop must come back for the events at once.
                .none => agent.worker.noteDrainDeferred(),
            }
            syncState(app, agent, event_handlers.tool_lifecycle);
            try finishCancelNotice(app, agent);

            const now_ms = io_mod.milliTimestamp();
            const advanced = advanceVisibleAnimation(
                app,
                agent,
                event_handlers.tool_lifecycle,
                now_ms,
            );
            if (!advanced) _ = advanceLoadingMarkerBlink(app, now_ms);
        }

        /// Says "Cancelled" for a cancel whose transcript says "Cancelling…",
        /// once its turn can never resume: the turn's end, its cancel mark, or
        /// the close of its log turn by another turn's write is synced, as
        /// the turn's session reports (D108,
        /// `tests/tla/turn_cancel/TurnCancel.tla` ShownCancelKept). A failed
        /// or dropped save of the turn's end keeps nothing, and another
        /// turn's report says nothing for it. A turn's tools' rows that its
        /// end already finished keep what the end showed.
        fn finishCancelNotice(app: *App, agent: *AppAgent) !void {
            if (comptime !@hasField(AppAgent, "cancel_notice") or
                !@hasDecl(@TypeOf(agent.worker), "turnFinal")) return;
            // Whether a later turn began comes first: once one did, its rows
            // and lines follow this notice's, and a turn final by now would
            // otherwise get them rewritten.
            // The slot keeps a notice that it keeps nowhere else until its
            // line's release succeeds, as every release does.
            if (agent.cancel_notice) |notice| if (agent.worker.laterTurnBegan(notice.turn.id())) {
                if (parkEarlierCancelNotice(agent, notice, agent.worker.lastBegunTurn()) or try releaseCancelLine(app, agent, notice)) agent.cancel_notice = null;
            };
            // The turn that began last says it first. Each notice changes its
            // own pinned line wherever it sits, so the order matters only
            // for a notice that writes below (`showEarlierTurnCancelled`).
            // A notice is forgotten only once it said it, so a settle that
            // fails, or waits for this agent's screen, is tried again on the
            // next tick.
            if (agent.cancel_notice) |notice| if (agent.worker.turnFinal(notice.turn.id())) {
                if (try showCancelled(app, agent, notice)) agent.cancel_notice = null;
            };
            if (comptime @hasField(AppAgent, "closing_cancel_notices")) {
                // Every earlier notice whose turn is final says it, oldest
                // first (`tests/tla/turn_cancel/TurnCancel.tla` NoticeKept).
                var index: usize = 0;
                while (index < agent.closing_cancel_notices.len) {
                    const waiting = agent.closing_cancel_notices.slice()[index];
                    if (!agent.worker.turnFinal(waiting.turn.id())) {
                        try releaseOnceLaterTurnEnded(app, agent, index);
                        index += 1;
                        continue;
                    }
                    if (!try showEarlierTurnCancelled(app, agent, waiting)) {
                        index += 1;
                        continue;
                    }
                    agent.closing_cancel_notices.remove(index);
                }
            }
        }

        /// Releases the pin of the waiting notice at `index` once the later
        /// turn that moved it below has ended. A pinned line holds every
        /// line after it out of scrollback, and a turn whose mark never
        /// syncs keeps its notice for ever (ShownCancelKept), so the pin
        /// holds for one later turn at most. The line keeps saying
        /// "Cancelling…", and a settle after this writes "Cancelled" below
        /// (`tests/tla/turn_cancel/TurnCancel.tla` NoticePinBounded). The
        /// notice forgets its line only once the pin is released, so a
        /// release that fails, or waits for this agent's screen, is tried
        /// again on the next tick.
        fn releaseOnceLaterTurnEnded(app: *App, agent: *AppAgent, index: usize) !void {
            const waiting = &agent.closing_cancel_notices.items[index];
            if (waiting.line == 0 or agent.worker.turnRuns(waiting.parked_after)) return;
            if (!try releaseCancelLine(app, agent, waiting.*)) return;
            waiting.line = 0;
            debug_trace.logf("interrupt", "cancel notice released its line turn_id={d} reason=later_turn_ended after={d}", .{ waiting.turn.id(), waiting.parked_after });
        }

        /// Says "Cancelled" for an earlier turn's notice, whose "Cancelling…"
        /// a later turn's lines follow: on its own pinned line, wherever it
        /// sits, and otherwise below them, never on that later turn's rows
        /// or lines, which may say "Cancelling…" for its own cancel
        /// (`tests/tla/turn_cancel/TurnCancel.tla` NoticeOffLaterRows,
        /// NoticeLineSettles). Rows have no line of their own, so their
        /// notice writes below. Returns false while another agent is on the
        /// screen (`cancelLineOnScreen`), when it says nothing.
        fn showEarlierTurnCancelled(app: *App, agent: *AppAgent, notice: CancelNotice) !bool {
            const turn_id = notice.turn.id();
            if (!cancelLineOnScreen(app, agent, notice, "settle")) return false;
            if (notice.line != 0 and notice.shown_on != .tool_rows) {
                _ = try showCancelled(app, agent, notice);
            } else if (comptime @hasField(App, "metrics") and @hasDecl(@TypeOf(app.shell), "writeCancelledBelow")) {
                try app.shell.writeCancelledBelow(app.alloc, &app.metrics);
            }
            debug_trace.logf("interrupt", "cancel notice settled turn_id={d} reason=closed_by_later_turn", .{turn_id});
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Rewrites `notice`'s "Cancelling…" as "Cancelled" on the screen
        /// that showed it. Returns false while another agent is on the
        /// screen (`cancelLineOnScreen`), when it changes nothing.
        fn showCancelled(app: *App, agent: *AppAgent, notice: CancelNotice) !bool {
            if (!cancelLineOnScreen(app, agent, notice, "settle")) return false;
            const Shell = @TypeOf(app.shell);
            switch (notice.shown_on) {
                // The rows can end on their own before the cancel is kept,
                // and then the turn's own line says it.
                .tool_rows => if (comptime @hasField(App, "metrics") and @hasDecl(Shell, "finishToolCancelling")) {
                    const question: transcript_runtime.CancelQuestion = if (notice.asks) .ask else .none;
                    try app.shell.finishToolCancelling(app.alloc, &app.metrics, notice.turn.id(), question);
                },
                // The turn's own pinned line says it, wherever later lines
                // put it.
                .line => if (comptime @hasField(App, "metrics") and @hasDecl(Shell, "finishTurnCancelling")) {
                    const question: transcript_runtime.CancelQuestion = if (notice.asks) .ask else .none;
                    try app.shell.finishTurnCancelling(app.alloc, &app.metrics, notice.line, question);
                },
                .question => if (comptime @hasField(App, "metrics") and @hasDecl(Shell, "settlePinnedLine") and
                    @hasDecl(App, "appendReplaceableTranscriptLineClassified"))
                {
                    const text = try question_ui.composeCancelResolution(app.alloc, "Cancelled");
                    defer app.alloc.free(text);
                    if (!try app.shell.settlePinnedLine(app.alloc, notice.line, text)) {
                        _ = try app.appendReplaceableTranscriptLineClassified(text, .question_resolution);
                    }
                },
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Keeps frames coming while the footer shows a loading marker, such
        /// as a server that connects in `/mcp`, so the marker blinks with or
        /// without a turn.
        fn advanceLoadingMarkerBlink(app: *App, now_ms: i64) bool {
            if (comptime !@hasField(@TypeOf(app.shell), "loading_marker_active")) return false;
            if (!app.shell.loading_marker_active) return false;
            return app.shell.render_requests.requestAnimationDue(now_ms);
        }

        fn advanceVisibleAnimation(
            app: *App,
            agent: *AppAgent,
            presenter: activity_runtime.LifecyclePresenter,
            now_ms: i64,
        ) bool {
            // The compaction row's number moves with the time handed in here,
            // before this frame reads it.
            if (comptime @hasDecl(@TypeOf(agent.worker), "observeCompactionActivity")) agent.worker.observeCompactionActivity(now_ms);
            const compaction: @import("../output/compaction_activity.zig").Snapshot = if (comptime @hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) agent.worker.compactionActivitySnapshot() else .{};
            app.shell.render_requests.observeCompactionRevision(compaction.revision);
            if (comptime @hasDecl(@TypeOf(agent.worker), "expireCompactionActivity")) {
                if (compaction.operation) |op| {
                    if (agent.worker.expireCompactionActivity(op.id, compaction.revision, now_ms)) app.shell.render_requests.request(.footer);
                }
            }
            const waited = advanceWaitBlink(app, agent, now_ms);
            const compaction_active = if (compaction.operation) |op| op.active() and op.visible(now_ms) else false;
            if (!compaction_active and !agent.stream.active and !app.pacer.hasCompletedAssistantPresentationTail()) {
                const subagent_waited = advanceSubagentWaitBlink(app, agent, now_ms);
                return waited or subagent_waited;
            }
            const animated = advanceTurnAnimation(app, agent, presenter, compaction, now_ms);
            const stage_changed = if (comptime @hasDecl(@TypeOf(app.shell), "syncCollapsedRunningStage"))
                !offScreen(app, agent) and app.shell.syncCollapsedRunningStage(now_ms)
            else
                false;
            return waited or animated or stage_changed;
        }

        /// Asks for the frames of the turn's own row, such as Thinking's
        /// shimmer and the compaction row's number, at the animation rate.
        fn advanceTurnAnimation(
            app: *App,
            agent: *AppAgent,
            presenter: activity_runtime.LifecyclePresenter,
            compaction: @import("../output/compaction_activity.zig").Snapshot,
            now_ms: i64,
        ) bool {
            if (agent.approval_prompt.isActive() or
                agent.question_prompt.isActive() or
                !app.shell.shimmer_active)
            {
                return false;
            }

            var label_buf: [256]u8 = undefined;
            _ = activityShimmerLabel(app, agent, presenter, compaction, now_ms, &label_buf) orelse return false;
            const previous_deadline = app.shell.render_requests.animation_next_deadline_ms;
            if (!app.shell.render_requests.requestAnimationDue(now_ms)) return false;
            debug_trace.logf(
                "frame_schedule",
                "animation_due previous_ms={d} now_ms={d} interval_ms={d}",
                .{ previous_deadline, now_ms, render_request.animation_interval_ms },
            );
            return true;
        }

        /// Asks for the frames of the waiting row of the agent on screen:
        /// when its clock changes, and on its beat, so its seconds count and
        /// its bullet blinks, with no frame in between (`requestWaitRowDue`).
        /// Reads the same clock as the row
        /// (`app_render_runtime.Runtime.waitingRowClock`).
        fn advanceWaitBlink(app: *App, agent: *AppAgent, now_ms: i64) bool {
            if (offScreen(app, agent)) return false;
            return app.shell.render_requests.requestWaitRowDue(app_render_runtime.Runtime(App).waitingRowClock(app, agent), now_ms);
        }

        /// The start of turn `turn_id`'s clock as it begins on screen at
        /// `now_ms`: its waiting prompt's clock from Enter when that prompt
        /// is this turn, so the row goes on with no reset, or `now_ms` for
        /// any other turn (`turn_clock.turnStartMs`).
        fn presentedTurnStartMs(agent: *AppAgent, turn_id: u64, now_ms: i64) i64 {
            if (comptime !agents.hasAgentField(App, "submission")) return now_ms;
            const pending = agent.submission.pending orelse return now_ms;
            return turn_clock.turnStartMs(pending.clock, turn_id, now_ms);
        }

        /// Keeps frames coming while the idle agent on screen shows "Waiting
        /// on ..." for subagents or active monitors, so its bullet blinks and
        /// its elapsed clock ticks like a turn's.
        fn advanceSubagentWaitBlink(app: *App, agent: *AppAgent, now_ms: i64) bool {
            if (offScreen(app, agent)) return false;
            if (agent.approval_prompt.isActive() or agent.question_prompt.isActive() or !app.shell.shimmer_active) return false;
            // A worker status, such as a failed request, shows in its place.
            switch (app.shell.activityProjection()) {
                .turn_thinking => |status| if (!status.tone.blinks()) return false,
                .none, .tool_slot => {},
            }
            // Counting walks subagents and locks the monitor registry, so wait until a frame is due.
            if (!app.shell.render_requests.animationDue(now_ms)) return false;
            const has_subagents = if (comptime @hasDecl(App, "subagentWaitCount")) app.subagentWaitCount() > 0 else false;
            if (!has_subagents and !activeWatchOnAgent(app, agent)) return false;
            return app.shell.render_requests.requestAnimationDue(now_ms);
        }

        fn activityShimmerLabel(
            app: *App,
            agent: *AppAgent,
            presenter: activity_runtime.LifecyclePresenter,
            compaction: @import("../output/compaction_activity.zig").Snapshot,
            now_ms: i64,
            buf: []u8,
        ) ?[]const u8 {
            // A worker status, such as a request fx sends again, shows in the
            // turn's place. Its label holds still, so only frames move its
            // bullet.
            switch (app.shell.activityProjection()) {
                .turn_thinking => |status| return if (status.tone.blinks()) status.label else null,
                .none, .tool_slot => {},
            }
            switch (activity_status.compactionProjection(buf, compaction, now_ms)) {
                .turn_thinking => |thinking| return if (thinking.tone.blinks()) thinking.label else null,
                .none, .tool_slot => {},
            }
            // Existence guard only: no frame shows this label, so it reads no clock.
            if (!agent.stream.active and app.pacer.hasCompletedAssistantPresentationTail()) {
                return activity_status.buildTurnLabel(buf, .{ .active = true, .phase = .generating }, 0);
            }
            if (activity_status.buildTurnLabel(buf, agent.stream, 0)) |label| return label;
            if (agent.stream.last_activity_kind == .ask) return ui_render.ask_activity_label;
            switch (presenter.snapshot().activity) {
                .tool_slot => |slot| return slot.fallback_label,
                .none, .turn_thinking => {},
            }
            return activity_status.buildProgressLabel(buf, agent.stream);
        }

        /// Logs a `host` trace line for one of main's events. Only a worker
        /// the app named logs anything.
        fn traceMainEvent(app: *App, comptime line: []const u8, event: WorkerEvent, reason: ?[]const u8) void {
            if (comptime !@hasField(@TypeOf(agents.screenAgentOf(app).worker), "trace_agent")) return;
            const agent = agents.screenAgentOf(app).worker.trace_agent orelse return;
            if (reason) |why| {
                debug_trace.eventf("host", line, .{}, "agent={s} kind={s} reason={s}", .{ agent, worker_runtime.traceKind(event), why });
            } else {
                debug_trace.eventf("host", line, .{}, "agent={s} kind={s}", .{ agent, worker_runtime.traceKind(event) });
            }
        }

        /// When a time-bounded drain starts its first event.
        const FirstEvent = enum {
            /// Whatever its cost estimate.
            always,
            /// Only when its cost estimate fits the budget, like the rest.
            when_it_fits,
        };

        fn drainEvents(app: *App, agent: *AppAgent, handlers: WorkerEventHandlers, budget_ns: ?i128, first: FirstEvent) !void {
            errdefer if (comptime @hasDecl(@TypeOf(agent.worker), "failPendingHistoryPublication")) {
                agent.worker.failPendingHistoryPublication(error.HistoryPublicationDeliveryFailed);
            };
            const taken = agent.worker.takeEventBatch();
            var batch = DetachedWorkerEventBatch.fromTake(std.heap.c_allocator, taken);
            app.shell.render_requests.beginFrameAdmissionBlock();
            defer app.shell.render_requests.endFrameAdmissionBlock();

            var lifecycle_cleanup_attempted = false;
            errdefer if (!lifecycle_cleanup_attempted) {
                handlers.tool_lifecycle.finish_batch(app.alloc) catch |err| {
                    debug_trace.logf(
                        "ui_activity",
                        "lifecycle cleanup after drain failure err={s}",
                        .{@errorName(err)},
                    );
                };
            };
            defer batch.deinit();

            var can_persist_finished = true;
            errdefer preserveFinishedAfterDrainFailure(app, agent, &batch, can_persist_finished);

            // A take's cancellation snapshot stays with the events taken under
            // it, so a batch that carries one is never split.
            const deadline_ns: ?i128 = if (budget_ns) |budget|
                if (taken.cancelled_turn_id == null) io_mod.nanoTimestamp() + budget else null
            else
                null;
            var interrupted_segment = segmentInterrupted(batch.segment.state, taken.cancelled_turn_id);
            var first_event = true;

            var local_costs: EventCosts = .{};
            const costs: *EventCosts = if (comptime @hasField(App, "drain_costs")) &app.drain_costs else &local_costs;

            events: while (batch.claim()) |event| {
                const event_kind = std.meta.activeTag(event);
                const event_start_ns = io_mod.nanoTimestamp();
                if ((!first_event or first == .when_it_fits) and
                    !eventFitsBudget(event_start_ns, deadline_ns, costs.estimate(event_kind)))
                {
                    try retainClaimedEventAndSuffixForBudget(agent, &batch);
                    break :events;
                }
                if (!first_event) {
                    if (startsSegment(event)) {
                        batch.startSegmentAtClaimed();
                        interrupted_segment = segmentInterrupted(batch.segment.state, taken.cancelled_turn_id);
                    }
                }
                first_event = false;
                loop_trace.noteEvent(@tagName(event));
                // Only an applied event's cost counts: one given back or
                // dropped costs almost nothing and would lower the estimate.
                var applied = false;
                defer if (applied) costs.observe(event_kind, io_mod.nanoTimestamp() - event_start_ns);
                var drain_owns_current = true;
                defer if (drain_owns_current) {
                    worker_runtime.freeWorkerEvent(batch.alloc, event);
                };
                const admit_cancelled_held = releasingCancelledHeld(agent) and switch (event) {
                    .assistant_presentation => |presentation| switch (presentation) {
                        .text, .table, .code_block, .thematic_rule => true,
                        else => false,
                    },
                    else => false,
                };
                if (interrupted_segment and !admit_cancelled_held) {
                    switch (cancelledEventAdmission(
                        handlers.tool_lifecycle,
                        event,
                        batch.claimedAndRemaining(),
                    )) {
                        .admit => {},
                        .drop => {
                            debug_trace.logf(
                                "worker",
                                "cancelled worker event dropped kind={s}",
                                .{@tagName(event)},
                            );
                            traceMainEvent(app, "agent_event_dropped", event, "cancelled");
                            continue;
                        },
                        .defer_until_closure => {
                            try retainClaimedEventAndSuffix(
                                agent,
                                &batch,
                                "cancelled_tool_closure_pending",
                            );
                            drain_owns_current = false;
                            break :events;
                        },
                    }
                }

                switch (event) {
                    .begin_prompt => |prompt| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        resetStream(app, agent, true);
                        noteTurnStarted(app, agent, prompt.author);
                        agent.stream.active = true;
                        agent.stream.turn_started_ms = io_mod.milliTimestamp();
                        app.shell.render_requests.request(.footer);
                        try handlers.write_user_prompt(handlers.ctx, prompt.*);
                    },
                    .begin_prompt_with_skill_bindings => |begin| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        resetStream(app, agent, true);
                        noteTurnStarted(app, agent, begin.prompt.author);
                        agent.stream.active = true;
                        agent.stream.turn_started_ms = io_mod.milliTimestamp();
                        app.shell.render_requests.request(.footer);
                        if (handlers.write_user_prompt_with_skill_bindings) |write_bound_prompt| {
                            try write_bound_prompt(handlers.ctx, begin.prompt, begin.skill_bindings, begin.skill_display_spans);
                        } else {
                            try handlers.write_user_prompt(handlers.ctx, begin.prompt);
                        }
                    },
                    .begin_presented_prompt => |turn_id| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        resetStream(app, agent, true);
                        noteTurnStarted(app, agent, .user);
                        agent.stream.active = true;
                        // Read before `acceptPresentedPrompt` clears the waiting prompt.
                        agent.stream.turn_started_ms = presentedTurnStartMs(agent, turn_id, io_mod.milliTimestamp());
                        app.shell.render_requests.request(.footer);
                        if (comptime @hasDecl(App, "acceptPresentedPrompt")) {
                            try App.acceptPresentedPrompt(app, agent, turn_id);
                        } else {
                            return error.PresentedPromptUnsupported;
                        }
                    },
                    .begin_resumed_prompt, .begin_continued_prompt => |started| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        resetStream(app, agent, true);
                        // The turn keeps the author of the message that opened
                        // it, so one a subagent's report opened is never the
                        // user's, after a restart as before it (RULES S2).
                        noteTurnStarted(app, agent, started.author);
                        agent.stream.active = true;
                        agent.stream.turn_started_ms = io_mod.milliTimestamp();
                        app.shell.render_requests.request(.footer);
                        try handlers.semantic_notice(handlers.ctx, if (event == .begin_continued_prompt)
                            session_notices.continued_turn_notice
                        else
                            session_notices.resumed_request_notice);
                    },
                    .append_user_feedback, .append_agent_message => |text| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        // A subagent's message draws as its card.
                        const author: types.MessageAuthor = if (event == .append_agent_message) .child else .user;
                        try handlers.write_user_prompt(handlers.ctx, .{ .text = text, .author = author });
                        // The model has not read the message yet, so the
                        // row says Working until it thinks or writes
                        // (`tests/tla/activity_row/ActivityRow.tla` ThinkingNeedsReason).
                        if (agent.stream.active and agent.stream.phase != .working) {
                            agent.stream.phase = .working;
                            app.shell.render_requests.request(.footer);
                        }
                    },
                    .assistant_presentation => |presentation| {
                        if (presentation.requiresTextDrain() and !try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        switch (presentation) {
                            .text => |text| {
                                if (try insertCancelledHeldText(app, agent, text)) {
                                    noteStreamedPiece(app, agent);
                                } else {
                                    try handlers.append_text(handlers.ctx, text);
                                    noteStreamedPiece(app, agent);
                                }
                                debug_trace.eventf(
                                    "worker",
                                    "assistant_chunk_applied",
                                    .{},
                                    "chunk_bytes={d}",
                                    .{text.len},
                                );
                            },
                            .table => |table| {
                                if (try insertCancelledHeldTable(app, agent, table)) {
                                    noteStreamedPiece(app, agent);
                                } else {
                                    drain_owns_current = false;
                                    try handlers.append_table(handlers.ctx, table);
                                    noteStreamedPiece(app, agent);
                                }
                            },
                            .code_block => |block| {
                                if (try insertCancelledHeldCodeBlock(app, agent, block)) {
                                    noteStreamedPiece(app, agent);
                                } else {
                                    drain_owns_current = false;
                                    try handlers.append_code_block(handlers.ctx, block);
                                    noteStreamedPiece(app, agent);
                                }
                            },
                            .thematic_rule => {
                                if (try insertCancelledHeldThematicRule(app, agent)) {
                                    noteStreamedPiece(app, agent);
                                } else {
                                    drain_owns_current = false;
                                    try handlers.append_thematic_rule(handlers.ctx);
                                    noteStreamedPiece(app, agent);
                                }
                            },
                            .assistant_tail => |tail| {
                                if (!isSubagent(app, agent)) {
                                    drain_owns_current = false;
                                    try handlers.append_assistant_tail(handlers.ctx, .{ .events = tail.events }, tail.queued_ns);
                                }
                            },
                            .staged_assistant_tail => |staged| {
                                const committed_text = staged.committed_text;
                                if (committed_text.len > 0) {
                                    try handlers.append_text(handlers.ctx, committed_text);
                                    noteStreamedPiece(app, agent);
                                    debug_trace.eventf(
                                        "worker",
                                        "assistant_chunk_applied",
                                        .{},
                                        "chunk_bytes={d}",
                                        .{committed_text.len},
                                    );
                                }
                                if (!isSubagent(app, agent)) {
                                    drain_owns_current = false;
                                    if (committed_text.len > 0) batch.alloc.free(committed_text);
                                    const update: assistant_presentation.AssistantTailUpdate = .{
                                        .mode = staged.mode,
                                        .prefix_delta = staged.prefix_delta,
                                        .events = staged.events,
                                    };
                                    const queued_ns = staged.queued_ns;
                                    batch.alloc.destroy(staged);
                                    try handlers.append_assistant_tail(handlers.ctx, update, queued_ns);
                                }
                            },
                            .attempt_start => {
                                // Earlier text has shown, so the transcript
                                // ends where this attempt's output begins.
                                if (comptime @hasDecl(@TypeOf(app.shell), "markAssistantAttemptStart")) {
                                    app.shell.markAssistantAttemptStart();
                                }
                            },
                            .operational_text_shown => {
                                if (comptime @hasDecl(@TypeOf(app.shell), "markOperationalText")) {
                                    app.shell.markOperationalText();
                                }
                            },
                            .cancelled_held_begin => setReleasingCancelledHeld(agent, true),
                            .cancelled_held_end => setReleasingCancelledHeld(agent, false),
                            .attempt_restart => |fallback| {
                                if (!try replaceRestartedAttempt(app)) {
                                    if (handlers.append_restart_notice) |append_notice| {
                                        if (!try requireAssistantTextDrain(handlers)) {
                                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                                            drain_owns_current = false;
                                            break :events;
                                        }
                                        try append_notice(handlers.ctx, fallback);
                                    } else {
                                        try handlers.append_text(handlers.ctx, fallback);
                                    }
                                }
                            },
                        }
                        traceMainEvent(app, "agent_event_applied", event, null);
                    },
                    .notification => |notification| {
                        if (comptime @hasDecl(App, "queueNotification")) {
                            app.queueNotification(notification);
                        }
                    },
                    .question_requested => {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        const pending_question = agent.worker.snapshotPendingQuestionBatch(app.alloc) catch |err| {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            return err;
                        };
                        if (pending_question) |question_snapshot| {
                            defer question_snapshot.deinit(app.alloc);
                            if (comptime @hasDecl(App, "returnLentQuestion")) {
                                if (!isSubagent(app, agent)) app.returnLentQuestion();
                            }
                            const was_active = agent.question_prompt.isActive();
                            agent.question_prompt.syncFrom(app.alloc, question_snapshot.entries) catch |err| {
                                try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                                drain_owns_current = false;
                                return err;
                            };
                            if (!was_active and agent.question_prompt.isActive()) {
                                if (question_snapshot.source == .agent_question and agents.screenAgentOf(app) == agent) {
                                    if (comptime @hasDecl(@TypeOf(app.shell), "supersedePendingAskStatuses")) {
                                        app.shell.supersedePendingAskStatuses();
                                    }
                                }
                                if (comptime @hasDecl(App, "notePromptAsked")) {
                                    if (isSubagent(app, agent)) app.notePromptAsked(agent, .question);
                                }
                                // Main hears of a wait it cannot answer, with a
                                // fixed reason and none of the item's text.
                                if (comptime @hasDecl(App, "noteChildQuestionPrompt")) {
                                    if (isSubagent(app, agent)) app.noteChildQuestionPrompt(agent, question_snapshot.source);
                                }
                                app.shell.render_requests.request(.modal);
                                if (comptime @hasDecl(App, "dispatchAttentionRequired")) {
                                    app.dispatchAttentionRequired(
                                        agent,
                                        agent.worker.activeTurnId(),
                                        switch (question_snapshot.source) {
                                            .agent_question, .mcp_elicitation, .compaction => .question,
                                            .route_recovery => .route_recovery,
                                        },
                                    );
                                }
                            }
                        }
                        traceMainEvent(app, "agent_event_applied", event, null);
                    },
                    .open_model_picker => {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        try handlers.open_model_picker(handlers.ctx);
                        app.shell.render_requests.request(.modal);
                    },
                    .open_google_api_key_picker => {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        try handlers.open_google_api_key_picker(handlers.ctx);
                        app.shell.render_requests.request(.modal);
                    },
                    .open_provider_picker => {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        try handlers.open_provider_picker(handlers.ctx);
                        app.shell.render_requests.request(.modal);
                    },
                    .semantic_notice => |notice| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        observeTokenPassDenial(app, notice.*);
                        try handlers.semantic_notice(handlers.ctx, notice.*);
                    },
                    .launch_effort_settled => |settled| applySettledLaunchEffort(app, agent, settled.*),
                    .model_call => |record| {
                        if (comptime agents.hasAgentField(App, "routed_model")) agent.routed_model.note(record.*);
                        if (comptime @hasField(App, "model_cache")) {
                            if (record.outcome == .completed) {
                                if (record.served_by) |served_by| token_pass_runtime.Runtime(App).observeServedBy(app, served_by);
                            }
                        }
                        // After the text the call wrote. The line shows only
                        // in Ctrl+O, so it waits for text still being paced
                        // out instead of showing that text early, as in
                        // front of an approval.
                        if (!try handlers.hold_model_call(handlers.ctx, record.*)) {
                            // A call of a turn the person stopped can settle
                            // after fx wrote the turn's Cancelled line.
                            try writeModelCallNotice(handlers.ctx, handlers.semantic_notice, record.*, interrupted_segment);
                        }
                    },
                    .route_recovery_status => |status| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        const turn_cancel_requested = if (comptime @hasDecl(@TypeOf(agent.worker), "isTurnCancelRequested"))
                            agent.worker.isTurnCancelRequested()
                        else
                            false;
                        // The TUI shows nothing for how a request ended,
                        // recovered or failed; the error itself arrives on
                        // its own. The status line returns to normal activity.
                        const status_state = app.shell.worker_status_state();
                        const was_waiting_for_sign_in = status_state.waitsForSignIn();
                        const was_waiting = status_state.waitsForUser();
                        // A stale `.need_user` tick queued before the person's
                        // answer must not mark the answer read; the worker's
                        // next non-waiting status (such as `.retrying`) does.
                        if (status.kind != .need_user) {
                            if (comptime @hasDecl(@TypeOf(agent.worker), "noteRecoveryStatusShown")) agent.worker.noteRecoveryStatusShown();
                        }
                        const skip_set = turn_cancel_requested and status.kind != .recovered and status.kind != .failed;
                        if (status.kind == .recovered or status.kind == .failed) {
                            if (status_state.clear_route_recovery()) {
                                diagnostics.recordRenderEvent(.status, "cleared", .{});
                            }
                        } else if (!skip_set) {
                            const prev_key = RouteRecoveryStatusKey.fromState(status_state);
                            status_state.set_route_recovery(status.*);
                            recordRouteRecoveryStatusEvent(prev_key, status.*);
                        }
                        // A request that starts waiting for a sign-in opens it,
                        // once; signing in continues the request. Only the
                        // agent on screen opens it: the sign-in shows on the
                        // screen and continues the request of the agent there.
                        // Skip opening a sign-in if another instance's sign-in
                        // already continued this worker before its queued
                        // `.need_user` status drained.
                        const worker_still_waiting = if (comptime @hasField(@TypeOf(agent.*), "worker"))
                            if (comptime @hasDecl(@TypeOf(agent.worker), "recoverySignInWaiting"))
                                agent.worker.recoverySignInWaiting()
                            else
                                true
                        else
                            true;
                        if (!was_waiting_for_sign_in and app.shell.worker_status_state().waitsForSignIn() and worker_still_waiting) {
                            if (comptime @hasDecl(App, "beginRecoverySignIn")) {
                                if (agent == app.screenAgent()) try app.beginRecoverySignIn(agent);
                            }
                        }
                        if (!skip_set) {
                            app.shell.render_requests.request(.footer);
                            try recordRouteRecoveryNotice(app, status.*);
                        }
                        if (comptime agents.hasAgentField(App, "child_run")) {
                            app_agents_runtime.Runtime(App).noteChildFailure(app, agent, status.*);
                            const waiting = app.shell.worker_status_state().waitsForUser();
                            if (!was_waiting and waiting) app_agents_runtime.Runtime(App).noteChildWaiting(app, agent, status.*);
                            // A wait the user ended leaves nothing for the parent to answer.
                            if (!waiting) agent.worker.parent_may_continue.store(false, .seq_cst);
                        }
                    },
                    .clear_route_recovery_status => {
                        if (comptime @hasDecl(@TypeOf(agent.worker), "noteRecoveryStatusShown")) agent.worker.noteRecoveryStatusShown();
                        if (app.shell.worker_status_state().clear_route_recovery()) {
                            diagnostics.recordRenderEvent(.status, "cleared", .{});
                            app.shell.render_requests.request(.footer);
                        }
                        if (comptime agents.hasAgentField(App, "child_run")) agent.worker.parent_may_continue.store(false, .seq_cst);
                    },
                    .child_failure => |diagnostic| {
                        if (comptime agents.hasAgentField(App, "child_run")) {
                            app_agents_runtime.Runtime(App).noteChildHttpFailure(app, agent, diagnostic.*);
                        }
                    },
                    // The serving provider already appears on the ctrl+o
                    // network record; nothing interactive consumes the event
                    // today. The batch drain frees the payload.
                    .provider_resolved => {},
                    .api_status_text => |text| {
                        resetStream(app, agent, false);
                        const status_state = app.shell.worker_status_state();
                        const was_api = status_state.* == .api;
                        status_state.set_api(text, .danger);
                        if (!was_api) diagnostics.recordRenderEvent(.status, "api_status", .{});
                        app.shell.render_requests.request(.footer);
                    },
                    .credential_refreshed => |credential| {
                        // During a wait for a sign-in, a credential comes only
                        // from a login another fx process saved, which the
                        // request now sends instead of this session's own
                        // sign-in.
                        // A stale event, dropped since the person signed out
                        // or chose another authority, closes no sign-in the
                        // person may have opened since.
                        const waited_for_sign_in = app.shell.worker_status_state().waitsForSignIn();
                        const outcome = try handlers.credential_refreshed(handlers.ctx, credential.*);
                        if (waited_for_sign_in and outcome == .taken) if (comptime @hasDecl(App, "closeRecoverySignInForStoredLogin")) {
                            if (agent == app.screenAgent()) try app.closeRecoverySignInForStoredLogin(credential.source);
                        };
                    },
                    .command_output => |chunk| {
                        try handlers.command_output(handlers.ctx, chunk.lifecycleId(), chunk.stream, chunk.text);
                    },
                    .command_output_complete => |lifecycle_id| {
                        try handlers.command_output_complete(handlers.ctx, lifecycle_id);
                    },
                    .turn_token_update => |update| {
                        applyTurnTokenProgress(app, agent, update);
                    },
                    .turn_phase_update => |update| {
                        applyTurnPhase(app, agent, update);
                    },
                    .turn_held_block_update => |held| {
                        applyTurnHeldBlock(app, agent, held.*);
                    },
                    .diff_block => |payload| {
                        // The handler takes the payload; the box is the drain's.
                        drain_owns_current = false;
                        const owned_payload = payload.*;
                        batch.alloc.destroy(payload);
                        try handlers.diff_block(handlers.ctx, owned_payload);
                    },
                    .context_compaction => |value| {
                        if (comptime @hasDecl(@TypeOf(agent.worker), "resolveContextCompaction")) {
                            agent.worker.resolveContextCompaction(
                                std.heap.c_allocator,
                                value.*,
                                handlers.ctx,
                                handlers.context_compaction,
                            );
                        } else {
                            try handlers.context_compaction(handlers.ctx, value.*);
                        }
                    },
                    .tool_lifecycle => |lifecycle| {
                        switch (lifecycle.*) {
                            .provisional => {
                                if (!try requireAssistantTextDrain(handlers)) {
                                    try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                                    drain_owns_current = false;
                                    break :events;
                                }
                            },
                            .authoritative_started => {
                                if (!try requireAssistantTextDrain(handlers)) {
                                    try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                                    drain_owns_current = false;
                                    break :events;
                                }
                                if (comptime @hasField(App, "authoritative_start_hold")) {
                                    if (app.authoritative_start_hold.shouldHold()) {
                                        const count = batch.claimedAndRemaining().len;
                                        try batch.giveBack(&agent.worker, false);
                                        if (app.authoritative_start_hold.claimHoldTrace()) {
                                            debug_trace.logf(
                                                "worker",
                                                "retained detached worker events reason=test_authoritative_start_held count={d}",
                                                .{count},
                                            );
                                        }
                                        drain_owns_current = false;
                                        break :events;
                                    }
                                }
                            },
                            .progress, .command_status, .terminal, .turn_finished => {},
                        }
                        if (comptime agents.hasAgentField(App, "child_run")) {
                            app_agents_runtime.Runtime(App).noteChildToolLifecycle(app, agent, lifecycle.*);
                        }
                        try applyToolLifecycle(app, agent, handlers.tool_lifecycle, lifecycle.*);
                    },
                    .finish_prompt => |finished| {
                        app_hooks_runtime.Runtime(App).dropPrompt(app, finished.turn_id);
                        var accepted = false;
                        errdefer if (!accepted) {
                            if (can_persist_finished) {
                                persistFinishedPrompt(app, agent, finished.*) catch {
                                    can_persist_finished = false;
                                };
                            } else {
                                debug_trace.logf("worker", "finished turn not persisted after earlier save failure", .{});
                                acknowledgeDroppedFinish(agent, finished.*, "not_persisted");
                            }
                        };
                        try flushPendingCommandOutputAtTurnBoundary(app, handlers);
                        const stream_before_reset = agent.stream;
                        resetStream(app, agent, false);
                        app.shell.render_requests.request(.footer);
                        const delivery = try handlers.append_history_turn(handlers.ctx, finished.*);
                        accepted = true;
                        switch (delivery) {
                            .retained => {
                                if (comptime @hasField(App, "pacer")) {
                                    app.pacer.attachDeferredStreamMetrics(
                                        stream_before_reset.turn_started_ms,
                                        stream_before_reset.token_progress,
                                    );
                                }
                            },
                            .commit_failed => |err| {
                                if (comptime agents.hasAgentField(App, "session_persistence")) {
                                    app_session_runtime.Runtime(App).recordShutdownFailure(agent, err);
                                }
                                can_persist_finished = false;
                                return err;
                            },
                            .settled => |result| switch (result) {
                                .committed => {},
                                .presentation_failed => |err| return err,
                            },
                        }
                    },
                    .session_grant => |grant| {
                        try handlers.session_grant(handlers.ctx, grant);
                    },
                    .error_text => |notice| {
                        if (!try requireAssistantTextDrain(handlers)) {
                            try retainClaimedEventAndSuffix(agent, &batch, "assistant_text_drain_blocked");
                            drain_owns_current = false;
                            break :events;
                        }
                        resetStream(app, agent, false);
                        if (comptime @hasField(App, "program_status")) {
                            if (notice.tone == .@"error" and reportsRunResult(app, agent)) app.program_status.noteFailure();
                        }
                        observeTokenPassDenial(app, notice.*);
                        app.shell.render_requests.request(.footer);
                        try handlers.error_text(handlers.ctx, notice.*);
                    },
                    .prompt_given_back => |given| try putGivenBackPrompt(app, agent, given.*),
                }
                applied = true;
            }

            lifecycle_cleanup_attempted = true;
            try handlers.tool_lifecycle.finish_batch(app.alloc);
        }

        /// Puts a prompt a turn gave back into its composer. Its session
        /// already left the turn out, so the prompt is the person's alone:
        /// it never replaces a draft typed meanwhile and is never dropped,
        /// but follows that draft, as a kept draft does
        /// (`own_draft.separator`). The session log keeps it as an unsent
        /// input until the draft file holds it (`holdInput`). A prompt of a
        /// session this agent no longer shows, or one the composer cannot
        /// take, stays in that log, and the session's next open restores it.
        /// A copy, whose turn keeps the prompt, goes only to an empty
        /// composer.
        fn putGivenBackPrompt(app: *App, agent: *AppAgent, given: worker_runtime.GivenBackPrompt) !void {
            if (given.copy != null) {
                if (!try placeGivenBackPrompt(app, agent, given.text, .when_empty)) {
                    debug_trace.logf("worker", "event=prompt_copy_skipped reason=not_placed kept_in=turn bytes={d}", .{given.text.len});
                }
                return;
            }
            const Session = app_session_runtime.Runtime(App);
            const has_session = comptime agents.hasAgentField(App, "session_persistence");
            if (comptime has_session) {
                if (given.session_id) |session_id| {
                    const active = Session.activeSessionId(agent);
                    if (active == null or !std.mem.eql(u8, active.?, session_id)) {
                        debug_trace.logf("worker", "event=given_back_prompt_left_in_log reason=session_changed bytes={d}", .{given.text.len});
                        return;
                    }
                }
            }
            var snapshot: ?app_hooks_runtime.PromptSnapshot = if (given.turn_id) |turn_id|
                app_hooks_runtime.Runtime(App).takePrompt(app, turn_id)
            else
                null;
            defer if (snapshot) |*owned| owned.deinit(app.alloc);
            const missing_snapshot_images = if (snapshot == null) std.mem.count(u8, given.text, "[Image #") else 0;
            defer if (missing_snapshot_images > 0) noteImagesMissing(app, missing_snapshot_images);
            if (snapshot) |*owned| {
                if (restorePromptSnapshot(app, agent, owned)) {
                    if (comptime has_session) {
                        if (given.input_id) |input_id| Session.holdInput(app, agent, input_id);
                    }
                    return;
                }
            }
            const placed = placeGivenBackPrompt(app, agent, given.text, .after_draft) catch |err| {
                if (snapshot) |owned| if (owned.images.len > 0) try noteImagesKeptOut(app, owned.images.len);
                return err;
            };
            if (!placed) {
                if (given.input_id == null) {
                    debug_trace.logf("worker", "event=given_back_prompt_dropped reason=not_placed bytes={d}", .{given.text.len});
                } else {
                    debug_trace.logf("worker", "event=given_back_prompt_left_in_log reason=not_placed bytes={d}", .{given.text.len});
                }
                if (comptime has_session) Session.noteGivenBackPromptNotPlaced(app, given.input_id != null);
                if (snapshot) |owned| if (owned.images.len > 0) try noteImagesKeptOut(app, owned.images.len);
                return;
            }
            if (snapshot) |owned| if (owned.images.len > 0) try noteImagesKeptOut(app, owned.images.len);
            if (comptime has_session) {
                if (given.input_id) |input_id| Session.holdInput(app, agent, input_id);
            }
        }

        fn noteImagesMissing(app: *App, images: usize) void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buf: [192]u8 = undefined;
            const body = std.mem.print(
                &buf,
                "The returned prompt's {d} image{s} did not come back.",
                .{ images, if (images == 1) "" else "s" },
            ) catch "The returned prompt's images did not come back.";
            app.writeDomainNotice(.{ .topic = "prompt", .tone = .warning, .body = body }, true) catch |err| {
                debug_trace.logf("input", "dropped images_missing notice err={s}", .{@errorName(err)});
            };
        }

        fn noteImagesKeptOut(app: *App, images: usize) !void {
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            var buf: [192]u8 = undefined;
            const body = std.mem.print(
                &buf,
                "The returned prompt came back after your draft, but its {d} image{s} could not go back into the draft.",
                .{ images, if (images == 1) "" else "s" },
            ) catch "The returned prompt came back after your draft without its images.";
            try app.writeDomainNotice(.{ .topic = "prompt", .tone = .warning, .body = body }, true);
        }

        fn restorePromptSnapshot(app: *App, agent: *AppAgent, snapshot: *const app_hooks_runtime.PromptSnapshot) bool {
            if (offScreen(app, agent)) {
                if (comptime !@hasField(App, "agent_on_screen")) return false;
                const draft = app_agents_runtime.Runtime(App).hiddenDraftOf(app, agent) orelse return false;
                if (!restoreIntoStash(app, agent, draft, snapshot)) return false;
                debug_trace.logf("hooks", "restored blocked prompt hidden raw={d} pastes={d} images={d}", .{ snapshot.raw_input.len, snapshot.pasted_blocks.len, snapshot.images.len });
                return true;
            }
            const input = &app.input_runtime;
            if (!input.composerHoldsInput() and agent.pending_images.items.len == 0) {
                input.textReplacementState().replace(app.alloc, snapshot.raw_input) catch return false;
                input.entities.pasted_blocks.clearRetainingCapacity();
                for (snapshot.pasted_blocks, 0..) |block, block_index| {
                    const text = app.alloc.dupe(u8, block.text) catch {
                        for (input.entities.pasted_blocks.items[0..block_index]) |*moved| app.alloc.free(moved.text);
                        input.entities.pasted_blocks.clearRetainingCapacity();
                        return false;
                    };
                    input.entities.pasted_blocks.append(app.alloc, .{
                        .id = block.id,
                        .text = text,
                        .line_count = block.line_count,
                        .span = block.span,
                    }) catch {
                        app.alloc.free(text);
                        for (input.entities.pasted_blocks.items[0..block_index]) |*moved| app.alloc.free(moved.text);
                        input.entities.pasted_blocks.clearRetainingCapacity();
                        return false;
                    };
                }
                input.entities.image_tokens.clearRetainingCapacity();
                input.entities.image_tokens.appendSlice(app.alloc, snapshot.image_tokens) catch return false;
                input.entities.next_paste_id = snapshot.next_paste_id;
                const images = types.dupeImageAttachmentSlice(app.alloc, snapshot.images) catch return false;
                agent.pending_images.deinit(app.alloc);
                agent.pending_images = std.ArrayList(types.ImageAttachment).fromOwnedSlice(images);
                input.composer_history.resetNavigation(app.alloc);
                syncSkillList(app);
                app.shell.render_requests.request(.footer);
                debug_trace.logf("hooks", "restored blocked prompt raw={d} pastes={d} images={d}", .{ snapshot.raw_input.len, snapshot.pasted_blocks.len, snapshot.images.len });
                return true;
            }
            return false;
        }

        fn restoreIntoStash(app: *App, agent: *AppAgent, draft: *composer_stash.State, snapshot: *const app_hooks_runtime.PromptSnapshot) bool {
            if (draft.holdsInput() or agent.pending_images.items.len != 0) return false;
            draft.edit.setText(app.alloc, snapshot.raw_input) catch return false;
            draft.edit_history.reset(app.alloc);
            draft.vertical_navigation.reset();
            draft.history_nav.deinit(app.alloc);
            draft.entities.deinit(app.alloc);
            draft.entities = .{};
            for (snapshot.pasted_blocks) |block| {
                const text = app.alloc.dupe(u8, block.text) catch {
                    draft.entities.deinit(app.alloc);
                    return false;
                };
                draft.entities.pasted_blocks.append(app.alloc, .{
                    .id = block.id,
                    .text = text,
                    .line_count = block.line_count,
                    .span = block.span,
                }) catch {
                    app.alloc.free(text);
                    draft.entities.deinit(app.alloc);
                    return false;
                };
            }
            draft.entities.image_tokens.appendSlice(app.alloc, snapshot.image_tokens) catch {
                draft.entities.deinit(app.alloc);
                return false;
            };
            draft.entities.next_paste_id = snapshot.next_paste_id;
            const images = types.dupeImageAttachmentSlice(app.alloc, snapshot.images) catch {
                draft.entities.deinit(app.alloc);
                return false;
            };
            agent.pending_images.deinit(app.alloc);
            agent.pending_images = std.ArrayList(types.ImageAttachment).fromOwnedSlice(images);
            return true;
        }

        /// Puts `prompt` after the person's own draft: in the composer, once
        /// the menus that borrow it close and history browsing gives the
        /// draft back, or in the draft a key entry or another screen set
        /// aside. False, changing nothing, when it does not fit, or a key
        /// field's line holds the composer and set no draft aside. With
        /// `.when_empty`, also false when that draft holds input.
        fn placeGivenBackPrompt(app: *App, agent: *AppAgent, prompt: []const u8, fill: PromptFill) !bool {
            const max_bytes = composerLimit(App);
            // The composer and its menus belong to the agent on screen. A
            // hidden agent's prompt goes to the draft that agent keeps until
            // it is on screen again.
            if (offScreen(app, agent)) {
                if (comptime !@hasField(App, "agent_on_screen")) return false;
                const draft = app_agents_runtime.Runtime(App).hiddenDraftOf(app, agent) orelse {
                    debug_trace.logf("input", "event=given_back_prompt_not_placed reason=no_hidden_draft prompt_bytes={d}", .{prompt.len});
                    return false;
                };
                const appended = draft.holdsInput();
                if (appended and fill == .when_empty) return notPlacedOverDraft(prompt);
                if (!try draft.appendToDraft(app.alloc, own_draft.separator, prompt, max_bytes)) return false;
                debug_trace.logf("input", "event=given_back_prompt_kept_with_hidden_agent prompt_bytes={d} appended={}", .{ prompt.len, appended });
                return true;
            }
            if (giveBackBorrowedComposer(app, "prompt_given_back")) app.shell.render_requests.request(.footer);
            if (comptime @hasField(@TypeOf(app.input_runtime), "model_picker_draft")) {
                if (app.input_runtime.model_picker_draft) |*set_aside| {
                    // Only a worker's Gemini key prompt whose field still takes
                    // keys keeps the draft set aside, and its line holds the
                    // composer until the field closes, so no key typed after
                    // this lands in the plain composer (RULES S3). The prompt
                    // waits in that draft, which comes back when it closes.
                    const appended = set_aside.draft.holdsInput();
                    if (appended and fill == .when_empty) return notPlacedOverDraft(prompt);
                    if (!try set_aside.draft.appendToDraft(app.alloc, own_draft.separator, prompt, max_bytes)) return false;
                    debug_trace.logf("worker", "event=given_back_prompt_kept_with_set_aside_draft prompt_bytes={d} appended={}", .{ prompt.len, appended });
                    return true;
                }
            }
            // A key field's line holds the composer, and text added to it
            // would end the field mid-key (RULES S3).
            if (app_session_runtime.Runtime(App).keyEntryHoldsComposer(app)) {
                debug_trace.logf("worker", "event=given_back_prompt_not_placed reason=key_entry prompt_bytes={d}", .{prompt.len});
                return false;
            }
            const input = &app.input_runtime;
            // History browsing would swap the prompt out on Up or Down.
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                try app_session_runtime.Runtime(App).returnToBrowsedDraft(app, agent, comptime agents.hasAgentField(App, "pending_images") and agents.hasAgentField(App, "next_image_id"));
            }
            if (!input.composerHoldsInput()) {
                // One fresh edit, so Undo and Down find nothing from before it.
                try input.textReplacementState().replace(app.alloc, prompt);
                input.composer_history.resetNavigation(app.alloc);
            } else if (fill == .when_empty) {
                return notPlacedOverDraft(prompt);
            } else {
                const existing_len = input.edit_state.input.items.len;
                _ = input.edit_state.setCursor(existing_len);
                const suffix = try std.mem.concat(app.alloc, u8, &.{ own_draft.separator, prompt });
                defer app.alloc.free(suffix);
                const inserted = try input.insertionState().insertSliceBounded(app.alloc, suffix, max_bytes);
                if (inserted == .limit_exceeded) return false;
                debug_trace.logf("worker", "event=given_back_prompt_appended prompt_bytes={d} draft_bytes={d}", .{ prompt.len, existing_len });
            }
            syncSkillList(app);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Where `placeGivenBackPrompt` puts a prompt in a draft that holds
        /// input: after it, or nowhere.
        const PromptFill = enum { after_draft, when_empty };

        fn notPlacedOverDraft(prompt: []const u8) bool {
            debug_trace.logf("worker", "event=given_back_prompt_not_placed reason=draft_occupied prompt_bytes={d}", .{prompt.len});
            return false;
        }

        fn composerLimit(comptime T: type) usize {
            if (comptime @hasDecl(T, "input_limits")) return T.input_limits.composer_bytes;
            return std.math.maxInt(usize);
        }

        fn syncSkillList(app: *App) void {
            if (comptime @hasDecl(App, "syncSkillListToDraft")) app.syncSkillListToDraft();
        }

        /// Closes every menu that holds the composer as its query, as Esc
        /// would, and gives back the draft that `/effort`, help, or the model
        /// picker set aside, so a failed or restored prompt meets the person's
        /// real draft and never lands in a menu's query. `reason` names the
        /// prompt in the trace. True when one closed.
        pub fn giveBackBorrowedComposer(app: *App, reason: []const u8) bool {
            if (comptime !@hasDecl(@TypeOf(app.input_runtime), "cancelEffortMenu")) return false;
            const agent = if (comptime agents.hasAgentField(App, "session_persistence")) agents.screenAgentOf(app) else {};
            return app_commands.Handlers(App).closeComposerMenus(app, agent, reason, .{});
        }

        /// Replaces what the TUI showed of an answer attempt that restarts:
        /// the transcript gives back what the attempt added, and its unshown
        /// text is dropped, so the new answer streams in its place. Returns
        /// false, changing nothing, when part of the attempt is final.
        fn replaceRestartedAttempt(app: *App) !bool {
            if (comptime !@hasDecl(@TypeOf(app.shell), "discardAssistantAttempt")) return false;
            if (!try app.shell.discardAssistantAttempt(app.alloc)) return false;
            if (comptime @hasField(App, "pacer")) app.pacer.discardPendingText();
            debug_trace.logf("worker", "restarted answer replaces the broken-off attempt", .{});
            return true;
        }

        fn flushPendingCommandOutputAtTurnBoundary(
            app: *App,
            handlers: WorkerEventHandlers,
        ) !void {
            const Shell = @TypeOf(app.shell);
            if (comptime !@hasDecl(Shell, "openCommandOutputLifecycleId")) return;
            const lifecycle_id = app.shell.openCommandOutputLifecycleId() orelse return;
            debug_trace.logf(
                "command_output",
                "finalizing open command output at turn boundary",
                .{},
            );
            try handlers.command_output_complete(handlers.ctx, lifecycle_id);
        }

        fn requireAssistantTextDrain(handlers: WorkerEventHandlers) !bool {
            return switch (try handlers.drain_assistant_text(handlers.ctx)) {
                .drained => true,
                .blocked => false,
            };
        }

        fn retainClaimedEventAndSuffix(
            agent: *AppAgent,
            batch: *DetachedWorkerEventBatch,
            reason: []const u8,
        ) !void {
            const count = batch.claimedAndRemaining().len;
            try batch.giveBack(&agent.worker, false);
            debug_trace.logf(
                "worker",
                "retained detached worker events reason={s} count={d}",
                .{ reason, count },
            );
        }

        /// Gives the claimed event and the rest back for the next drain, with
        /// the scan of the segment they continue.
        fn retainClaimedEventAndSuffixForBudget(
            agent: *AppAgent,
            batch: *DetachedWorkerEventBatch,
        ) !void {
            const count = batch.claimedAndRemaining().len;
            // Here the drain has not taken the claimed event yet, so on error
            // it goes back to the batch, which frees or keeps it.
            errdefer batch.next_unvisited -= 1;
            try batch.giveBack(&agent.worker, true);
            debug_trace.logf(
                "worker",
                "retained detached worker events reason=drain_time_budget count={d}",
                .{count},
            );
        }

        fn applyToolLifecycle(
            app: *App,
            agent: *AppAgent,
            presenter: activity_runtime.LifecyclePresenter,
            lifecycle: types.ToolLifecycleEvent,
        ) !void {
            const tool_work_active = switch (lifecycle) {
                .provisional, .authoritative_started, .progress, .command_status => true,
                .terminal, .turn_finished => false,
            };
            const transition = try presenter.apply(
                app.alloc,
                lifecycle,
            );
            if (comptime @hasField(App, "program_status")) {
                if (lifecycle == .turn_finished and reportsRunResult(app, agent)) app.program_status.noteTurnFinished(lifecycle.turn_finished.outcome);
            }
            if (comptime agents.hasAgentField(App, "child_run")) {
                if (lifecycle == .turn_finished) app_agents_runtime.Runtime(App).noteChildTurnFinished(app, agent, lifecycle.turn_finished);
            }
            if (lifecycle == .turn_finished) personal_shortcut_runtime.Runtime(App).reloadAfterTurn(app);
            if (comptime @hasField(App, "skills") and @hasDecl(@FieldType(App, "skills"), "forgetDraftRefresh")) {
                if (lifecycle == .turn_finished) app.skills.forgetDraftRefresh();
            }
            if (transition.applied_activity_kind) |kind| {
                applyToolActivity(&agent.stream, kind);
            }
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                switch (lifecycle) {
                    .terminal => {
                        if (transition.terminal_record) |record| {
                            app_session_runtime.Runtime(App).recordToolTerminal(
                                app,
                                agent,
                                lifecycle,
                                record.captured_command,
                            );
                        }
                    },
                    // A status is transient: the session keeps none.
                    .provisional, .authoritative_started, .progress, .command_status, .turn_finished => {},
                }
            }

            const focused_activity_kind = transition.snapshot.focused_activity_kind;
            if (tool_work_active) agent.stream.phase = .running;
            agent.stream.last_activity_kind = focused_activity_kind;
            if (transition.focus_changed()) {
                app.shell.render_requests.requestAnimationReset();
            }
            app.shell.render_requests.request(.footer);
        }

        /// A notice of AI Gateway's 403 for a team without an active Token
        /// Pass tells the model cache so. Only the typed flag counts, never
        /// the notice's text, which can quote a profile, hook, or MCP name.
        fn observeTokenPassDenial(app: *App, notice: types.SemanticNotice) void {
            if (comptime !@hasField(App, "model_cache")) return;
            if (!notice.gateway_no_active_token_pass) return;
            token_pass_runtime.Runtime(App).observeNoActivePass(app);
        }

        fn resetStream(app: *App, agent: *AppAgent, clear_route_recovery: bool) void {
            setReleasingCancelledHeld(agent, false);
            if (comptime @hasField(AppAgent, "cancel_line_entry_id")) agent.cancel_line_entry_id = 0;
            agent.stream = .{};
            if (comptime @hasDecl(@TypeOf(app.shell), "clearHeldBlockBuffer")) {
                if (!isSubagent(app, agent)) app.shell.clearHeldBlockBuffer();
            }
            if (clear_route_recovery) {
                if (comptime @hasDecl(@TypeOf(agent.worker), "noteRecoveryStatusShown")) agent.worker.noteRecoveryStatusShown();
                if (app.shell.worker_status_state().clear()) {
                    app.shell.render_requests.request(.footer);
                }
            }
            app.shell.resetCommandOutputDisplay(app.alloc, "worker inactive");
        }

        /// A piece of the reply reached the screen: text, a table, a code block, or a rule. The reply's stream and
        /// the process's metrics count it (`types.StreamState.chunks`, `types.Metrics.stream_chunks`).
        fn noteStreamedPiece(app: *App, agent: *AppAgent) void {
            agent.stream.chunks += 1;
            if (comptime @hasField(App, "metrics")) app.metrics.stream_chunks += 1;
        }

        fn applyToolActivity(stream: *types.StreamState, kind: types.ToolActivityKind) void {
            stream.chunks += 1;
            stream.last_activity_kind = kind;
            switch (kind) {
                .read => stream.read_count += 1,
                .list => stream.list_count += 1,
                .write => stream.write_count += 1,
                .edit => stream.edit_count += 1,
                .open => stream.open_count += 1,
                .command => stream.command_count += 1,
                .subagent => stream.subagent_count += 1,
                .mcp => stream.mcp_count += 1,
                .ask => {},
            }
        }

        fn applyTurnTokenProgress(app: *App, agent: *AppAgent, update: types.TurnTokenProgress) void {
            if (!agent.stream.active) return;

            const changed = !std.meta.eql(agent.stream.token_progress, update);
            agent.stream.token_progress = update;

            // An armed animation tick already repaints the label within 50ms.
            const animation_armed = app.shell.render_requests.animation_visible and
                app.shell.render_requests.animation_next_deadline_ms != 0;
            if (changed and !animation_armed) app.shell.render_requests.request(.footer);
        }

        fn applyTurnPhase(app: *App, agent: *AppAgent, update: types.TurnPhaseUpdate) void {
            if (!agent.stream.active or update.turn_id != agent.worker.activeTurnId()) return;
            if (update.step_id < agent.stream.phase_step_id) return;

            if (comptime agents.hasAgentField(App, "child_run")) {
                app_agents_runtime.Runtime(App).noteChildTurnPhase(app, agent, update);
            }
            agent.stream.phase = activity_status.shownTurnPhase(agent.stream.phase, update.phase);
            agent.stream.phase_step_id = update.step_id;
            if (agent.stream.phase != .generating) agent.stream.held_block = null;
            // Also when the phase stays: its first update comes as the turn's
            // first step begins, which ends the turn's wait to start, so the
            // row shows the turn's word at once.
            app.shell.render_requests.request(.footer);
        }

        fn applyTurnHeldBlock(app: *App, agent: *AppAgent, held: types.HeldBlockUpdate) void {
            if (!agent.stream.active) return;
            const changed = !std.meta.eql(agent.stream.held_block, held.progress);
            agent.stream.held_block = held.progress;
            if (comptime @hasDecl(@TypeOf(app.shell), "applyHeldBlockUpdate")) {
                if (!isSubagent(app, agent)) {
                    app.shell.applyHeldBlockUpdate(app.alloc, held) catch {};
                }
            }
            if (changed) app.shell.render_requests.request(.footer);
        }
    };
}

fn formatWebSearchProgress(alloc: std.mem.Allocator, progress: types.WebSearchProgress) ![]u8 {
    const query = switch (progress) {
        .query_started => |value| value,
        .results_received => |entry| entry.query,
    };
    const shown = try text_utils.encodeTerminalSafeLabel(alloc, query, 160, 120);
    defer alloc.free(shown);
    const style = shared_theme.current().tool_stdout_style;
    return switch (progress) {
        .query_started => alloc.print("● Searching\x1b[0m {s}{s}\x1b[0m", .{ style, shown }),
        .results_received => |entry| alloc.print(
            "● Found {d} result{s}\x1b[0m {s}{s}\x1b[0m",
            .{ entry.result_count, if (entry.result_count == 1) "" else "s", style, shown },
        ),
    };
}

fn formatWebFetchProgress(alloc: std.mem.Allocator, progress: types.WebFetchProgress) ![]u8 {
    const url = switch (progress) {
        .fetching, .converting => |value| value,
    };
    const shown = try text_utils.encodeTerminalSafeLabel(alloc, url, types.WebFetchCompletion.max_url_len, 120);
    defer alloc.free(shown);
    const style = shared_theme.current().tool_stdout_style;
    return switch (progress) {
        .fetching => alloc.print("● Fetching\x1b[0m {s}{s}\x1b[0m", .{ style, shown }),
        .converting => alloc.print("● Converting\x1b[0m {s}{s}\x1b[0m", .{ style, shown }),
    };
}

test "core.app_worker_runtime the Token Pass answer comes only from AI Gateway's typed denial, never a notice's text" {
    const token_pass = @import("../gateway/token_pass.zig");
    const TokenPassApp = struct {
        model_cache: struct {
            answers: usize = 0,
            last: ?token_pass.Answer = null,

            pub fn observeTokenPassAnswer(self: *@This(), answer: token_pass.Answer, _: []const u8) void {
                self.answers += 1;
                self.last = answer;
            }
        } = .{},
    };
    var app: TokenPassApp = .{};
    const quoted = "Profile worker lists requires an active Vercel Token Pass, which is not a tool fx has, so fx ignores it.";
    // A local warning or error that quotes AI Gateway's words records nothing.
    for ([_]types.NoticeTone{ .warning, .@"error" }) |tone| {
        Runtime(TokenPassApp).observeTokenPassDenial(&app, .{ .topic = "profile", .tone = tone, .body = quoted });
    }
    try std.testing.expectEqual(@as(usize, 0), app.model_cache.answers);

    // AI Gateway's own 403, which the request's code marks, records that the
    // team has no active pass, whatever the body says.
    Runtime(TokenPassApp).observeTokenPassDenial(&app, .{ .topic = "", .tone = .warning, .body = "API access denied", .gateway_no_active_token_pass = true });
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.answers);
    try std.testing.expectEqual(token_pass.Answer.no_pass, app.model_cache.last.?);
}

test "core.app_worker_runtime the web search row ends a wide query on a whole character with an ellipsis" {
    const alloc = std.testing.allocator;
    const wide = "\u{754c}";
    const emoji = "\u{1f600}";
    const Case = struct { query: []const u8, label: []const u8 };
    for ([_]Case{
        .{ .query = text_utils.repeat(wide, 61), .label = text_utils.repeat(wide, 52) ++ "..." },
        .{ .query = text_utils.repeat(emoji, 61), .label = text_utils.repeat(emoji, 39) ++ "..." },
    }) |case| {
        const style = shared_theme.current().tool_stdout_style;
        const searching = try formatWebSearchProgress(alloc, .{ .query_started = case.query });
        defer alloc.free(searching);
        const want_searching = try std.mem.concat(alloc, u8, &.{ "● Searching\x1b[0m ", style, case.label, "\x1b[0m" });
        defer alloc.free(want_searching);
        try std.testing.expectEqualStrings(want_searching, searching);
        const found = try formatWebSearchProgress(alloc, .{ .results_received = .{ .query = case.query, .result_count = 1 } });
        defer alloc.free(found);
        const want_found = try std.mem.concat(alloc, u8, &.{ "● Found 1 result\x1b[0m ", style, case.label, "\x1b[0m" });
        defer alloc.free(want_found);
        try std.testing.expectEqualStrings(want_found, found);
    }
}

test "core.app_worker_runtime web progress labels keep the non-bold status style" {
    const alloc = std.testing.allocator;
    const searching = try formatWebSearchProgress(alloc, .{ .query_started = @constCast("zig terminal") });
    defer alloc.free(searching);
    const results = try formatWebSearchProgress(alloc, .{ .results_received = .{
        .query = @constCast("zig terminal"),
        .result_count = 2,
    } });
    defer alloc.free(results);
    const fetching = try formatWebFetchProgress(alloc, .{ .fetching = @constCast("https://example.com") });
    defer alloc.free(fetching);
    const converting = try formatWebFetchProgress(alloc, .{ .converting = @constCast("https://example.com") });
    defer alloc.free(converting);
    const cases = [_][]u8{
        searching,
        results,
        fetching,
        converting,
    };

    for (cases) |label| {
        try std.testing.expect(std.mem.find(u8, label, "\x1b[1m") == null);
    }
    try std.testing.expectEqualStrings(
        "● Searching\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "zig terminal\x1b[0m",
        cases[0],
    );
    try std.testing.expectEqualStrings(
        "● Found 2 results\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "zig terminal\x1b[0m",
        cases[1],
    );
    try std.testing.expectEqualStrings(
        "● Fetching\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "https://example.com\x1b[0m",
        cases[2],
    );
    try std.testing.expectEqualStrings(
        "● Converting\x1b[0m " ++ shared_theme.fx_dark.tool_stdout_style ++ "https://example.com\x1b[0m",
        cases[3],
    );
}

const WebProgressSafetyHelper = struct {
    const max_payload_bytes: usize = 1024;
    const suffix = "\x1b[0m";

    fn isDisallowedCodepoint(cp: u21) bool {
        return cp < 0x20 or
            cp == 0x7f or
            (cp >= 0x80 and cp <= 0x9f) or
            cp == 0x061c or
            (cp >= 0x200b and cp <= 0x200f) or
            (cp >= 0x2028 and cp <= 0x202e) or
            (cp >= 0x2060 and cp <= 0x206f) or
            cp == 0xfeff or
            (cp >= 0xe0000 and cp <= 0xe007f) or
            (cp >= 0xe0100 and cp <= 0xe01ef);
    }

    fn expectSafePayload(alloc: std.mem.Allocator, rendered: []const u8, heading: []const u8) ![]const u8 {
        const prefix = try alloc.print("● {s}\x1b[0m {s}", .{ heading, shared_theme.current().tool_stdout_style });
        defer alloc.free(prefix);
        try std.testing.expect(std.mem.startsWith(u8, rendered, prefix));
        try std.testing.expect(std.mem.endsWith(u8, rendered[prefix.len..], suffix));
        const payload = rendered[prefix.len .. rendered.len - suffix.len];
        try std.testing.expect(payload.len <= max_payload_bytes);
        try std.testing.expect(std.unicode.utf8ValidateSlice(payload));
        var iter = std.unicode.Utf8View.initUnchecked(payload).iterator();
        while (iter.nextCodepoint()) |cp| {
            try std.testing.expect(!isDisallowedCodepoint(cp));
        }
        return payload;
    }
};

test "core.app_worker_runtime web progress terminal safety encodes search query controls, C1, and BiDi" {
    const alloc = std.testing.allocator;
    const long_csi = "\x1b[" ++ text_utils.repeat("1;", 20) ++ "1mprobe";
    const cases = [_][]const u8{
        "alpha\x1b[31mred\x1b[0m",
        long_csi,
        "topic\x1b]0;window-title\x07tail",
        "topic\x1b]2;window-title\x1b\\tail",
        "line1\r\nline2\x07\x00\x7f",
        "c1\xc2\x9b31mred\xc2\x9d0;title",
        "safe\u{202e}txt\u{202c}\u{2066}iso\u{2069}\u{061c}",
        "tag\u{e0041}\u{feff}\u{200b}\u{2028}\u{2029}",
        "bad\xff\xc3(end",
    };

    for (cases, 0..) |query, idx| {
        const searching = try formatWebSearchProgress(alloc, .{ .query_started = query });
        defer alloc.free(searching);
        const search_payload = try WebProgressSafetyHelper.expectSafePayload(alloc, searching, "Searching");
        if (idx == 0) {
            try std.testing.expect(std.mem.find(u8, search_payload, "alpha") != null);
            try std.testing.expect(std.mem.find(u8, search_payload, "red") != null);
            try std.testing.expect(std.mem.find(u8, search_payload, "\\x1b") != null);
        }

        const counts = [_]struct { n: usize, heading: []const u8 }{
            .{ .n = 0, .heading = "Found 0 results" },
            .{ .n = 1, .heading = "Found 1 result" },
            .{ .n = 3, .heading = "Found 3 results" },
        };
        for (counts) |count| {
            const found = try formatWebSearchProgress(alloc, .{ .results_received = .{
                .query = query,
                .result_count = count.n,
            } });
            defer alloc.free(found);
            _ = try WebProgressSafetyHelper.expectSafePayload(alloc, found, count.heading);
        }
    }
}

test "core.app_worker_runtime web progress terminal safety bounds zero-width and combining runs" {
    const alloc = std.testing.allocator;
    const zwsp_run = "a" ++ text_utils.repeat("\u{200b}", 4096) ++ "b";
    const combining_run = "e" ++ text_utils.repeat("\u{0301}", 4096) ++ "z";
    const combining_url = "https://example.com/" ++ text_utils.repeat("\u{0301}", 4096);

    for ([_][]const u8{ zwsp_run, combining_run }) |query| {
        const searching = try formatWebSearchProgress(alloc, .{ .query_started = query });
        defer alloc.free(searching);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, searching, "Searching");

        const found = try formatWebSearchProgress(alloc, .{ .results_received = .{
            .query = query,
            .result_count = 2,
        } });
        defer alloc.free(found);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, found, "Found 2 results");
    }

    for ([_][]const u8{ zwsp_run, combining_url }) |url| {
        const fetching = try formatWebFetchProgress(alloc, .{ .fetching = url });
        defer alloc.free(fetching);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, fetching, "Fetching");

        const converting = try formatWebFetchProgress(alloc, .{ .converting = url });
        defer alloc.free(converting);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, converting, "Converting");
    }
}

test "core.app_worker_runtime web progress terminal safety encodes fetch URL controls, C1, and BiDi" {
    const alloc = std.testing.allocator;
    const cases = [_][]const u8{
        "https://example.com/\x1b[31mred\x1b[0m",
        "https://example.com/\x1b]0;title\x07path",
        "https://example.com/a\xc2\x9b31mb",
        "https://example.com/doc\u{202e}txt",
        "https://example.com/a\r\nb\x07\x7f",
        "https://example.com/bad\xff\xc2",
    };

    for (cases, 0..) |url, idx| {
        const fetching = try formatWebFetchProgress(alloc, .{ .fetching = url });
        defer alloc.free(fetching);
        const fetch_payload = try WebProgressSafetyHelper.expectSafePayload(alloc, fetching, "Fetching");
        if (idx == 0) {
            try std.testing.expect(std.mem.find(u8, fetch_payload, "\\x1b") != null);
        }

        const converting = try formatWebFetchProgress(alloc, .{ .converting = url });
        defer alloc.free(converting);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, converting, "Converting");
    }
}

test "core.app_worker_runtime web progress terminal safety seeded fuzz holds invariants" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5a7e_9c31_d402_8f1b);
    const rng = prng.random();
    const fragments = [_][]const u8{
        "query",
        " ",
        "\x1b[31m",
        "\x1b[",
        "1;",
        "\x1b]0;t\x07",
        "\x1b\\",
        "\r",
        "\n",
        "\t",
        "\x00",
        "\x07",
        "\x7f",
        "\xc2\x9b",
        "\xc2\x9d",
        "\xc2\x85",
        "\u{202e}",
        "\u{2066}",
        "\u{061c}",
        "\u{200b}",
        "\u{0301}",
        "\u{feff}",
        "\u{e0041}",
        "\u{754c}",
        "\u{1f600}",
        "\xff",
        "\xc3",
    };

    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);

    for (0..500) |iter| {
        input.clearRetainingCapacity();
        const target_len = rng.intRangeAtMost(usize, 0, if (iter % 10 == 0) 2048 else 256);
        while (input.items.len < target_len) {
            if (rng.uintLessThan(u8, 4) == 0) {
                try input.append(alloc, rng.int(u8));
            } else {
                const frag = fragments[rng.uintLessThan(usize, fragments.len)];
                const remaining = target_len - input.items.len;
                try input.appendSlice(alloc, frag[0..@min(frag.len, remaining)]);
            }
        }
        const raw = input.items;

        const searching = try formatWebSearchProgress(alloc, .{ .query_started = raw });
        defer alloc.free(searching);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, searching, "Searching");

        const found = try formatWebSearchProgress(alloc, .{ .results_received = .{
            .query = raw,
            .result_count = iter,
        } });
        defer alloc.free(found);
        const heading = try alloc.print("Found {d} result{s}", .{ iter, if (iter == 1) "" else "s" });
        defer alloc.free(heading);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, found, heading);

        const fetching = try formatWebFetchProgress(alloc, .{ .fetching = raw });
        defer alloc.free(fetching);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, fetching, "Fetching");

        const converting = try formatWebFetchProgress(alloc, .{ .converting = raw });
        defer alloc.free(converting);
        _ = try WebProgressSafetyHelper.expectSafePayload(alloc, converting, "Converting");
    }
}

const FakeSnapshot = struct {
    processing: bool = false,
    active_turn_id: u64 = 0,
    queued_count: usize = 0,
    pending_event_count: usize = 0,
    cancel_requested: bool = false,
    cancel_continues_turn: bool = false,
    pending_permission_request: ?permission_request.OwnedPermissionRequest = null,
    pending_permission_review: ?worker_runtime.PendingPermissionReview = null,

    fn deinit(self: FakeSnapshot, alloc: std.mem.Allocator) void {
        if (self.pending_permission_request) |request| {
            var owned = request;
            owned.deinit(alloc);
        }
    }
};

const FakeQuestionSnapshot = struct {
    entries: []const u8 = "",
    source: worker_runtime.QuestionPromptSource = .agent_question,

    fn deinit(self: FakeQuestionSnapshot, alloc: std.mem.Allocator) void {
        _ = self;
        _ = alloc;
    }
};

const FakeWorker = struct {
    compaction: @import("../output/compaction_activity.zig").State = .{},
    recovery_sign_in_waiting: bool = false,
    compaction_reads: usize = 0,

    worker_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    events: worker_runtime.WorkerEventQueue = .{},
    head_segment: ?HeadSegmentProgress = null,
    drain_continuation_due: bool = false,
    queued_count: usize = 0,
    processing: bool = false,
    cancel_continues_turn: bool = false,
    pending_permission_request: ?permission_request.PermissionRequest = null,
    pending_permission_review: ?*const diff_mod.FileReview = null,
    pending_question: bool = false,
    pending_question_source: worker_runtime.QuestionPromptSource = .agent_question,
    active_turn_id: u64 = 1,
    propagated_history_turns: usize = 0,
    propagated_grants: usize = 0,
    reset_cancel_after_take_events: bool = false,
    admission_snapshot: worker_runtime.InteractiveAdmissionSnapshot = .open,
    /// Finished turns the app told this worker it dropped without saving.
    dropped_finishes: usize = 0,
    committed_finishes: usize = 0,

    pub fn setRecoverySignInWaiting(self: *FakeWorker, waiting: bool) void {
        self.recovery_sign_in_waiting = waiting;
    }

    pub fn recoverySignInWaiting(self: *const FakeWorker) bool {
        return self.recovery_sign_in_waiting;
    }

    pub fn requestRecoveryContinue(self: *FakeWorker) void {
        self.recovery_sign_in_waiting = false;
    }

    pub fn noteDrainDeferred(self: *FakeWorker) void {
        if (self.events.pending().len > 0) self.drain_continuation_due = true;
    }

    pub fn acknowledgeFinishDropped(self: *FakeWorker, _: []const u8) void {
        self.dropped_finishes += 1;
    }

    pub fn acknowledgeFinishCommitted(self: *FakeWorker) void {
        self.committed_finishes += 1;
    }

    pub fn compactionActivitySnapshot(self: *FakeWorker) @import("../output/compaction_activity.zig").Snapshot {
        self.compaction_reads += 1;
        return self.compaction.snapshot;
    }

    pub fn expireCompactionActivity(self: *FakeWorker, id: @import("../output/compaction_activity.zig").OperationId, revision: u64, now_ms: i64) bool {
        return self.compaction.expire(id, revision, now_ms);
    }

    fn deinit(self: *FakeWorker) void {
        for (self.events.pending()) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        self.events.deinit(std.heap.c_allocator);
    }

    fn pushEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        const owned = try worker_runtime.dupeWorkerEvent(alloc, event);
        errdefer worker_runtime.freeWorkerEvent(alloc, owned);
        try self.pushOwnedEvent(alloc, owned);
    }

    fn pushOwnedEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        try self.events.append(alloc, event);
    }

    fn giveBackEvents(
        self: *FakeWorker,
        alloc: std.mem.Allocator,
        events: std.ArrayList(WorkerEvent),
        first: usize,
        give_back: worker_runtime.GiveBack,
    ) !void {
        try self.events.giveBack(alloc, events, first);
        self.head_segment = give_back.head_segment;
        if (give_back.budget_stop) self.drain_continuation_due = true;
    }

    fn takeDrainContinuationDue(self: *FakeWorker) bool {
        defer self.drain_continuation_due = false;
        return self.drain_continuation_due;
    }

    fn takeEvents(self: *FakeWorker) std.ArrayList(WorkerEvent) {
        self.noteTaken();
        return self.events.takeAll();
    }

    fn takeEventBatch(self: *FakeWorker) worker_runtime.WorkerEventBatch {
        const cancel_requested = self.worker_cancel_requested.load(.seq_cst);
        defer self.head_segment = null;
        self.noteTaken();
        const taken = self.events.take();
        return .{
            .events = taken.events,
            .start = taken.start,
            .cancelled_turn_id = if (cancel_requested and self.active_turn_id != 0) self.active_turn_id else null,
            .head_segment = self.head_segment,
        };
    }

    fn noteTaken(self: *FakeWorker) void {
        if (!self.reset_cancel_after_take_events) return;
        self.reset_cancel_after_take_events = false;
        self.worker_cancel_requested.store(false, .seq_cst);
    }

    fn snapshotState(self: *FakeWorker, alloc: std.mem.Allocator) !FakeSnapshot {
        return .{
            .processing = self.processing,
            .active_turn_id = self.active_turn_id,
            .queued_count = self.queued_count,
            .pending_event_count = self.events.pending().len,
            .cancel_requested = self.worker_cancel_requested.load(.seq_cst),
            .cancel_continues_turn = self.cancel_continues_turn,
            .pending_permission_request = if (self.pending_permission_request) |request|
                try permission_request.OwnedPermissionRequest.dupe(alloc, request)
            else
                null,
            .pending_permission_review = if (self.pending_permission_request) |request|
                if (self.pending_permission_review) |review|
                    .{
                        .request_id = request.id,
                        .review = review,
                    }
                else
                    null
            else
                null,
        };
    }

    /// A copy of the review the pending request waits on, as
    /// `WorkerRuntime.copyPendingReview` gives the app one.
    pub fn copyPendingReview(self: *FakeWorker, alloc: std.mem.Allocator, request_id: u64) std.mem.Allocator.Error!?diff_mod.OwnedReview {
        const request = self.pending_permission_request orelse return null;
        if (request.id != request_id) return null;
        const review = self.pending_permission_review orelse return null;
        return try diff_mod.OwnedReview.init(alloc, review);
    }

    pub fn interactiveAdmissionSnapshot(self: *FakeWorker) worker_runtime.InteractiveAdmissionSnapshot {
        return self.admission_snapshot;
    }

    fn snapshotPendingQuestionBatch(self: *FakeWorker, alloc: std.mem.Allocator) !?FakeQuestionSnapshot {
        _ = alloc;
        return if (self.pending_question) FakeQuestionSnapshot{
            .source = self.pending_question_source,
        } else null;
    }

    fn syncQueuedPromptModel(self: *FakeWorker, alloc: std.mem.Allocator, model: []const u8) !void {
        _ = self;
        _ = alloc;
        _ = model;
    }

    fn syncQueuedPromptPermissionSnapshot(self: *FakeWorker, snapshot: worker_runtime.PermissionSnapshot) void {
        _ = self;
        _ = snapshot;
    }

    fn syncQueuedPromptPermissionState(self: *FakeWorker, alloc: std.mem.Allocator, grants: []const types.PermissionGrant, snapshot: worker_runtime.PermissionSnapshot) !void {
        _ = self;
        _ = alloc;
        _ = grants;
        _ = snapshot;
    }

    fn activeTurnId(self: *FakeWorker) u64 {
        return self.active_turn_id;
    }

    pub fn propagateHistoryTurn(self: *FakeWorker, alloc: std.mem.Allocator, turn: types.HistoryTurn, max_history_turns: usize) !void {
        _ = alloc;
        _ = turn;
        _ = max_history_turns;
        self.propagated_history_turns += 1;
    }

    pub fn propagateGrant(self: *FakeWorker, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = alloc;
        _ = tool_name;
        _ = target_path;
        self.propagated_grants += 1;
    }
};

const FakeApprovalPrompt = struct {
    sync_count: usize = 0,
    force_active: bool = false,
    request: ?permission_request.OwnedPermissionRequest = null,
    review: ?diff_mod.OwnedReview = null,
    /// The review the owned copy was taken from, only to tell one review from
    /// another, as `ApprovalPrompt` does.
    review_source: ?*const diff_mod.FileReview = null,
    review_request_id: u64 = 0,

    fn deinit(self: *FakeApprovalPrompt, alloc: std.mem.Allocator) void {
        if (self.request) |*request| request.deinit(alloc);
        self.request = null;
        self.clearReview(alloc);
    }

    fn clearReview(self: *FakeApprovalPrompt, alloc: std.mem.Allocator) void {
        if (self.review) |*owned| owned.deinit(alloc);
        self.review = null;
        self.review_source = null;
        self.review_request_id = 0;
    }

    fn syncRequest(
        self: *FakeApprovalPrompt,
        alloc: std.mem.Allocator,
        request: ?permission_request.PermissionRequest,
    ) permission_request.RequestCloneError!bool {
        self.sync_count += 1;
        if (request) |value| {
            const owned = try permission_request.OwnedPermissionRequest.dupe(alloc, value);
            if (self.request) |*current| current.deinit(alloc);
            self.request = owned;
            return true;
        }
        const changed = self.request != null;
        if (self.request) |*current| current.deinit(alloc);
        self.request = null;
        self.clearReview(alloc);
        return changed;
    }

    fn reviewCopyMatches(self: *const FakeApprovalPrompt, request_id: u64, source: ?*const diff_mod.FileReview) bool {
        return self.review_request_id == request_id and self.review_source == source;
    }

    /// Takes `review` as this fake's copy, freeing it when it cannot keep it,
    /// as `ApprovalPrompt.adoptReview` does.
    pub fn adoptReview(
        self: *FakeApprovalPrompt,
        alloc: std.mem.Allocator,
        request_id: ?u64,
        source: ?*const diff_mod.FileReview,
        review: ?diff_mod.OwnedReview,
    ) bool {
        var incoming = review;
        const keeps = if (request_id) |id|
            if (self.request) |request| request.id == id else false
        else
            false;
        if (!keeps) {
            if (incoming) |*owned| owned.deinit(alloc);
            const changed = self.review != null;
            self.clearReview(alloc);
            return changed;
        }
        self.clearReview(alloc);
        self.review = incoming;
        self.review_source = source;
        self.review_request_id = if (incoming == null) 0 else request_id.?;
        return true;
    }

    fn isActive(self: FakeApprovalPrompt) bool {
        return self.force_active or self.request != null;
    }
};

const question_prompt = @import("../agent/question_prompt.zig");

const FakeQuestionPrompt = struct {
    active: bool = false,
    activate_on_sync: bool = true,
    sync_count: usize = 0,
    clear_count: usize = 0,
    question: []const u8 = "",
    options: []const question_prompt.OwnedQuestionOption = &.{},
    entry_count: usize = 1,

    fn projection(self: *const FakeQuestionPrompt) ?question_prompt.Projection {
        if (!self.active) return null;
        return .{
            .current_entry = .{
                .question = self.question,
                .options = self.options,
                .choice_index = 0,
                .freeform_buffer = "",
                .freeform_cursor = 0,
            },
            .current_index = 0,
            .entry_count = self.entry_count,
        };
    }

    fn syncFrom(self: *FakeQuestionPrompt, alloc: std.mem.Allocator, entries: anytype) !void {
        _ = alloc;
        _ = entries;
        self.sync_count += 1;
        self.active = self.activate_on_sync;
    }

    fn discard(
        self: *FakeQuestionPrompt,
        alloc: std.mem.Allocator,
        reason: []const u8,
    ) void {
        _ = alloc;
        _ = reason;
        self.clear_count += 1;
        self.active = false;
    }

    fn isActive(self: FakeQuestionPrompt) bool {
        return self.active;
    }
};

const FakeCommandOutputDisplay = struct {
    touched: bool = false,
};

const FakeShell = struct {
    command_output_display: FakeCommandOutputDisplay = .{},
    shimmer_active: bool = false,
    loading_marker_active: bool = false,
    native_history_active: bool = false,
    render_requests: render_request.RenderRequestState = .{},
    lifecycle: transcript_runtime.TranscriptRuntime = .{
        .layout = .{
            .rows = 24,
            .cols = 80,
            .content_bottom = 20,
            .divider_top_row = 21,
            .input_row = 22,
            .divider_bottom_row = 23,
            .hint_row = 24,
        },
    },
    raw_entries: std.ArrayList([]u8) = .empty,
    updated_entries: usize = 0,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    trim_calls: usize = 0,
    fail_next_update: bool = false,

    fn deinit(self: *FakeShell, alloc: std.mem.Allocator) void {
        self.lifecycle.deinit(alloc);
        for (self.raw_entries.items) |entry| alloc.free(entry);
        self.raw_entries.deinit(alloc);
    }

    fn nativeHistoryActive(self: *const FakeShell) bool {
        return self.native_history_active;
    }

    fn trimTrailingBlankLines(self: *FakeShell) void {
        self.trim_calls += 1;
    }

    fn appendRawTranscriptEntry(self: *FakeShell, alloc: std.mem.Allocator, line: []const u8) !u32 {
        try self.raw_entries.append(alloc, try alloc.dupe(u8, line));
        return @intCast(self.raw_entries.items.len);
    }

    fn appendRawTranscriptEntryClassified(self: *FakeShell, alloc: std.mem.Allocator, line: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendRawTranscriptEntry(alloc, line);
    }

    fn updateRawBytesEntry(self: *FakeShell, alloc: std.mem.Allocator, entry_id: u32, line: []const u8) !bool {
        const index = entry_id - 1;
        alloc.free(self.raw_entries.items[index]);
        self.raw_entries.items[index] = try alloc.dupe(u8, line);
        self.updated_entries += 1;
        return true;
    }

    fn setRawEntryClass(self: *FakeShell, entry_id: u32, class: transcript_runtime.RawEntryClass) bool {
        _ = entry_id;
        self.last_class = class;
        return true;
    }

    pub fn applyToolLifecycle(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        if (self.fail_next_update) {
            switch (event) {
                .progress, .terminal, .turn_finished => {
                    self.fail_next_update = false;
                    return error.InjectedTranscriptUpdateFailure;
                },
                .provisional, .authoritative_started, .command_status => {},
            }
        }
        return self.lifecycle.applyToolLifecycle(alloc, event);
    }

    pub fn finishLifecycleBatch(
        self: *FakeShell,
        alloc: std.mem.Allocator,
    ) !void {
        return self.lifecycle.finishLifecycleBatch(alloc);
    }

    pub fn activityProjection(
        self: *const FakeShell,
    ) activity_runtime.ActivityProjection {
        return self.lifecycle.activityProjection();
    }

    pub fn worker_status_state(self: *FakeShell) *worker_status.State {
        return self.lifecycle.worker_status_state();
    }

    pub fn focusedToolEntryId(self: *const FakeShell) ?u32 {
        return self.lifecycle.focusedToolEntryId();
    }

    pub fn focusedToolActivityKind(
        self: *const FakeShell,
    ) ?types.ToolActivityKind {
        return self.lifecycle.focusedToolActivityKind();
    }

    pub fn activeToolActivityCount(self: *const FakeShell) usize {
        return self.lifecycle.activeToolActivityCount();
    }

    fn toolActivityRecord(
        self: *const FakeShell,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        return self.lifecycle.toolActivityRecord(id);
    }

    fn toolActivityRecordCount(self: *const FakeShell) usize {
        return self.lifecycle.toolActivityRecordCount();
    }

    fn toolStatusEntryLabel(self: *const FakeShell, entry_id: u32) ?[]const u8 {
        return self.lifecycle.toolStatusEntryLabel(entry_id);
    }

    fn finalizedToolTurnWatermark(self: *const FakeShell) u64 {
        return self.lifecycle.finalizedToolTurnWatermark();
    }

    fn lifecyclePinCount(self: *const FakeShell) usize {
        return self.lifecycle.lifecyclePinCount();
    }

    fn replaceableEntryId(self: *FakeShell) ?u32 {
        _ = self;
        return null;
    }

    fn resetCommandOutputDisplay(self: *FakeShell, alloc: std.mem.Allocator, reason: []const u8) void {
        _ = alloc;
        _ = reason;
        self.command_output_display = .{};
    }

    pub fn openCommandOutputLifecycleId(self: *const FakeShell) ?types.ToolLifecycleId {
        return self.lifecycle.openCommandOutputLifecycleId();
    }
};

const FakePacer = struct {
    flushed: usize = 0,
    completed_assistant_presentation_tail: bool = false,
    deferred_presentation: ?assistant_pacer.DeferredPresentation = null,
    deferred_started_ns: ?i128 = null,

    fn hasCompletedAssistantPresentationTail(self: *const FakePacer) bool {
        return self.completed_assistant_presentation_tail;
    }

    fn hasPending(self: *const FakePacer) bool {
        return self.deferred_presentation != null;
    }

    fn attachDeferredStreamMetrics(_: *FakePacer, _: ?i64, _: ?types.TurnTokenProgress) void {}

    fn takeDeferredSaveFailure(_: *FakePacer) ?anyerror {
        return null;
    }
};

const FakeSubagents = struct {
    view_active: bool = false,
    child_busy: bool = false,
    child_shell: FakeShell = .{},
    child_render_requests: render_request.RenderRequestState = .{},

    fn isViewActive(self: FakeSubagents) bool {
        return self.view_active;
    }

    fn activeRenderRequests(self: *FakeSubagents) *render_request.RenderRequestState {
        return &self.child_render_requests;
    }

    fn deinit(self: *FakeSubagents, alloc: std.mem.Allocator) void {
        self.child_shell.deinit(alloc);
    }
};

const FakeApp = struct {
    alloc: std.mem.Allocator,
    drain_costs: EventCosts = .{},
    main_agent: struct {
        approval_prompt: FakeApprovalPrompt = .{},
        question_prompt: FakeQuestionPrompt = .{},
        session_persistence: app_session_runtime.Persistence = .{},
        worker: FakeWorker = .{},
        stream: types.StreamState = .{},
        session_title: std.ArrayList(u8) = .empty,
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
    } = .{},
    hooks: app_hooks_runtime.Runtime(FakeApp).State = .{},
    approval_screen: interaction_state.ApprovalScreenState = .{},
    input_runtime: InputRuntime = .{},
    shell: FakeShell = .{},
    pacer: FakePacer = .{},
    subagents: FakeSubagents = .{},
    metrics: types.Metrics = .{},
    should_exit: bool = false,
    frame_commits: usize = 0,
    transcript: std.ArrayList(u8) = .empty,
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    attention_count: usize = 0,
    last_attention_turn_id: u64 = 0,
    last_attention_kind: ?@import("../notifications/notification_contract.zig").AttentionKind = null,
    persisted_finishes: std.ArrayList(types.FinishedPrompt) = .empty,
    finish_persistence_error: ?anyerror = null,
    program_status: program_status.Reporter = .{},
    program_status_reports: std.ArrayList(u8) = .empty,
    program_status_capture_failed: bool = false,
    terminal_progress: terminal_progress.Reporter = .{},
    terminal_progress_reports: std.ArrayList(u8) = .empty,
    terminal_progress_capture_failed: bool = false,
    /// Lets the session runtime set the terminal title in tests, as the app does.
    selected_model: std.ArrayList(u8) = .empty,
    terminal_title_label: [160]u8 = undefined,
    terminal_title_label_len: usize = 0,
    /// Each sign-in a login another fx process saved closed on screen.
    stored_login_sign_in_closes: std.ArrayList(credentials.Source) = .empty,
    /// How many times `drainEvents` opened a recovery sign-in.
    recovery_sign_in_starts: usize = 0,
    /// The one approval request id the parent is to answer, as the app's
    /// `approvalWaitsOnPerson` reads it from the shown prompt.
    parent_routed_request: ?u64 = null,

    fn init(alloc: std.mem.Allocator) FakeApp {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FakeApp) void {
        for (self.persisted_finishes.items) |finished| types.freeFinishedPrompt(self.alloc, finished);
        self.persisted_finishes.deinit(self.alloc);
        self.program_status_reports.deinit(self.alloc);
        self.terminal_progress_reports.deinit(self.alloc);
        self.agent().session_persistence.deinit(self.alloc);
        self.agent().worker.deinit();
        self.agent().approval_prompt.deinit(self.alloc);
        self.agent().session_title.deinit(self.alloc);
        for (self.agent().pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        self.agent().pending_images.deinit(self.alloc);
        app_hooks_runtime.Runtime(FakeApp).deinitPrompts(self);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.subagents.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.stored_login_sign_in_closes.deinit(self.alloc);
    }

    pub fn screenAgent(self: *FakeApp) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn closeRecoverySignInForStoredLogin(self: *FakeApp, source: credentials.Source) !void {
        try self.stored_login_sign_in_closes.append(self.alloc, source);
    }

    pub fn beginRecoverySignIn(self: *FakeApp, _: anytype) !void {
        self.recovery_sign_in_starts += 1;
    }

    fn pacerCallbacks(self: *FakeApp) void {
        _ = self;
    }

    pub fn appendFinishedPrompt(self: *FakeApp, finished: types.FinishedPrompt) !void {
        defer self.agent().worker.acknowledgeFinishCommitted();
        if (self.finish_persistence_error) |err| return err;
        const owned = try types.dupeFinishedPrompt(self.alloc, finished);
        errdefer types.freeFinishedPrompt(self.alloc, owned);
        try self.persisted_finishes.append(self.alloc, owned);
        if (finished.snapshot_file_ownership) |ownership| ownership.transfer();
    }

    fn writeTranscript(self: *FakeApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, _: bool) !void {
        try self.transcript.appendSlice(self.alloc, notice.topic);
        try self.transcript.appendSlice(self.alloc, ":");
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    fn writeTranscriptClassified(self: *FakeApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        self.last_class = class;
        try self.writeTranscript(text, record);
    }

    fn appendReplaceableTranscriptLine(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    fn appendReplaceableTranscriptLineClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLine(text);
    }

    fn appendReplaceableTranscriptLineSilent(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    fn appendReplaceableTranscriptLineSilentClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLineSilent(text);
    }

    fn replaceTrailingTranscriptLine(self: *FakeApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    fn replaceTrailingTranscriptLineSilent(self: *FakeApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn approvalWaitsOnPerson(self: *FakeApp, waiting: anytype) bool {
        const routed = self.parent_routed_request orelse return true;
        const request = waiting.approval_prompt.request orelse return true;
        return request.id != routed;
    }

    pub fn dispatchAttentionRequired(
        self: *FakeApp,
        _: anytype,
        turn_id: u64,
        kind: @import("../notifications/notification_contract.zig").AttentionKind,
    ) void {
        self.attention_count += 1;
        self.last_attention_turn_id = turn_id;
        self.last_attention_kind = kind;
    }

    fn writeProgramStatus(self: *FakeApp, report: []const u8) void {
        self.program_status_reports.appendSlice(self.alloc, report) catch {
            self.program_status_capture_failed = true;
        };
    }

    fn writeTerminalProgress(self: *FakeApp, report: []const u8) void {
        self.terminal_progress_reports.appendSlice(self.alloc, report) catch {
            self.terminal_progress_capture_failed = true;
        };
    }

    pub fn terminalTitle(self: *FakeApp) @import("../hosts/host.zig").TerminalTitle {
        return .{
            .context = self,
            .set_fn = setTerminalTitleForTest,
            .clear_fn = clearTerminalTitleForTest,
        };
    }

    fn setTerminalTitleForTest(raw: ?*anyopaque, label: []const u8) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        const len = @min(label.len, self.terminal_title_label.len);
        @memcpy(self.terminal_title_label[0..len], label[0..len]);
        self.terminal_title_label_len = len;
    }

    fn clearTerminalTitleForTest(raw: ?*anyopaque) void {
        const self: *FakeApp = @ptrCast(@alignCast(raw.?));
        self.terminal_title_label_len = 0;
    }

    fn terminalTitleText(self: *const FakeApp) []const u8 {
        return self.terminal_title_label[0..self.terminal_title_label_len];
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

fn expectProgramStatusReports(app: *FakeApp, expected: []const u8) !void {
    try std.testing.expect(!app.program_status_capture_failed);
    const reports = try app.program_status_reports.toOwnedSlice(app.alloc);
    defer app.alloc.free(reports);
    try std.testing.expectEqualStrings(expected, reports);
}

fn expectTerminalProgressReports(app: *FakeApp, expected: []const u8) !void {
    try std.testing.expect(!app.terminal_progress_capture_failed);
    const reports = try app.terminal_progress_reports.toOwnedSlice(app.alloc);
    defer app.alloc.free(reports);
    try std.testing.expectEqualStrings(expected, reports);
}

test "core.app_worker_runtime program status follows decision prompts to the turn result" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try tickNoop(&app);
    try expectProgramStatusReports(&app, "\x1b]7501;state=idle:app=fx\x1b\\");

    app.agent().worker.processing = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("push it") } });
    try tickNoop(&app);
    try expectProgramStatusReports(&app, "\x1b]7501;state=working:app=fx\x1b\\");

    app.agent().worker.pending_permission_request = .{ .label = "shell.run git push" };
    try tickNoop(&app);
    try tickNoop(&app);
    try expectProgramStatusReports(
        &app,
        // shell.run git push [1] Yes [2] Yes, and don't ask again for this exact command [3] No
        "\x1b]7501;state=blocked:kind=permission:app=fx:msg=c2hlbGwucnVuIGdpdCBwdXNoIFsxXSBZZXMgWzJdIFllcywgYW5kIGRvbid0IGFzayBhZ2FpbiBmb3IgdGhpcyBleGFjdCBjb21tYW5kIFszXSBObw==\x1b\\",
    );

    app.agent().worker.pending_permission_request = null;
    app.agent().worker.pending_question = true;
    app.agent().question_prompt.question = "Which branch?";
    app.agent().question_prompt.options = &.{
        .{ .label = "main" },
        .{ .label = question_prompt.freeform_option_label, .is_freeform_slot = true },
    };
    app.agent().question_prompt.entry_count = 2;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .question_requested);
    try tickNoop(&app);
    // Q1 of 2: Which branch? [1] main [2] Other (free text)
    try expectProgramStatusReports(&app, "\x1b]7501;state=blocked:kind=question:app=fx:msg=UTEgb2YgMjogV2hpY2ggYnJhbmNoPyBbMV0gbWFpbiBbMl0gT3RoZXIgKGZyZWUgdGV4dCk=\x1b\\");

    app.agent().worker.pending_question = false;
    try tickNoop(&app);
    try expectProgramStatusReports(&app, "\x1b]7501;state=working:app=fx\x1b\\");

    try queueTurnFinished(&app, 1, .completed);
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectProgramStatusReports(&app, "\x1b]7501;state=done:app=fx\x1b\\");

    // Work that starts no turn and reports no result settles as idle instead
    // of reporting the earlier result again.
    app.agent().worker.processing = true;
    try tickNoop(&app);
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectProgramStatusReports(
        &app,
        "\x1b]7501;state=working:app=fx\x1b\\\x1b]7501;state=idle:app=fx\x1b\\",
    );

    // A failed `/compact` reports an error although no turn ran.
    app.agent().worker.processing = true;
    const compaction = app.agent().worker.compaction.begin(.manual, null, 0);
    try tickNoop(&app);
    app.agent().worker.compaction.settle(compaction, @import("../output/compaction_activity.zig").failure(error.ConnectionRefused, .summary, false), 1);
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectProgramStatusReports(
        &app,
        "\x1b]7501;state=working:app=fx\x1b\\\x1b]7501;state=error:app=fx\x1b\\",
    );

    app.agent().worker.processing = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("again") } });
    try tickNoop(&app);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed: ConnectionRefused",
    } });
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectProgramStatusReports(
        &app,
        "\x1b]7501;state=working:app=fx\x1b\\\x1b]7501;state=error:app=fx\x1b\\",
    );

    // An approval prompt that opens outside a turn does not bring the
    // reported error back once it closes.
    app.agent().worker.pending_permission_request = .{ .label = "Remember allow for this saved session" };
    try tickNoop(&app);
    app.agent().worker.pending_permission_request = null;
    try tickNoop(&app);
    try expectProgramStatusReports(
        &app,
        "\x1b]7501;state=blocked:kind=permission:app=fx:msg=UmVtZW1iZXIgYWxsb3cgZm9yIHRoaXMgc2F2ZWQgc2Vzc2lvbiBbMV0gWWVzIFsyXSBZZXMsIGFuZCBkb24ndCBhc2sgYWdhaW4gZm9yIHRoaXMgcmVxdWVzdCBbM10gTm8=\x1b\\" ++
            "\x1b]7501;state=idle:app=fx\x1b\\",
    );
}

test "core.app_worker_runtime drives OSC 9;4 progress across the turn lifecycle and leaves the title the session title" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.terminal_progress.enabled = true;
    try app_session_runtime.Runtime(FakeApp).setCachedSessionTitle(&app, app.agent(), "fix auth bug");

    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    app.agent().worker.processing = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("fix it") } });
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;3;0\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    app.agent().worker.pending_permission_request = .{ .label = "shell.run git push" };
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;4;100\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    app.agent().worker.pending_permission_request = null;
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;3;0\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    try queueTurnFinished(&app, 1, .completed);
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;0;0\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    app.agent().worker.processing = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("try again") } });
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;3;0\x1b\\");

    try queueTurnFinished(&app, 2, .failed);
    app.agent().worker.processing = false;
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;2;100\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());

    // Starting the next turn clears the error indicator and returns to working.
    app.agent().worker.processing = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("retry") } });
    try tickNoop(&app);
    try expectTerminalProgressReports(&app, "\x1b]9;4;3;0\x1b\\");
    try std.testing.expectEqualStrings("fix auth bug", app.terminalTitleText());
}

const NoopBridge = struct {
    fn user(_: *anyopaque, _: types.UserTurn) !void {}
    fn text(_: *anyopaque, _: []const u8) !void {}
    fn drain(_: *anyopaque) !AssistantTextDrainResult {
        return .drained;
    }
    fn openModelPicker(_: *anyopaque) !void {}
    fn notice(_: *anyopaque, _: types.SemanticNotice) !void {}
    fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) !void {}
    fn outputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
    fn diff(_: *anyopaque, payload: @import("../output/diff.zig").DiffEntryPayload) !void {
        @import("../output/diff.zig").freeDiffEntryPayload(std.heap.c_allocator, payload);
    }
    fn history(_: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
        return .{ .settled = .committed };
    }
    fn grant(_: *anyopaque, _: types.PermissionGrant) !void {}
    fn err(_: *anyopaque, _: types.SemanticNotice) !void {}

    fn lifecycleSnapshot(raw: *anyopaque) activity_runtime.LifecycleSnapshot {
        const app: *FakeApp = @ptrCast(@alignCast(raw));
        return .{
            .finalized_turn_watermark = app.shell.finalizedToolTurnWatermark(),
            .active_tool_count = app.shell.activeToolActivityCount(),
            .focused_entry_id = app.shell.focusedToolEntryId(),
            .focused_activity_kind = app.shell.focusedToolActivityKind(),
            .activity = app.shell.activityProjection(),
        };
    }

    fn lifecycleRecord(
        raw: *anyopaque,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        const app: *FakeApp = @ptrCast(@alignCast(raw));
        return app.shell.toolActivityRecord(id);
    }

    fn applyLifecycle(
        raw: *anyopaque,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !activity_runtime.LifecycleTransition {
        const app: *FakeApp = @ptrCast(@alignCast(raw));
        const previous_focused_entry_id = app.shell.focusedToolEntryId();
        const applied_activity_kind = try app.shell.applyToolLifecycle(alloc, event);
        return .{
            .previous_focused_entry_id = previous_focused_entry_id,
            .snapshot = lifecycleSnapshot(raw),
            .applied_activity_kind = applied_activity_kind,
            .terminal_record = switch (event) {
                .terminal => |terminal| app.shell.toolActivityRecord(terminal.id),
                .provisional, .authoritative_started, .progress, .command_status, .turn_finished => null,
            },
        };
    }

    fn finishLifecycleBatch(raw: *anyopaque, alloc: std.mem.Allocator) !void {
        const app: *FakeApp = @ptrCast(@alignCast(raw));
        try app.shell.finishLifecycleBatch(alloc);
    }

    fn lifecyclePresenter(app: *FakeApp) activity_runtime.LifecyclePresenter {
        return .{
            .ctx = @ptrCast(app),
            .snapshot_fn = lifecycleSnapshot,
            .record_fn = lifecycleRecord,
            .apply_fn = applyLifecycle,
            .finish_batch_fn = finishLifecycleBatch,
        };
    }

    fn handlers(app: *FakeApp) WorkerEventHandlers {
        return .{
            .ctx = undefined,
            .tool_lifecycle = lifecyclePresenter(app),
            .write_user_prompt = user,
            .append_text = text,
            .drain_assistant_text = drain,
            .open_model_picker = openModelPicker,
            .semantic_notice = notice,
            .command_output = output,
            .command_output_complete = outputComplete,
            .diff_block = diff,
            .append_history_turn = history,
            .session_grant = grant,
            .error_text = err,
        };
    }
};

const PacedTranscriptBridge = struct {
    app: *FakeApp,
    pacer: assistant_pacer.AssistantPacer = .{},
    metrics: types.Metrics = .{},
    drain_count: usize = 0,
    user_prompt_count: usize = 0,
    pacer_pending_when_user_prompt_written: bool = false,
    assistant_present_when_user_prompt_written: bool = false,
    notice_count: usize = 0,
    history_count: usize = 0,
    finish_count: usize = 0,
    order: [8]u8 = undefined,
    order_len: usize = 0,
    emitted_bytes: usize = 0,
    held_call_lines: usize = 0,
    emitted_when_call_written: usize = 0,
    entries_when_call_written: usize = 0,

    fn init(app: *FakeApp) PacedTranscriptBridge {
        return .{ .app = app };
    }

    fn deinit(self: *PacedTranscriptBridge) void {
        self.pacer.deinit(self.app.alloc);
    }

    fn callbacks(self: *PacedTranscriptBridge) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = @ptrCast(self),
            .emit_fn = emit,
            .finish_ctx = @ptrCast(self),
            .finish_fn = finish,
            .model_call_fn = writeHeldCall,
        };
    }

    fn handlers(self: *PacedTranscriptBridge) WorkerEventHandlers {
        var bridge = NoopBridge.handlers(self.app);
        bridge.ctx = @ptrCast(self);
        bridge.write_user_prompt = writeUserPrompt;
        bridge.append_text = appendText;
        bridge.drain_assistant_text = drainAssistantText;
        bridge.hold_model_call = holdModelCall;
        bridge.semantic_notice = semanticNotice;
        bridge.append_history_turn = appendHistoryTurn;
        return bridge;
    }

    fn tickPacer(self: *PacedTranscriptBridge, now_ns: i128) !void {
        try self.pacer.tick(self.app.alloc, now_ns, self.callbacks());
    }

    fn drainPacer(self: *PacedTranscriptBridge) !void {
        var now_ns: i128 = 0;
        var ticks: usize = 0;
        while (self.pacer.hasPending()) : (ticks += 1) {
            try std.testing.expect(ticks < 1_000);
            try self.tickPacer(now_ns);
            now_ns += assistant_pacer.reveal_frame_ns;
        }
    }

    fn record(self: *PacedTranscriptBridge, value: u8) void {
        if (self.order_len < self.order.len) {
            self.order[self.order_len] = value;
            self.order_len += 1;
        }
    }

    fn orderSlice(self: *const PacedTranscriptBridge) []const u8 {
        return self.order[0..self.order_len];
    }

    fn appendText(raw: *anyopaque, text: []const u8) !void {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        try self.pacer.enqueue(self.app.alloc, text);
    }

    fn writeUserPrompt(raw: *anyopaque, _: types.UserTurn) !void {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.user_prompt_count += 1;
        self.record('U');
        self.pacer_pending_when_user_prompt_written = self.pacer.hasPending();
        self.assistant_present_when_user_prompt_written =
            self.app.shell.lifecycle.notebook.entries.items.len > 0 and
            self.app.shell.lifecycle.notebook.entries.items[self.app.shell.lifecycle.notebook.entries.items.len - 1] == .assistant_turn;
    }

    fn drainAssistantText(raw: *anyopaque) !AssistantTextDrainResult {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.drain_count += 1;
        try self.pacer.flushPresentationAtBoundary(
            self.app.alloc,
            0,
            self.callbacks(),
        );
        return .drained;
    }

    fn semanticNotice(raw: *anyopaque, _: types.SemanticNotice) !void {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.notice_count += 1;
    }

    fn appendHistoryTurn(raw: *anyopaque, finished: types.FinishedPrompt) !HistoryDelivery {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.history_count += 1;
        try self.app.appendFinishedPrompt(finished);
        const presentation = assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished);
        if (self.pacer.deferFinish(presentation)) return .retained;
        self.finish_count += 1;
        return .{ .settled = .committed };
    }

    fn holdModelCall(raw: *anyopaque, call: types.ModelCallRecord) !bool {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        return self.pacer.holdModelCall(self.app.alloc, call);
    }

    fn writeHeldCall(raw: *anyopaque, _: types.ModelCallRecord) !void {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.held_call_lines += 1;
        self.emitted_when_call_written = self.emitted_bytes;
        self.entries_when_call_written = self.app.shell.lifecycle.notebook.entries.items.len;
    }

    fn emit(raw: *anyopaque, text: []const u8) !void {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.emitted_bytes += text.len;
        _ = try self.app.shell.lifecycle.streamAssistantChunk(
            self.app.alloc,
            &self.metrics,
            text,
        );
    }

    fn finish(raw: *anyopaque, _: assistant_pacer.DeferredPresentation) !assistant_pacer.FinishResult {
        const self: *PacedTranscriptBridge = @ptrCast(@alignCast(raw));
        self.finish_count += 1;
        self.record('F');
        return .committed;
    }
};

test "a tick with no drain allowance keeps the events, asks for the next pass at once, and still syncs the agent" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .generating } });
    app.agent().worker.pending_permission_request = .{ .label = "shell.run git push" };
    defer app.agent().worker.pending_permission_request = null;

    try Runtime(FakeApp).tickWithinAllowance(&app, app.agent(), NoopBridge.handlers(&app), .none);

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expect(app.agent().worker.drain_continuation_due);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "a tick with no drain allowance asks for no next pass when the agent no longer admits work" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{ .turn_id = 1, .step_id = 1, .phase = .generating } });
    app.agent().worker.admission_snapshot = .stopped;

    try Runtime(FakeApp).tickWithinAllowance(&app, app.agent(), NoopBridge.handlers(&app), .none);

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expect(!app.agent().worker.drain_continuation_due);
}

fn tickNoop(app: *FakeApp) !void {
    try Runtime(FakeApp).tick(app, app.agent(), NoopBridge.handlers(app));
}

const testRecoveryText = types.testRecoveryText;

fn testWaitingStatus(attempt: usize) types.RouteRecoveryStatus {
    return .{
        .kind = .waiting,
        .text = testRecoveryText("Connection lost · retrying in 4s (try 2) · 3s"),
        .attempt = attempt,
    };
}

fn queueLifecycle(app: *FakeApp, event: types.ToolLifecycleEvent) !void {
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .tool_lifecycle = &event });
}

fn queueToolStart(
    app: *FakeApp,
    turn_id: u64,
    call_id: []const u8,
    tool_name: []const u8,
) !void {
    try queueLifecycle(app, .{ .authoritative_started = .{
        .id = .{ .turn_id = turn_id, .call_id = call_id },
        .reconciles_provisional_call_id = null,
        .tool_name = tool_name,
        .activity_kind = if (std.mem.eql(u8, tool_name, "read_file"))
            .read
        else if (std.mem.eql(u8, tool_name, "write_file"))
            .write
        else
            .command,
    } });
}

fn queueToolTerminal(
    app: *FakeApp,
    turn_id: u64,
    call_id: []const u8,
    kind: types.ToolOutcomeKind,
    summary: []const u8,
) !void {
    try queueLifecycle(app, .{ .terminal = .{
        .id = .{ .turn_id = turn_id, .call_id = call_id },
        .outcome = .{ .kind = kind, .summary = summary },
    } });
}

fn queueTurnFinished(
    app: *FakeApp,
    turn_id: u64,
    outcome: types.TurnPresentationOutcome,
) !void {
    try queueLifecycle(app, .{ .turn_finished = .{
        .turn_id = turn_id,
        .outcome = outcome,
    } });
}

test "detached worker batch frees claimed current and unvisited suffix exactly once" {
    const alloc = std.testing.allocator;
    var events: std.ArrayList(WorkerEvent) = .empty;
    errdefer {
        for (events.items) |event| worker_runtime.freeWorkerEvent(alloc, event);
        events.deinit(alloc);
    }

    try events.append(alloc, try worker_runtime.dupeWorkerEvent(
        alloc,
        .{ .assistant_presentation = .{ .text = @constCast("current") } },
    ));
    try events.append(alloc, try worker_runtime.dupeWorkerEvent(
        alloc,
        .{ .tool_lifecycle = &.{ .progress = .{
            .id = .{ .turn_id = 1, .call_id = "suffix-lifecycle" },
            .text = "suffix progress",
        } } },
    ));
    try events.append(alloc, try worker_runtime.dupeWorkerEvent(
        alloc,
        .{ .diff_block = &.{
            .preview = @constCast("preview"),
        } },
    ));

    var batch = DetachedWorkerEventBatch.init(alloc, events);
    defer batch.deinit();

    const current = batch.claim().?;
    worker_runtime.freeWorkerEvent(batch.alloc, current);
}

test "core.app_worker_runtime fatal admission rejects tick before work" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.admission_snapshot = .{ .finalization_failed = .{
        .turn_id = 31,
        .outcome = .failed,
    } };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
        .text = @constCast("pending"),
    } });

    try std.testing.expectError(
        error.TurnFinalizationDeliveryFailed,
        tickNoop(&app),
    );

    try std.testing.expect(app.should_exit);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime fatal linearization blocks the next frame admission" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try std.testing.expect(try Runtime(FakeApp).authorizeInteractiveAdmission(&app, (&app).agent()));

    const Render = struct {
        fn frame(inner: *FakeApp) !void {
            inner.agent().worker.admission_snapshot = .{ .finalization_failed = .{
                .turn_id = 32,
                .outcome = .failed,
            } };
            inner.frame_commits += 1;
        }
    };

    if (try Runtime(FakeApp).authorizeInteractiveAdmission(&app, (&app).agent())) {
        try Render.frame(&app);
    }
    try std.testing.expectEqual(@as(usize, 1), app.frame_commits);

    try std.testing.expectError(
        error.TurnFinalizationDeliveryFailed,
        Runtime(FakeApp).authorizeInteractiveAdmission(&app, (&app).agent()),
    );
    try std.testing.expectEqual(@as(usize, 1), app.frame_commits);
    try std.testing.expect(app.should_exit);
}

test "core.app_worker_runtime drops a refused launch effort for later sessions, also one equal to the effort its turn runs at" {
    const EffortApp = struct {
        main_agent: struct {
            session_persistence: struct { process_effort_override: ?types.ReasoningEffort = null } = .{},
            effort: types.ReasoningEffort = .auto,
        } = .{},
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
    };
    const apply = Runtime(EffortApp).applySettledLaunchEffort;
    const xhigh = types.ReasoningEffort.literal("xhigh");
    const low = types.ReasoningEffort.literal("low");
    var app = EffortApp{};
    const agent = &app.main_agent;

    // The model refused the launch effort, and the turn runs at the session's
    // own, which is the same effort: the launch does not try it again.
    agent.session_persistence.process_effort_override = xhigh;
    agent.effort = xhigh;
    apply(&app, agent, .{ .effort = xhigh, .refused = true });
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), agent.session_persistence.process_effort_override);
    try std.testing.expectEqual(xhigh, agent.effort);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    // A refused launch effort with another session effort: the footer shows it.
    agent.session_persistence.process_effort_override = xhigh;
    apply(&app, agent, .{ .effort = low, .refused = true });
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), agent.session_persistence.process_effort_override);
    try std.testing.expectEqual(low, agent.effort);

    // A listed launch effort, or one no catalog could check, stays for the
    // sessions the launch opens later.
    agent.session_persistence.process_effort_override = xhigh;
    agent.effort = xhigh;
    apply(&app, agent, .{ .effort = xhigh, .refused = false });
    try std.testing.expectEqual(@as(?types.ReasoningEffort, xhigh), agent.session_persistence.process_effort_override);
    try std.testing.expectEqual(xhigh, agent.effort);

    // An effort the person chose since stays on screen; the refused launch
    // effort is still dropped.
    agent.effort = .literal("medium");
    apply(&app, agent, .{ .effort = low, .refused = true });
    try std.testing.expectEqual(@as(?types.ReasoningEffort, null), agent.session_persistence.process_effort_override);
    try std.testing.expectEqual(types.ReasoningEffort.literal("medium"), agent.effort);
}

test "core.app_worker_runtime pushes worker events" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try Runtime(FakeApp).pushText(&app, (&app).agent(), "hello");

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expectEqualStrings("hello", app.agent().worker.events.pending()[0].assistant_presentation.text);
}

test "core.app_worker_runtime pushTextAndAssistantTail queues and drains text and tail as one event" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const tail_text = try std.testing.allocator.dupe(u8, "next line");
    const tail_events = try std.testing.allocator.alloc(assistant_presentation.Event, 1);
    tail_events[0] = .{ .text = tail_text };
    const update: assistant_presentation.AssistantTailUpdate = .{ .events = tail_events };
    defer update.deinit(std.testing.allocator);

    try Runtime(FakeApp).pushTextAndAssistantTail(&app, app.agent(), "committed line\n", update);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    const queued = app.agent().worker.events.pending()[0].assistant_presentation;
    try std.testing.expect(queued == .staged_assistant_tail);
    try std.testing.expectEqualStrings("committed line\n", queued.staged_assistant_tail.committed_text);
    try std.testing.expectEqual(@as(usize, 1), queued.staged_assistant_tail.events.len);

    const Capture = struct {
        text_calls: usize = 0,
        tail_calls: usize = 0,
        text_before_tail: bool = false,

        fn onText(raw: *anyopaque, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expectEqualStrings("committed line\n", text);
            self.text_calls += 1;
        }

        fn onTail(raw: *anyopaque, tail_update: assistant_presentation.AssistantTailUpdate, _: i128) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            defer tail_update.deinit(std.heap.c_allocator);
            self.text_before_tail = self.text_calls == 1;
            self.tail_calls += 1;
        }
    };
    var cap: Capture = .{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = &cap;
    handlers.append_text = Capture.onText;
    handlers.append_assistant_tail = Capture.onTail;

    try Runtime(FakeApp).tick(&app, app.agent(), handlers);
    try std.testing.expectEqual(@as(usize, 1), cap.text_calls);
    try std.testing.expectEqual(@as(usize, 1), cap.tail_calls);
    try std.testing.expect(cap.text_before_tail);
}

fn dropStaleCredential(_: *anyopaque, _: credentials.Credential) !CredentialEvent {
    return .dropped;
}

test "core.app_worker_runtime a credential event dropped as stale closes no sign-in, and a taken one closes it" {
    // After the person signs out and opens a new sign-in, a stale credential
    // event the app drops does not close it or say the session continues
    // with another fx session's login.
    for ([_]CredentialEvent{ .dropped, .taken }) |outcome| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        app.shell.worker_status_state().set_route_recovery(.{ .kind = .need_user, .need = .sign_in });
        try std.testing.expect(app.shell.worker_status_state().waitsForSignIn());
        var token = "stale-token".*;
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .credential_refreshed = &.{ .token = &token, .source = .fx_login } });
        var handlers = NoopBridge.handlers(&app);
        if (outcome == .dropped) handlers.credential_refreshed = dropStaleCredential;
        try Runtime(FakeApp).tick(&app, app.agent(), handlers);
        const closes: usize = if (outcome == .taken) 1 else 0;
        try std.testing.expectEqual(closes, app.stored_login_sign_in_closes.items.len);
    }
}

test "core.app_worker_runtime a queued sign-in wait already continued before drainEvents opens no second sign-in" {
    // Still waiting when drainEvents runs: opens the sign-in.
    {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        const status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .sign_in };
        try Runtime(FakeApp).pushEvent(&app, app.agent(), .{ .route_recovery_status = &status });
        try std.testing.expect(app.agent().worker.recoverySignInWaiting());
        try Runtime(FakeApp).tick(&app, app.agent(), NoopBridge.handlers(&app));
        try std.testing.expectEqual(@as(usize, 1), app.recovery_sign_in_starts);
    }
    // Continued by another instance's completed sign-in before drainEvents
    // runs: the stale queued `.need_user` status opens no second sign-in.
    {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        const status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .sign_in };
        try Runtime(FakeApp).pushEvent(&app, app.agent(), .{ .route_recovery_status = &status });
        try std.testing.expect(app.agent().worker.recoverySignInWaiting());
        app.agent().worker.requestRecoveryContinue();
        try std.testing.expect(!app.agent().worker.recoverySignInWaiting());
        try Runtime(FakeApp).tick(&app, app.agent(), NoopBridge.handlers(&app));
        try std.testing.expectEqual(@as(usize, 0), app.recovery_sign_in_starts);
    }
}

test "core.app_worker_runtime clear_route_recovery_status clears recovery_sign_in_waiting and non-sign-in need_user never sets it" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    // Non-sign-in `.need_user` statuses never mark a sign-in wait.
    for ([_]@import("../recovery/recovery.zig").Status.Need{ .quota, .content_filter, .rejected, .too_long }) |need| {
        const status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = need };
        try Runtime(FakeApp).pushEvent(&app, app.agent(), .{ .route_recovery_status = &status });
        try std.testing.expect(!app.agent().worker.recoverySignInWaiting());
    }

    // `.sign_in` sets the flag, and `.clear_route_recovery_status` clears it.
    const sign_in_status: types.RouteRecoveryStatus = .{ .kind = .need_user, .need = .sign_in };
    try Runtime(FakeApp).pushEvent(&app, app.agent(), .{ .route_recovery_status = &sign_in_status });
    try std.testing.expect(app.agent().worker.recoverySignInWaiting());
    try Runtime(FakeApp).pushEvent(&app, app.agent(), .clear_route_recovery_status);
    try std.testing.expect(!app.agent().worker.recoverySignInWaiting());
}

test "core.app_worker_runtime assistant chunk trace is metadata only" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const trace_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        ".",
    );
    defer alloc.free(trace_path);
    const trace_file_path = try std.Io.Dir.path.join(
        alloc,
        &.{ trace_path, "worker-trace.log" },
    );
    defer alloc.free(trace_file_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(
        alloc,
        trace_file_path,
        "worker",
    );

    var app = FakeApp.init(alloc);
    defer app.deinit();
    const secret = "FX_ASSISTANT_CHUNK_SECRET";
    try Runtime(FakeApp).pushText(&app, (&app).agent(), secret);
    try tickNoop(&app);
    debug_trace.shutdown();

    var trace_file = try std.Io.Dir.openFileAbsolute(
        io_mod.getIo(),
        trace_file_path,
        .{},
    );
    defer trace_file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 4096);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "event=assistant_chunk_received",
    ) != null);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "event=assistant_chunk_applied",
    ) != null);
    try std.testing.expect(std.mem.find(u8, trace, "chunk_bytes=25") != null);
    try std.testing.expect(std.mem.find(u8, trace, secret) == null);
}

test "core.app_worker_runtime a given-back prompt that closes the /effort menu over a draft redraws the footer and follows the draft" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "my draft");
    const levels = [_]types.ReasoningEffort{types.ReasoningEffort.literal("low")};
    try app.input_runtime.openEffortMenu(alloc, "test/model", .{ .reasoning_efforts = .fromSlice(&levels) }, .auto);
    try app.input_runtime.textReplacementState().replace(alloc, "l");
    app.shell.render_requests = .{};
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("failed prompt") } });

    try tickNoop(&app);

    try std.testing.expect(!app.input_runtime.effort_menu.active);
    try std.testing.expectEqualStrings("my draft\n\nfailed prompt", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime a given-back prompt over a card's model picker gives the set-aside draft back and follows it" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "my draft" }) |draft| {
        var app = FakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, draft);
        app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
        try app.input_runtime.textReplacementState().replace(alloc, "/model ");
        app.shell.render_requests = .{};
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("failed prompt") } });

        try tickNoop(&app);

        try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() != .agent_choice);
        const expected = if (draft.len == 0) "failed prompt" else "my draft\n\nfailed prompt";
        try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
        try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    }
}

test "core.app_worker_runtime a failed prompt closes the help and settings menus instead of filling their query" {
    const alloc = std.testing.allocator;
    const Menu = enum { help, settings };
    for ([_]Menu{ .help, .settings }) |menu| {
        for ([_][]const u8{ "", "mod" }) |query| {
            var app = FakeApp.init(alloc);
            defer app.deinit();
            switch (menu) {
                .help => app.input_runtime.help_menu.open(),
                .settings => app.input_runtime.settings_menu.open(),
            }
            try app.input_runtime.textReplacementState().replace(alloc, query);
            app.shell.render_requests = .{};
            try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("failed prompt") } });

            try tickNoop(&app);

            try std.testing.expect(!app.input_runtime.help_menu.active);
            try std.testing.expect(!app.input_runtime.settings_menu.active);
            try std.testing.expectEqualStrings("failed prompt", app.input_runtime.edit_state.input.items);
            try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        }
    }
}

test "core.app_worker_runtime applies turn token input as absolute set" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    app.agent().stream.token_progress.input_tokens = 99;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_token_update = .{ .input_tokens = 10 } });

    try tickNoop(&app);

    try std.testing.expectEqual(@as(u64, 10), app.agent().stream.token_progress.input_tokens);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime applies turn token output as an absolute snapshot" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_token_update = .{ .output_tokens = 3 } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_token_update = .{ .output_tokens = 4 } });

    try tickNoop(&app);

    try std.testing.expectEqual(@as(u64, 4), app.agent().stream.token_progress.output_tokens);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime applies only current monotonic turn phase updates" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 7;
    app.agent().stream.active = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{
        .turn_id = 7,
        .step_id = 12,
        .phase = .generating,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{
        .turn_id = 7,
        .step_id = 11,
        .phase = .running,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{
        .turn_id = 6,
        .step_id = 13,
        .phase = .running,
    } });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnPhase.generating, app.agent().stream.phase);
    try std.testing.expectEqual(@as(u64, 12), app.agent().stream.phase_step_id);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime next admitted model step returns running to thinking" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 7;
    app.agent().stream = .{ .active = true, .phase = .running, .phase_step_id = 12 };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{
        .turn_id = 7,
        .step_id = 13,
        .phase = .thinking,
    } });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnPhase.thinking, app.agent().stream.phase);
    try std.testing.expectEqual(@as(u64, 13), app.agent().stream.phase_step_id);
}

test "core.app_worker_runtime the next step after tools keeps Running until it shows what it does" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 7;
    app.agent().stream = .{ .active = true, .phase = .running, .phase_step_id = 12 };
    // The step after the tools begins, and its model has done nothing yet.
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{ .turn_id = 7, .step_id = 13, .phase = .working } });
    try tickNoop(&app);
    try std.testing.expectEqual(types.TurnPhase.running, app.agent().stream.phase);
    try std.testing.expectEqual(@as(u64, 13), app.agent().stream.phase_step_id);

    // It writes: the row says so.
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{ .turn_id = 7, .step_id = 13, .phase = .generating } });
    try tickNoop(&app);
    try std.testing.expectEqual(types.TurnPhase.generating, app.agent().stream.phase);
}

test "manual compaction schedules initial repaint animation and terminal expiry without a stream" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const id = app.agent().worker.compaction.begin(.manual, null, 1_000);
    app.agent().worker.compaction.running(id, .summary);
    const presenter = NoopBridge.lifecyclePresenter(&app);
    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), presenter, 1_000));
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.compaction_reads);
    try std.testing.expect(!app.agent().stream.active);
    app.shell.shimmer_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 1_050;
    try std.testing.expect(Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), presenter, 1_050));
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));
    app.shell.render_requests.clearReason(.animation);
    app.agent().worker.compaction.settle(id, .{ .outcome = .no_op }, 1_100);
    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), presenter, 2_599));
    try std.testing.expect(!app.agent().worker.compaction.snapshot.operation.?.dismissed);
    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), presenter, 2_600));
    try std.testing.expect(app.agent().worker.compaction.snapshot.operation.?.dismissed);
    try std.testing.expect(!app.agent().stream.active);
}

test "core.app_worker_runtime advances visible animation exactly at its deadline" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().stream = .{
        .active = true,
        .last_activity_kind = .ask,
    };
    app.shell.shimmer_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 1_050;
    const before = app.shell.render_requests.visibleAnimationPhase();

    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app), 1_049));
    try std.testing.expectEqual(before, app.shell.render_requests.visibleAnimationPhase());
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));

    try std.testing.expect(Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app), 1_050));
    try std.testing.expectEqual(before, app.shell.render_requests.visibleAnimationPhase());
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));

    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app), 1_050));
    try std.testing.expectEqual(before, app.shell.render_requests.visibleAnimationPhase());
}

test "core.app_worker_runtime keeps visible animation alive after native history starts" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().stream = .{
        .active = true,
        .last_activity_kind = .ask,
    };
    app.shell.shimmer_active = true;
    app.shell.native_history_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 1;

    try std.testing.expect(Runtime(FakeApp).advanceVisibleAnimation(
        &app,
        (&app).agent(),
        NoopBridge.lifecyclePresenter(&app),
        1,
    ));
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));
}

test "core.app_worker_runtime ticks animation for completed assistant presentation tail only" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.shell.shimmer_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 1;
    app.pacer.completed_assistant_presentation_tail = true;
    try tickNoop(&app);
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));

    app.shell.render_requests.clearReason(.animation);
    app.shell.render_requests.animation_next_deadline_ms = 1;
    app.pacer.completed_assistant_presentation_tail = false;
    try tickNoop(&app);
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));

    app.shell.render_requests.animation_next_deadline_ms = 1;
    app.pacer.completed_assistant_presentation_tail = true;
    app.agent().question_prompt.active = true;
    try tickNoop(&app);
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));

    app.agent().question_prompt.active = false;
    app.agent().approval_prompt.force_active = true;
    app.shell.render_requests.animation_next_deadline_ms = 1;
    try tickNoop(&app);
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));
}

test "core.app_worker_runtime keeps frames coming for a footer loading marker while idle, and stops when it goes" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    // A server loads in `/mcp`: no turn, no activity row, only the marker.
    app.shell.loading_marker_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 1;
    try tickNoop(&app);
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));

    // Everything loaded: the next frame showed no marker, so no more frames.
    app.shell.loading_marker_active = false;
    app.shell.render_requests = .{ .animation_visible = true, .animation_next_deadline_ms = 1 };
    try tickNoop(&app);
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));
}

test "core.app_worker_runtime keeps frames coming while a resend's status shows, so its bullet blinks" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().stream = .{ .active = true, .turn_started_ms = 1 };
    app.shell.shimmer_active = true;
    // A resend stuck before it reaches the network sends no event, and its
    // label holds still: only frames move its bullet.
    app.shell.worker_status_state().set_route_recovery(.{
        .kind = .retrying,
        .text = types.testRecoveryText("Offline · retrying (try 4)"),
        .attempt = 4,
    });
    app.shell.render_requests = .{ .animation_visible = true, .animation_next_deadline_ms = 1 };
    try std.testing.expect(Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app), 1));
    try std.testing.expect(app.shell.render_requests.hasReason(.animation));

    // A wait has no bullet, and the recovery module refreshes its countdown
    // itself, so it takes no frames.
    app.shell.worker_status_state().set_route_recovery(.{
        .kind = .waiting,
        .text = types.testRecoveryText("Offline · next try in 4s"),
        .attempt = 4,
    });
    app.shell.render_requests = .{ .animation_visible = true, .animation_next_deadline_ms = 1 };
    try std.testing.expect(!Runtime(FakeApp).advanceVisibleAnimation(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app), 1));
    try std.testing.expect(!app.shell.render_requests.hasReason(.animation));
}

test "core.app_worker_runtime ignores turn token updates when stream inactive" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_token_update = .{ .input_tokens = 10, .output_tokens = 4 } });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
    try std.testing.expect(!app.agent().stream.active);
}

test "core.app_worker_runtime resets turn token counters on begin and finish" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().stream = .{
        .active = true,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("next"), .images = &.{} } });
    try tickNoop(&app);
    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());

    app.agent().stream = .{
        .active = true,
        .token_progress = .{ .input_tokens = 30, .output_tokens = 40 },
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .compacted_summary = .{
        .summary = try std.heap.c_allocator.dupe(u8, "summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } } } });
    try tickNoop(&app);
    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
}

test "core.app_worker_runtime projects route recovery status activity and clears it on begin" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &testWaitingStatus(1) });
    try tickNoop(&app);

    switch (app.shell.activityProjection()) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.warning, thinking.tone);
            try std.testing.expectEqualStrings("⚠ Connection lost · retrying in 4s (try 2) · 3s", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));

    app.shell.render_requests.clearReason(.footer);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("next"), .images = &.{} } });
    try tickNoop(&app);

    try std.testing.expect(app.shell.activityProjection() == .none);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime clears route recovery activity on clear event but not error text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &testWaitingStatus(2) });
    try tickNoop(&app);
    switch (app.shell.activityProjection()) {
        .turn_thinking => {},
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    try app.agent().worker.pushEvent(std.heap.c_allocator, .clear_route_recovery_status);
    try tickNoop(&app);
    try std.testing.expect(app.shell.activityProjection() == .none);

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .terminal_provider_error,
        .attempt = 3,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });
    try tickNoop(&app);
    switch (app.shell.activityProjection()) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings("⚠ Provider unavailable · stopped after 3 attempts", thinking.label),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "core.app_worker_runtime replaces a waiting status with its terminal attempt" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &testWaitingStatus(1) });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .terminal_provider_error,
        .attempt = 1,
        .diagnostic = types.ModelFailureDiagnostic.init("TestProviderSerializationFailed"),
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });
    try tickNoop(&app);

    switch (app.shell.activityProjection()) {
        .turn_thinking => |thinking| try std.testing.expectEqualStrings(
            "⚠ Provider unavailable · test provider serialization failed · stopped after 1 attempt",
            thinking.label,
        ),
        .none, .tool_slot => return error.TestUnexpectedResult,
    }
}

test "core.app_worker_runtime a recovery leaves no status and no recovered summary" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().stream.active = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &testWaitingStatus(2) });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .recovered,
        .text = testRecoveryText("Connection lost · retrying (try 2) · 5s"),
        .attempt = 2,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .compacted_summary = .{
        .summary = try std.heap.c_allocator.dupe(u8, "summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } }, .summary = .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    } } });

    const Capture = struct {
        fn history(ctx: *anyopaque, finished: types.FinishedPrompt) !HistoryDelivery {
            const inner: *FakeApp = @ptrCast(@alignCast(ctx));
            if (finished.summary) |summary| {
                _ = try inner.shell.lifecycle.appendTurnSummaryEntry(inner.alloc, summary);
            }
            return .{ .settled = .committed };
        }
    };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&app);
    handlers.append_history_turn = Capture.history;
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.shell.activityProjection() == .none);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(std.mem.find(u8, app.shell.lifecycle.notebook.entries.items[0].raw_bytes.bytes, ui_render.dim_style) != null);
    try std.testing.expect(std.mem.find(u8, app.shell.lifecycle.notebook.entries.items[0].raw_bytes.bytes, "  2m 10s (↑10k ↓5k)") != null);
    try std.testing.expect(std.mem.find(u8, app.shell.lifecycle.notebook.entries.items[0].raw_bytes.bytes, "✓ recovered") == null);
}

test "core.app_worker_runtime writes a terminal route recovery where it happened" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .terminal_provider_error,
        .attempt = 2,
        .cause = .rate_limited,
    } });
    try tickNoop(&app);

    const written = app.transcript.items;
    try std.testing.expect(std.mem.startsWith(u8, written, "recovery:"));
    try std.testing.expect(std.mem.find(u8, written, "stopped after 2 attempts") != null);
    try std.testing.expect(std.mem.find(u8, written, "kind: terminal_provider_error") != null);
    try std.testing.expect(std.mem.find(u8, written, "cause: rate_limited") != null);
    try std.testing.expect(std.mem.find(u8, written, "attempt: 2") != null);
}

test "core.app_worker_runtime writes a model call as a full-only notice without draining paced text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const Capture = struct {
        var drains: usize = 0;
        var notice: ?types.SemanticNotice = null;
        var body: [256]u8 = undefined;
        var body_len: usize = 0;
        fn drain(_: *anyopaque) !AssistantTextDrainResult {
            drains += 1;
            return .drained;
        }
        fn write(_: *anyopaque, value: types.SemanticNotice) !void {
            @memcpy(body[0..value.body.len], value.body);
            body_len = value.body.len;
            notice = value;
        }
    };
    var handlers = NoopBridge.handlers(&app);
    handlers.drain_assistant_text = Capture.drain;
    handlers.semantic_notice = Capture.write;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .model_call = &.{
        .at_ms = 1_000,
        .elapsed_ms = 2_140,
        .provider = "gateway",
        .model = "anthropic/claude-opus-4.8",
        .generation_id = "gen_01JC7P5XQ2M8VZ",
        .input_tokens = 1_204,
        .output_tokens = 188,
    } });
    try Runtime(FakeApp).tick(&app, app.agent(), handlers);

    // Nothing was pending, so the line is written at once, and never by
    // showing paced text early.
    try std.testing.expectEqual(@as(usize, 0), Capture.drains);
    const notice = Capture.notice.?;
    try std.testing.expectEqualStrings(full_transcript_metadata.model_call_topic, notice.topic);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, notice.visibility);
    try std.testing.expectEqual(types.NoticeTone.neutral, notice.tone);
    try std.testing.expectEqualStrings(
        "claude-opus-4.8 · 2.1 s · in 1,204 · out 188 · gen_01JC7P5XQ2M8VZ",
        Capture.body[0..Capture.body_len],
    );
}

test "a failed call fx sends again shows as a warning in Ctrl+O, and only a final failure as an error" {
    const Capture = struct {
        var tones: [2]types.NoticeTone = undefined;
        var count: usize = 0;
        fn write(_: *anyopaque, notice: types.SemanticNotice) !void {
            tones[count] = notice.tone;
            count += 1;
        }
    };
    Capture.count = 0;
    var ctx: u8 = 0;
    const failed: types.ModelCallRecord = .{ .at_ms = 1, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "ReadFailed" };
    var retried = failed;
    retried.next_try = 2;
    try writeModelCallNotice(&ctx, Capture.write, retried, false);
    try writeModelCallNotice(&ctx, Capture.write, failed, false);
    try std.testing.expectEqual(types.NoticeTone.warning, Capture.tones[0]);
    try std.testing.expectEqual(types.NoticeTone.@"error", Capture.tones[1]);
}

test "a call line of the turn the person stopped is marked for its place above that turn's end, and a later turn's is not" {
    const Capture = struct {
        var marks: [2]bool = undefined;
        var count: usize = 0;
        fn write(_: *anyopaque, notice: types.SemanticNotice) !void {
            marks[count] = notice.of_stopped_turn;
            count += 1;
        }
    };
    Capture.count = 0;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var handlers = NoopBridge.handlers(&app);
    handlers.semantic_notice = Capture.write;
    const call: types.ModelCallRecord = .{ .at_ms = 1, .outcome = .failed, .provider = "gateway", .model = "m", .failure = "unavailable" };

    // Esc stopped turn 1; its failed call settles as the turn ends.
    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 1;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .model_call = &call });
    try queueTurnFinished(&app, 1, .interrupted);
    try Runtime(FakeApp).tick(&app, app.agent(), handlers);

    // The next turn's call, with nothing stopped.
    app.agent().worker.worker_cancel_requested.store(false, .seq_cst);
    app.agent().worker.active_turn_id = 2;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .model_call = &call });
    try Runtime(FakeApp).tick(&app, app.agent(), handlers);

    try std.testing.expectEqual(@as(usize, 2), Capture.count);
    try std.testing.expect(Capture.marks[0]);
    try std.testing.expect(!Capture.marks[1]);
}

const test_held_call: types.ModelCallRecord = .{
    .at_ms = 1_000,
    .elapsed_ms = 900,
    .provider = "gateway",
    .model = "openai/gpt-5.4",
    .generation_id = "gen_held",
};

test "app worker holds a model call's line behind paced text instead of showing the text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    const text = "reply before the call";
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast(text) },
    });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .model_call = &test_held_call });
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    // An approval opening now would find the text still unshown.
    try std.testing.expectEqual(@as(usize, 0), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 0), bridge.notice_count);
    try std.testing.expectEqual(@as(usize, 0), bridge.held_call_lines);
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(bridge.pacer.hasPending());

    try bridge.drainPacer();
    try std.testing.expectEqual(@as(usize, 1), bridge.held_call_lines);
    try std.testing.expectEqual(text.len, bridge.emitted_when_call_written);
    try std.testing.expectEqual(@as(usize, 0), bridge.notice_count);
    try std.testing.expect(!bridge.pacer.hasPending());
}

test "app worker writes a held model call's line before the tool that shows its text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    const text = "reading the file";
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast(text) },
    });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .model_call = &test_held_call });
    try queueToolStart(&app, 1, "read_a", "read_file");
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    // The tool's drain shows the text, then the line, then the tool.
    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 1), bridge.held_call_lines);
    try std.testing.expectEqual(text.len, bridge.emitted_when_call_written);
    try std.testing.expectEqual(@as(usize, 1), bridge.entries_when_call_written);
    try std.testing.expectEqual(@as(usize, 2), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[1] == .raw_bytes);
}

test "core.app_worker_runtime keeps recovery module statuses out of the transcript" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &testWaitingStatus(1) });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .recovered,
        .text = testRecoveryText("Connection lost · retrying (try 2) · 5s"),
        .attempt = 2,
    } });
    try tickNoop(&app);

    try std.testing.expect(std.mem.find(u8, app.transcript.items, "recovery:") == null);
    try std.testing.expect(app.shell.activityProjection() == .none);
}

test "core.app_worker_runtime records status render events only when key changes" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const tick_a: types.RouteRecoveryStatus = .{
        .kind = .waiting,
        .attempt = 2,
        .failure = .offline,
        .text = testRecoveryText("Offline · retrying in 4s (try 2)"),
    };
    var tick_b = tick_a;
    tick_b.text = testRecoveryText("Offline · retrying in 3s (try 2)");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &tick_a });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &tick_b });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .retrying,
        .attempt = 2,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .clear_route_recovery_status);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .clear_route_recovery_status);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .api_status_text = try std.heap.c_allocator.dupe(u8, "secret-token-text") });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .api_status_text = try std.heap.c_allocator.dupe(u8, "other-secret-text") });
    try tickNoop(&app);

    var events: [16]diagnostics.RenderEvent = undefined;
    const total = diagnostics.snapshotRenderEvents(&events);
    var status_details: [8][]const u8 = undefined;
    var status_count: usize = 0;
    for (events[0..total]) |*event| {
        if (event.kind != .status) continue;
        try std.testing.expect(status_count < status_details.len);
        status_details[status_count] = event.detail();
        status_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), status_count);
    try std.testing.expectEqualStrings("waiting attempt=2 cause=offline", status_details[0]);
    try std.testing.expectEqualStrings("retrying attempt=2", status_details[1]);
    try std.testing.expectEqualStrings("cleared", status_details[2]);
    try std.testing.expectEqualStrings("api_status", status_details[3]);
}

test "core.app_worker_runtime skips the recovery record for statuses dropped by cancellation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    app.agent().stream.active = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .terminal_provider_error,
        .attempt = 1,
    } });
    try tickNoop(&app);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "recovery:") == null);
}

test "writeRouteRecoveryBody omits absent facts" {
    const alloc = std.testing.allocator;
    var body: std.Io.Writer.Allocating = .init(alloc);
    defer body.deinit();

    try writeRouteRecoveryBody(&body.writer, .{
        .kind = .terminal_provider_error,
        .attempt = 3,
        .diagnostic = types.ModelFailureDiagnostic.init("TestProviderSerializationFailed"),
    });

    try std.testing.expect(std.mem.find(u8, body.written(), "kind: terminal_provider_error") != null);
    try std.testing.expect(std.mem.find(u8, body.written(), "attempt: 3") != null);
    try std.testing.expect(std.mem.find(u8, body.written(), "diagnostic: TestProviderSerializationFailed") != null);
    try std.testing.expect(std.mem.find(u8, body.written(), "cause:") == null);
}

test "core.app_worker_runtime projects API status text as sticky status row" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .api_status_text = try std.heap.c_allocator.dupe(u8, "⚠ API access denied · HTTP 403 · Provider: wafer") });
    try tickNoop(&app);

    switch (app.shell.activityProjection()) {
        .turn_thinking => |thinking| {
            try std.testing.expectEqual(activity_runtime.ActivityProjection.Tone.danger, thinking.tone);
            try std.testing.expectEqualStrings("⚠ API access denied · HTTP 403 · Provider: wafer", thinking.label);
        },
        .none, .tool_slot => return error.TestUnexpectedResult,
    }

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("next"), .images = &.{} } });
    try tickNoop(&app);
    try std.testing.expect(app.shell.activityProjection() == .none);
}

test "core.app_worker_runtime suppresses route recovery activity while question is active" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .route_recovery_status = &.{
        .kind = .content_filter,
    } });
    try tickNoop(&app);

    var active_buf: [256]u8 = undefined;
    var input = InputRuntime{};
    defer input.deinit(std.testing.allocator);
    const ctx = render_input.RenderContext{
        .stream = app.agent().stream,
        .has_api_key = true,
        .model = "gpt-5.1",
        .question = .{
            .current_entry = null,
            .current_index = 0,
            .entry_count = 0,
        },
        .activity = app.shell.activityProjection(),
        .input = &input,
    };
    try std.testing.expect(render_input.frameOwnedActivityProjection(&active_buf, &app.shell.lifecycle, ctx, null) == .none);
}

test "core.app_worker_runtime drops turn token updates during cancellation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    app.agent().stream.active = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_token_update = .{ .input_tokens = 10, .output_tokens = 4 } });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
}

test "core.app_worker_runtime syncState does not start activity for idle queued prompt" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.queued_count = 1;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime syncState does not start activity for idle processing snapshot" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime syncState preserves already visible processing activity" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .token_progress = .{ .input_tokens = 8, .output_tokens = 13 },
    };

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(u64, 8), app.agent().stream.token_progress.input_tokens);
    try std.testing.expectEqual(@as(u64, 13), app.agent().stream.token_progress.output_tokens);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime syncState preserves activity when cancellation continues the turn" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    app.agent().worker.cancel_continues_turn = true;
    app.agent().stream = .{
        .active = true,
        .phase = .generating,
        .token_progress = .{ .input_tokens = 8, .output_tokens = 13 },
    };

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(types.TurnPhase.generating, app.agent().stream.phase);
    try std.testing.expectEqual(@as(u64, 13), app.agent().stream.token_progress.output_tokens);
}

test "core.app_worker_runtime syncState preserves footer until cancelled tool terminal" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    app.agent().stream.active = true;
    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "command" };
    _ = try app.shell.applyToolLifecycle(std.testing.allocator, .{ .authoritative_started = .{
        .id = lifecycle_id,
        .reconciles_provisional_call_id = null,
        .tool_name = "run_command",
        .activity_kind = .command,
    } });
    app.shell.render_requests.clearReason(.footer);

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(!app.shell.render_requests.hasReason(.footer));

    _ = try app.shell.applyToolLifecycle(std.testing.allocator, .{ .terminal = .{
        .id = lifecycle_id,
        .outcome = .{ .kind = .cancelled, .summary = "Cancelled sleep 30" },
    } });
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime queued command completion preserves three thousand canonical records" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();

    var chunks: [4]std.ArrayList(u8) = .{ .empty, .empty, .empty, .empty };
    defer for (&chunks) |*chunk| chunk.deinit(alloc);
    for (0..750) |_| try chunks[0].appendSlice(alloc, "stdout-a\n");
    for (0..750) |_| try chunks[1].appendSlice(alloc, "stderr-a\n");
    for (0..749) |_| try chunks[2].appendSlice(alloc, "stdout-b\n");
    try chunks[2].appendSlice(alloc, "replaced\rstdout-b\n");
    for (0..749) |_| try chunks[3].appendSlice(alloc, "stderr-b\n");
    try chunks[3].appendSlice(alloc, "unterminated");

    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 31,
        .call_id = "compact-count",
    };
    inline for (
        [_]command_output_content.Stream{ .stdout, .stderr, .stdout, .stderr },
        0..,
    ) |stream, index| {
        try Runtime(FakeApp).pushCommandOutput(
            &app,
            (&app).agent(),
            lifecycle_id,
            stream,
            chunks[index].items,
        );
    }

    const Capture = struct {
        app: *FakeApp,
        metrics: types.Metrics = .{},
        output_count: usize = 0,

        const styles: transcript_runtime.Styles = .{
            .system_notice_label_style = "",
            .system_notice_text_style = "",
            .reset_style = "",
            .dim_style = "",
            .red_style = "",
        };

        fn output(
            raw: *anyopaque,
            id: ?types.ToolLifecycleId,
            stream: command_output_content.Stream,
            text: []const u8,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.app.shell.command_output_display.touched = true;
            try self.app.shell.lifecycle.writeCommandOutputChunkForLifecycle(
                self.app.alloc,
                &self.metrics,
                styles,
                id,
                stream,
                text,
                true,
            );
            self.output_count += 1;
            if (self.output_count == 4) {
                try Runtime(FakeApp).pushCommandOutputComplete(self.app, (self.app).agent(), id);
            }
        }

        fn outputComplete(raw: *anyopaque, id: ?types.ToolLifecycleId) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try self.app.shell.lifecycle.flushCommandOutputSummaryForLifecycle(
                self.app.alloc,
                &self.metrics,
                styles,
                id,
                true,
            );
        }
    };
    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.command_output = Capture.output;
    handlers.command_output_complete = Capture.outputComplete;

    app.agent().stream.active = true;
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(app.shell.command_output_display.touched);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    var block = &app.shell.lifecycle.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 3_000), block.total_lines);
    try std.testing.expectEqual(@as(usize, 2_995), block.total_lines - 5);
    try std.testing.expectEqualStrings("stdout-a", block.lines.items[0].text);
    try std.testing.expectEqual(.stderr, block.lines.items[750].stream);
    try std.testing.expectEqualStrings("stdout-b", block.lines.items[2_249].text);
    try std.testing.expectEqualStrings("unterminated", block.lines.items[2_999].text);
    try std.testing.expect(!block.lines.items[2_999].terminated);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    block = &app.shell.lifecycle.notebook.command_output_blocks.items[0];
    try std.testing.expectEqual(@as(usize, 3_000), block.total_lines);
    try std.testing.expectEqualStrings("unterminated", block.lines.items[2_999].text);
}

test "core.app_worker_runtime syncState mirrors approvals without opening a pending question" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var review = try diff_mod.FileReview.init(std.testing.allocator, "before\n", "after\n");
    defer review.deinit(std.testing.allocator);
    var replacement_review = try diff_mod.FileReview.init(std.testing.allocator, "before\n", "after again\n");
    defer replacement_review.deinit(std.testing.allocator);

    var path = "note.txt".*;
    var removed = "before".*;
    var added = "after".*;
    var lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 2, .text = &removed },
        .{ .op = .addition, .new_line = 2, .text = &added },
    };
    app.agent().worker.processing = true;
    app.agent().worker.pending_permission_review = &review;
    app.agent().worker.pending_permission_request = .{
        .label = "edit_file note.txt",
        .file = .{
            .kind = .edit,
            .intent = .mutation,
            .preview = .{
                .path = &path,
                .lines = &lines,
                .additions = 1,
                .deletions = 1,
                .truncated = false,
            },
            .scope = .workspace_files,
        },
    };
    app.agent().worker.pending_question = true;

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    path[0] = 'N';
    removed[0] = 'B';
    added[0] = 'A';
    lines[0].old_line = 9;

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 0), app.agent().question_prompt.sync_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
    try std.testing.expectEqualStrings(
        "edit_file note.txt",
        app.agent().approval_prompt.request.?.label,
    );
    try std.testing.expectEqualStrings(
        "note.txt",
        app.agent().approval_prompt.request.?.file.?.preview.path,
    );
    try std.testing.expectEqualStrings(
        "before",
        app.agent().approval_prompt.request.?.file.?.preview.lines[0].text,
    );
    try std.testing.expectEqual(
        @as(?u32, 2),
        app.agent().approval_prompt.request.?.file.?.preview.lines[0].old_line,
    );
    try std.testing.expect(app.agent().approval_prompt.review != null);
    try std.testing.expect(app.agent().approval_prompt.review_source == &review);
    try std.testing.expectEqual(
        app.agent().approval_prompt.request.?.id,
        app.agent().approval_prompt.review_request_id,
    );

    const approval_id = app.agent().approval_prompt.request.?.id;
    app.approval_screen.scrollDocument(4);
    app.approval_screen.recordScreenCommit(approval_id, .{
        .request_id = approval_id,
        .rows = 24,
        .cols = 80,
        .identity_visible = true,
        .all_decision_controls_visible = true,
        .changed_or_notice_visible = true,
        .document_scrollable = true,
        .choice_index = 0,
        .choice_labels_whole = @splat(true),
    });
    app.agent().worker.pending_permission_review = &replacement_review;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(app.agent().approval_prompt.review_source == &replacement_review);
    const kept = &(app.agent().approval_prompt.review orelse return error.MissingReview);
    const viewport = try kept.view().viewport(std.testing.allocator, 0, kept.view().rowCount());
    defer std.testing.allocator.free(viewport.lines);
    var shows_replacement = false;
    for (viewport.lines) |line| {
        shows_replacement = shows_replacement or std.mem.eql(u8, line.text, "after again");
    }
    try std.testing.expect(shows_replacement);
    try std.testing.expectEqual(@as(usize, 0), app.approval_screen.document_scroll_rows);
    try std.testing.expect(app.approval_screen.screen_commit == null);

    app.shell.render_requests.clearReason(.footer);
    app.shell.render_requests.clearReason(.modal);
    app.agent().worker.processing = false;
    app.agent().worker.pending_permission_request = null;
    app.agent().worker.pending_question = false;
    app.agent().question_prompt.active = true;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.agent().question_prompt.clear_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "core.app_worker_runtime syncState clears a completed approval" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().worker.pending_permission_request = .{
        .id = 42,
        .label = "shell.run test",
    };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expect(app.agent().approval_prompt.isActive());

    app.agent().worker.processing = false;
    app.agent().worker.pending_permission_request = null;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "core.app_worker_runtime syncState freezes the turn clock while an approval waits" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    // A turn is processing when an approval opens: the elapsed clock must
    // freeze so approval wait time is not counted as thinking.
    app.agent().worker.processing = true;
    app.agent().worker.pending_permission_request = .{
        .id = 7,
        .label = "shell.run test",
    };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expect(app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expect(app.agent().stream.waiting_since_ms > 0);

    // Approval resolved but the turn keeps processing: the freeze releases and
    // the running clock resumes with no wait state left behind.
    app.agent().worker.pending_permission_request = null;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expect(!app.agent().approval_prompt.isActive());
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(i64, 0), app.agent().stream.waiting_since_ms);
}

test "core.app_worker_runtime syncState holds the turn clock while a compaction runs" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    app.agent().stream.turn_started_ms = io_mod.milliTimestamp() - 615_000;
    const id = app.agent().worker.compaction.begin(.automatic, 1, io_mod.milliTimestamp());
    app.agent().worker.compaction.running(id, .summary);
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expect(app.agent().stream.waiting_since_ms > 0);

    // A failed compaction's feedback stays on screen but holds nothing.
    app.agent().worker.compaction.settle(id, compaction_activity.failure(error.ConnectionTimedOut, .summary, false), io_mod.milliTimestamp());
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(i64, 0), app.agent().stream.waiting_since_ms);
}

test "core.app_worker_runtime emits permission attention once when approval opens" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 73;

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expectEqual(@as(usize, 0), app.attention_count);

    app.agent().worker.pending_permission_request = .{
        .id = 1,
        .label = "run command",
    };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expectEqual(@as(usize, 1), app.attention_count);
    try std.testing.expectEqual(@as(u64, 73), app.last_attention_turn_id);
    try std.testing.expectEqual(
        @as(?@import("../notifications/notification_contract.zig").AttentionKind, .permission),
        app.last_attention_kind,
    );

    app.agent().worker.pending_permission_request = .{
        .id = 2,
        .label = "replacement",
    };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expectEqual(@as(usize, 1), app.attention_count);
}

test "core.app_worker_runtime signals an approval for the person that replaces one the parent was to answer" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.parent_routed_request = 1;

    app.agent().worker.pending_permission_request = .{ .id = 1, .label = "parent answers" };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expectEqual(@as(usize, 0), app.attention_count);

    // The parent answers it on its own worker, and a command's `fx mcp call`
    // asks the person before this thread sees the prompt empty.
    app.agent().worker.pending_permission_request = .{ .id = 2, .label = "fx mcp call" };
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));
    try std.testing.expectEqual(@as(usize, 1), app.attention_count);
}

test "core.app_worker_runtime emits question and route recovery attention only for active prompts" {
    const cases = [_]struct {
        source: worker_runtime.QuestionPromptSource,
        expected: @import("../notifications/notification_contract.zig").AttentionKind,
    }{
        .{ .source = .agent_question, .expected = .question },
        .{ .source = .mcp_elicitation, .expected = .question },
        .{ .source = .compaction, .expected = .question },
        .{ .source = .route_recovery, .expected = .route_recovery },
    };

    for (cases) |case| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        app.agent().worker.processing = true;
        app.agent().worker.active_turn_id = 81;
        app.agent().worker.pending_question = true;
        app.agent().worker.pending_question_source = case.source;
        try app.agent().worker.pushEvent(std.heap.c_allocator, .question_requested);
        try app.agent().worker.pushEvent(std.heap.c_allocator, .question_requested);

        try Runtime(FakeApp).tick(&app, (&app).agent(), NoopBridge.handlers(&app));

        try std.testing.expectEqual(@as(usize, 1), app.attention_count);
        try std.testing.expectEqual(@as(u64, 81), app.last_attention_turn_id);
        try std.testing.expectEqual(@as(?@import("../notifications/notification_contract.zig").AttentionKind, case.expected), app.last_attention_kind);
    }

    var invalid = FakeApp.init(std.testing.allocator);
    defer invalid.deinit();
    invalid.agent().worker.processing = true;
    invalid.agent().worker.pending_question = true;
    invalid.agent().question_prompt.activate_on_sync = false;
    try invalid.agent().worker.pushEvent(std.heap.c_allocator, .question_requested);
    try Runtime(FakeApp).tick(&invalid, (&invalid).agent(), NoopBridge.handlers(&invalid));
    try std.testing.expectEqual(@as(usize, 0), invalid.attention_count);
}

test "core.app_worker_runtime syncState clears a completed question" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().question_prompt.active = true;
    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.agent().question_prompt.clear_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "core.app_worker_runtime cancellation ignores late tool progress before turn finalization" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "visible-call" };
    try queueToolStart(&app, lifecycle_id.turn_id, lifecycle_id.call_id, "read_file");
    try tickNoop(&app);
    const entry_id = app.shell.toolActivityRecord(lifecycle_id).?.entry_id;
    const label_before = try std.testing.allocator.dupe(
        u8,
        app.shell.toolStatusEntryLabel(entry_id) orelse return error.TestExpectedEqual,
    );
    defer std.testing.allocator.free(label_before);

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try queueLifecycle(&app, .{ .progress = .{
        .id = lifecycle_id,
        .text = "late progress",
    } });
    try tickNoop(&app);

    const label_after = app.shell.toolStatusEntryLabel(entry_id) orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(label_before, label_after);
}

test "core.app_worker_runtime cancellation defers split tool lifecycle until terminal closure" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "late-call" };
    try queueToolStart(&app, lifecycle_id.turn_id, lifecycle_id.call_id, "read_file");
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());

    try queueLifecycle(&app, .{ .progress = .{
        .id = lifecycle_id,
        .text = "late progress",
    } });
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.pending().len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());

    try queueToolTerminal(&app, lifecycle_id.turn_id, lifecycle_id.call_id, .cancelled, "Cancelled read");
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
    const entry_id = app.shell.toolActivityRecord(lifecycle_id).?.entry_id;
    const label = app.shell.toolStatusEntryLabel(entry_id) orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, label, "Cancelled read") != null);
    try std.testing.expect(std.mem.find(u8, label, "late progress") == null);

    try queueTurnFinished(&app, lifecycle_id.turn_id, .interrupted);
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
}

test "core.app_worker_runtime cancellation drops tool starts after interrupted turn finalization" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    try queueTurnFinished(&app, 1, .interrupted);
    try tickNoop(&app);
    try std.testing.expectEqual(@as(u64, 1), app.shell.finalizedToolTurnWatermark());

    try queueToolStart(&app, 1, "late-call", "read_file");
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
}

test "core.app_worker_runtime cancellation admits terminal closure for visible tool" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 1, .call_id = "visible-call" };
    try queueToolStart(&app, lifecycle_id.turn_id, lifecycle_id.call_id, "read_file");
    try tickNoop(&app);
    const entry_id = app.shell.toolActivityRecord(lifecycle_id).?.entry_id;

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try queueToolTerminal(&app, lifecycle_id.turn_id, lifecycle_id.call_id, .cancelled, "Cancelled read");
    try queueTurnFinished(&app, lifecycle_id.turn_id, .interrupted);
    try tickNoop(&app);

    const label = app.shell.toolStatusEntryLabel(entry_id) orelse return error.TestExpectedEqual;
    try std.testing.expect(std.mem.find(u8, label, "Cancelled read") != null);
}

test "core.app_worker_runtime cancellation suppresses payloads but retains turn finalization" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    try queueToolStart(&app, 1, "call", "read_file");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
        .text = @constCast("hidden"),
    } });
    try queueToolTerminal(&app, 1, "call", .cancelled, "Cancelled read");
    try queueTurnFinished(&app, 1, .interrupted);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = .{ .compacted_summary = .{
            .summary = @constCast("history"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    } });

    const Capture = struct {
        text_count: usize = 0,
        history_count: usize = 0,

        fn text(raw: *anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.text_count += 1;
        }

        fn history(raw: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.history_count += 1;
            return .{ .settled = .committed };
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.append_text = Capture.text;
    handlers.append_history_turn = Capture.history;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 0), capture.text_count);
    try std.testing.expectEqual(@as(usize, 1), capture.history_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
    try std.testing.expectEqual(@as(u64, 1), app.shell.finalizedToolTurnWatermark());
}

test "core.app_worker_runtime cancellation snapshot stays coupled to detached event prefix" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    app.agent().worker.reset_cancel_after_take_events = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
        .text = @constCast("late text"),
    } });

    const Capture = struct {
        text_count: usize = 0,

        fn text(raw: *anyopaque, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.text_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.append_text = Capture.text;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expect(!app.agent().worker.worker_cancel_requested.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), capture.text_count);
}

test "core.app_worker_runtime publishes rendered block before opening tool entries" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("assistant before tools") },
    });
    try queueLifecycle(&app, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "read_a" },
        .tool_name = "read_file",
        .activity_kind = .read,
    } });
    try queueToolStart(&app, 1, "grep_b", "grep");

    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 2), bridge.drain_count);
    try std.testing.expect(!bridge.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
    try std.testing.expectEqual(@as(usize, 3), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[2] == .raw_bytes);
    try std.testing.expectEqualStrings(
        "assistant before tools",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.tool_status,
        app.shell.lifecycle.notebook.entries.items[1].raw_bytes.class,
    );
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.tool_status,
        app.shell.lifecycle.notebook.entries.items[2].raw_bytes.class,
    );
    try std.testing.expectEqualStrings(
        "● read_file\x1b[0m\n",
        app.shell.lifecycle.notebook.entries.items[1].raw_bytes.bytes,
    );
    try std.testing.expectEqualStrings(
        "● grep\x1b[0m\n",
        app.shell.lifecycle.notebook.entries.items[2].raw_bytes.bytes,
    );
    try std.testing.expectEqual(@as(usize, 2), app.shell.lifecyclePinCount());
}

test "core.app_worker_runtime structural separator preserves running phase during tool composition" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .phase = .running,
    };

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("\n") },
    });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnPhase.running, app.agent().stream.phase);
}

test "core.app_worker_runtime provisional tool start switches generating to running" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .phase = .generating,
    };

    try queueLifecycle(&app, .{ .provisional = .{
        .id = .{ .turn_id = 1, .call_id = "read_a" },
        .tool_name = "read_file",
        .activity_kind = .read,
    } });

    try tickNoop(&app);

    try std.testing.expectEqual(types.TurnPhase.running, app.agent().stream.phase);
    try std.testing.expectEqual(
        @as(?types.ToolActivityKind, .read),
        app.agent().stream.last_activity_kind,
    );
}

test "core.app_worker_runtime lifecycle boundary survives an incomplete assistant ANSI tail exactly once" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("visible\x1b[1") },
    });
    try queueToolStart(&app, 1, "read_a", "read_file");

    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 2), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(app.shell.lifecycle.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expectEqual(@as(usize, 1), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecyclePinCount());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "app worker drains prior paced batch without splitting assistant turn" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("paced before start") },
    });
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());
    try bridge.drainPacer();

    try std.testing.expect(!bridge.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "paced before start",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );

    try queueToolStart(&app, 1, "later", "read_file");
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 2), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "paced before start",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
    try std.testing.expectEqual(
        transcript_runtime.RawEntryClass.tool_status,
        app.shell.lifecycle.notebook.entries.items[1].raw_bytes.class,
    );
    try std.testing.expect(!bridge.pacer.hasPending());
}

test "core.app_worker_runtime question boundary drains paced text before opening the prompt" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("paced before question") },
    });
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());
    try bridge.drainPacer();
    try std.testing.expect(!bridge.pacer.hasPending());

    app.agent().worker.pending_question = true;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .question_requested);
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expect(app.agent().question_prompt.isActive());
    try std.testing.expectEqual(@as(usize, 1), app.agent().question_prompt.sync_count);
    try std.testing.expect(!bridge.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "paced before question",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
}

test "core.app_worker_runtime prompt boundary drains paced text before writing the user card" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("paced before prompt") },
    });
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());
    try bridge.drainPacer();
    try std.testing.expect(!bridge.pacer.hasPending());

    app.agent().stream = .{
        .active = true,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .begin_prompt = &.{
            .text = @constCast("next prompt"),
            .images = &.{},
        },
    });
    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 1), bridge.user_prompt_count);
    try std.testing.expect(!bridge.pacer_pending_when_user_prompt_written);
    try std.testing.expect(!bridge.pacer.hasPending());
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "paced before prompt",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
}

test "core.app_worker_runtime feedback boundary drains paced text before writing the user card" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().stream = .{ .active = true, .phase = .generating };
    app.shell.render_requests.clearReason(.footer);

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("cancelled response tail") },
    });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .append_user_feedback = @constCast("steer now"),
    });

    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 1), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 1), bridge.user_prompt_count);
    try std.testing.expect(!bridge.pacer_pending_when_user_prompt_written);
    try std.testing.expect(bridge.assistant_present_when_user_prompt_written);
    try std.testing.expect(!bridge.pacer.hasPending());
    try std.testing.expectEqual(types.TurnPhase.working, app.agent().stream.phase);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expectEqualStrings(
        "cancelled response tail",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
}

test "core.app_worker_runtime blocked prompt drain retains the prompt before reset or write" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .token_progress = .{ .input_tokens = 10, .output_tokens = 20 },
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .begin_prompt = &.{
            .text = @constCast("next prompt"),
            .images = &.{},
        },
    });

    const Capture = struct {
        drain_count: usize = 0,
        user_prompt_count: usize = 0,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return if (self.drain_count == 1) .blocked else .drained;
        }

        fn writeUserPrompt(raw: *anyopaque, _: types.UserTurn) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.user_prompt_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.write_user_prompt = Capture.writeUserPrompt;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 1), capture.drain_count);
    try std.testing.expectEqual(@as(usize, 0), capture.user_prompt_count);
    try std.testing.expectEqual(@as(u64, 10), app.agent().stream.token_progress.input_tokens);
    try std.testing.expectEqual(@as(u64, 20), app.agent().stream.token_progress.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expect(app.agent().worker.events.pending()[0] == .begin_prompt);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 2), capture.drain_count);
    try std.testing.expectEqual(@as(usize, 1), capture.user_prompt_count);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(types.TurnTokenProgress{}, app.agent().stream.token_progress);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime lifecycle updates and turn finalization do not drain paced text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    try queueToolStart(&app, 1, "call", "read_file");
    try tickNoop(&app);

    const Capture = struct {
        drain_count: usize = 0,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return .drained;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;

    try queueLifecycle(&app, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "call" },
        .text = "Reading",
    } });
    try queueToolTerminal(&app, 1, "call", .completed, "Read");
    try queueTurnFinished(&app, 1, .completed);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 0), capture.drain_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
}

test "core.app_worker_runtime blocked assistant drain retains current event and suffix in order" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try queueToolStart(&app, 1, "blocked", "read_file");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .semantic_notice = &.{
        .topic = "system",
        .tone = .information,
        .body = "notice",
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .semantic_notice = &.{
        .topic = "context",
        .tone = .warning,
        .body = "context",
        .visibility = .full_only,
    } });

    const Capture = struct {
        drain_count: usize = 0,
        notice_count: usize = 0,
        context_notice_count: usize = 0,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return if (self.drain_count == 1) .blocked else .drained;
        }

        fn notice(raw: *anyopaque, notice_value: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.notice_count += 1;
            if (notice_value.visibility == .full_only) self.context_notice_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.semantic_notice = Capture.notice;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 0), capture.notice_count);
    try std.testing.expectEqual(@as(usize, 0), capture.context_notice_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.events.pending().len);
    try std.testing.expect(app.agent().worker.events.pending()[0] == .tool_lifecycle);
    try std.testing.expect(app.agent().worker.events.pending()[1] == .semantic_notice);
    try std.testing.expect(app.agent().worker.events.pending()[2] == .semantic_notice);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.agent().worker.events.pending()[2].semantic_notice.visibility);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 2), capture.notice_count);
    try std.testing.expectEqual(@as(usize, 1), capture.context_notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecyclePinCount());
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime retains a thematic rule until paced text drains" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .thematic_rule,
    });

    const Capture = struct {
        drain_count: usize = 0,
        rule_count: usize = 0,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return if (self.drain_count == 1) .blocked else .drained;
        }

        fn appendThematicRule(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.rule_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.append_thematic_rule = Capture.appendThematicRule;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 0), capture.rule_count);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.pending().len);
    try std.testing.expect(app.agent().worker.events.pending()[0] == .assistant_presentation);
    try std.testing.expect(app.agent().worker.events.pending()[0].assistant_presentation == .thematic_rule);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 1), capture.rule_count);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime model picker event drains before one callback and modal request" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const Capture = struct {
        app: *FakeApp,
        order: [2]u8 = undefined,
        order_len: usize = 0,
        open_count: usize = 0,

        fn record(self: *@This(), value: u8) void {
            self.order[self.order_len] = value;
            self.order_len += 1;
        }

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.record('D');
            return .drained;
        }

        fn open(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(!self.app.shell.render_requests.hasReason(.modal));
            self.open_count += 1;
            self.record('O');
        }
    };

    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.open_model_picker = Capture.open;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .open_model_picker);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqualStrings("DO", capture.order[0..capture.order_len]);
    try std.testing.expectEqual(@as(usize, 1), capture.open_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.modal));
}

test "core.app_worker_runtime assistant drain preserves callback errors before lifecycle reduction" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try queueToolStart(&app, 1, "emit-failure", "read_file");
    var handlers = NoopBridge.handlers(&app);
    handlers.drain_assistant_text = struct {
        fn drain(_: *anyopaque) !AssistantTextDrainResult {
            return error.InjectedPacerEmitFailure;
        }
    }.drain;

    try std.testing.expectError(
        error.InjectedPacerEmitFailure,
        Runtime(FakeApp).tick(&app, (&app).agent(), handlers),
    );
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecycle.notebook.entries.items.len);
}

test "core.app_worker_runtime semantic notice handler failure returns through drain cleanup" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    try app.agent().worker.pushEvent(
        std.heap.c_allocator,
        .{ .semantic_notice = &.{
            .topic = "permissions",
            .tone = .success,
            .body = "approval",
            .visibility = .full_only,
        } },
    );
    try app.agent().worker.pushEvent(
        std.heap.c_allocator,
        .{ .semantic_notice = &.{
            .topic = "system",
            .tone = .information,
            .body = "unvisited suffix",
        } },
    );

    const Capture = struct {
        suffix_count: usize = 0,

        fn notice(raw: *anyopaque, notice_value: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, notice_value.body, "approval")) {
                try std.testing.expectEqual(types.NoticeVisibility.full_only, notice_value.visibility);
                return error.InjectedSemanticNoticeTranscriptFailure;
            }
            self.suffix_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.semantic_notice = Capture.notice;

    try std.testing.expectError(
        error.InjectedSemanticNoticeTranscriptFailure,
        Runtime(FakeApp).tick(&app, (&app).agent(), handlers),
    );
    try std.testing.expectEqual(@as(usize, 0), capture.suffix_count);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime text turn finishes after its rendered block" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("slow") },
    });
    try queueTurnFinished(&app, 1, .completed);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = .{ .compacted_summary = .{
            .summary = @constCast("history"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    } });

    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqual(@as(usize, 0), bridge.drain_count);
    try std.testing.expectEqual(@as(usize, 1), bridge.history_count);
    try std.testing.expectEqual(@as(usize, 1), app.persisted_finishes.items.len);
    try std.testing.expectEqual(@as(usize, 0), bridge.finish_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecycle.notebook.entries.items.len);
    try std.testing.expect(bridge.pacer.hasPending());
    try std.testing.expect(bridge.pacer.deferred_presentation != null);

    try bridge.tickPacer(0);
    try std.testing.expectEqualStrings(
        "slow",
        app.shell.lifecycle.notebook.entries.items[0].assistant_turn.segments.text.items,
    );
    try std.testing.expectEqual(@as(usize, 1), bridge.finish_count);
    try std.testing.expect(bridge.pacer.deferred_presentation == null);
    try std.testing.expect(!bridge.pacer.hasPending());
}

test "core.app_worker_runtime queued begin waits for deferred completed turn summary" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    var bridge = PacedTranscriptBridge.init(&app);
    defer bridge.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .text = @constCast("prior answer") },
    });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("prior prompt"), .images = &.{} },
            .assistant = @constCast("prior answer"),
        } },
        .summary = .{
            .thinking_duration_ms = 1_000,
            .turn_duration_ms = 2_000,
            .token_progress = .{ .output_tokens = 3 },
        },
        .terminal_outcome = .completed,
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .begin_prompt = &.{ .text = @constCast("queued prompt"), .images = &.{} },
    });

    try Runtime(FakeApp).tick(&app, (&app).agent(), bridge.handlers());

    try std.testing.expectEqualStrings("FU", bridge.orderSlice());
    try std.testing.expectEqual(@as(usize, 1), bridge.finish_count);
    try std.testing.expectEqual(@as(usize, 1), bridge.user_prompt_count);
    try std.testing.expect(!bridge.pacer_pending_when_user_prompt_written);
    try std.testing.expect(!bridge.pacer.hasPending());
}

test "core.app_worker_runtime split batches finalize lifecycle before history" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    try queueToolStart(&app, 1, "split", "read_file");
    try queueToolTerminal(&app, 1, "split", .completed, "Read");
    try queueTurnFinished(&app, 1, .completed);
    try tickNoop(&app);

    try std.testing.expectEqual(@as(u64, 1), app.shell.finalizedToolTurnWatermark());
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = .{ .compacted_summary = .{
            .summary = @constCast("history"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    } });
    const Capture = struct {
        app: *FakeApp,
        history_count: usize = 0,
        saw_finalized_fence: bool = false,

        fn history(raw: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.history_count += 1;
            self.saw_finalized_fence =
                self.app.shell.finalizedToolTurnWatermark() == 1 and
                self.app.shell.toolActivityRecordCount() == 0 and
                self.app.shell.lifecyclePinCount() == 0;
            return .{ .settled = .committed };
        }
    };
    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.append_history_turn = Capture.history;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 1), capture.history_count);
    try std.testing.expect(capture.saw_finalized_fence);
}

test "core.app_worker_runtime reset before drain fences interrupted prefix and keeps next turn live" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    try queueToolStart(&app, 1, "cancelled", "read_file");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
        .text = @constCast("late turn one"),
    } });
    try queueToolTerminal(&app, 1, "cancelled", .cancelled, "Cancelled");
    try queueTurnFinished(&app, 1, .interrupted);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("next"), .images = &.{} } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
        .text = @constCast("turn two"),
    } });
    try queueToolStart(&app, 2, "active", "run_command");

    const Capture = struct {
        late_text_seen: bool = false,
        next_text_seen: bool = false,

        fn text(raw: *anyopaque, value: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, value, "late turn one")) self.late_text_seen = true;
            if (std.mem.eql(u8, value, "turn two")) self.next_text_seen = true;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.append_text = Capture.text;

    app.agent().worker.worker_cancel_requested.store(false, .seq_cst);
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expect(!capture.late_text_seen);
    try std.testing.expect(capture.next_text_seen);
    try std.testing.expect(
        app.shell.toolActivityRecord(.{ .turn_id = 1, .call_id = "cancelled" }) == null,
    );
    try std.testing.expect(
        app.shell.toolActivityRecord(.{ .turn_id = 2, .call_id = "active" }) != null,
    );
    try std.testing.expectEqual(@as(usize, 1), app.shell.activeToolActivityCount());
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecyclePinCount());
    try std.testing.expectEqual(types.ToolActivityKind.command, app.agent().stream.last_activity_kind.?);
}

test "core.app_worker_runtime reducer error settles batch and skips suffix" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    try queueToolStart(&app, 1, "call", "read_file");
    try queueLifecycle(&app, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "call" },
        .text = "Reading",
    } });
    try queueToolTerminal(&app, 1, "call", .completed, "Read");
    app.shell.fail_next_update = true;

    try std.testing.expectError(
        error.InjectedTranscriptUpdateFailure,
        tickNoop(&app),
    );

    const record = app.shell.toolActivityRecord(.{ .turn_id = 1, .call_id = "call" }).?;
    try std.testing.expectEqual(activity_runtime.ToolLifecyclePhase.authoritative, record.phase);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecyclePinCount());
}

test "core.app_worker_runtime cancellation leaves an earlier completed segment drainable" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().worker.active_turn_id = 2;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try queueToolStart(&app, 1, "completed-call", "read_file");
    try queueToolTerminal(&app, 1, "completed-call", .completed, "Read");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("earlier completed answer") } });
    try queueTurnFinished(&app, 1, .completed);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast("later request") } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{ .turn_id = 2, .step_id = 1, .phase = .thinking } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("cancelled later answer") } });
    try queueTurnFinished(&app, 2, .interrupted);
    const Capture = struct {
        fn text(raw: *anyopaque, bytes: []const u8) !void {
            const target: *FakeApp = @ptrCast(@alignCast(raw));
            try target.transcript.appendSlice(target.alloc, bytes);
        }
    };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = &app;
    handlers.append_text = Capture.text;
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "earlier completed answer") != null);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "cancelled later answer") == null);
}

test "core.app_worker_runtime reducer failure preserves a completed turn in the suffix" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    try queueToolStart(&app, 1, "call", "read_file");
    try queueLifecycle(&app, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "call" },
        .text = "Reading",
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .assistant = .{
        .user = .{ .text = @constCast("accepted request") },
        .assistant = @constCast("completed answer"),
    } } } });
    app.shell.fail_next_update = true;
    try std.testing.expectError(error.InjectedTranscriptUpdateFailure, tickNoop(&app));
    try std.testing.expectEqual(@as(usize, 1), app.persisted_finishes.items.len);
    try std.testing.expectEqualStrings("completed answer", app.persisted_finishes.items[0].turn.assistant.assistant);
}

test "core.app_worker_runtime failed turn terminalizes tool lifecycle before error text" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    try queueToolStart(&app, 1, "call_1", "read_file");
    try queueLifecycle(&app, .{ .progress = .{
        .id = .{ .turn_id = 1, .call_id = "call_1" },
        .text = "● Reading",
    } });

    try tickNoop(&app);
    const entry_id = app.shell.focusedToolEntryId().?;

    try queueTurnFinished(&app, 1, .failed);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });
    app.agent().worker.processing = false;

    try tickNoop(&app);

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.agent().stream.last_activity_kind == null);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
    try std.testing.expectEqual(@as(usize, 0), app.shell.lifecyclePinCount());
    var failed_status_expected: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        try std.mem.print(
            &failed_status_expected,
            "{s}●{s} Tool failed",
            .{ ui_render.red_style, reset_style },
        ),
        app.shell.toolStatusEntryLabel(entry_id).?,
    );
}

test "core.app_worker_runtime error text resets active stream and requests footer" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const Capture = struct {
        app: *FakeApp,
        drain_count: usize = 0,
        saw_reset_stream: bool = false,
        saw_footer_request: bool = false,
        error_saw_drain: bool = false,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return .drained;
        }

        fn errorText(raw: *anyopaque, _: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.error_saw_drain = self.drain_count == 1;
            self.saw_reset_stream =
                !self.app.agent().stream.active and
                self.app.agent().stream.last_activity_kind == null;
            self.saw_footer_request =
                self.app.shell.render_requests.hasReason(.footer);
        }
    };
    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.error_text = Capture.errorText;

    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .phase = .generating,
        .last_activity_kind = .ask,
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 1), capture.drain_count);
    try std.testing.expect(capture.error_saw_drain);
    try std.testing.expect(capture.saw_reset_stream);
    try std.testing.expect(capture.saw_footer_request);
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());
}

test "core.app_worker_runtime blocked error drain retains the error and suffix in order" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const Capture = struct {
        drain_count: usize = 0,
        error_count: usize = 0,
        feedback_count: usize = 0,

        fn drain(raw: *anyopaque) !AssistantTextDrainResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.drain_count += 1;
            return if (self.drain_count == 1) .blocked else .drained;
        }

        fn errorText(raw: *anyopaque, _: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.error_count += 1;
            try std.testing.expectEqual(@as(usize, 2), self.drain_count);
        }

        fn feedback(raw: *anyopaque, _: types.UserTurn) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.feedback_count += 1;
            try std.testing.expectEqual(@as(usize, 1), self.error_count);
            try std.testing.expectEqual(@as(usize, 3), self.drain_count);
        }
    };

    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.drain_assistant_text = Capture.drain;
    handlers.error_text = Capture.errorText;
    handlers.write_user_prompt = Capture.feedback;

    app.agent().worker.processing = true;
    app.agent().stream = .{
        .active = true,
        .phase = .generating,
        .last_activity_kind = .ask,
    };
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .append_user_feedback = @constCast("after error"),
    });

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 1), capture.drain_count);
    try std.testing.expectEqual(@as(usize, 0), capture.error_count);
    try std.testing.expectEqual(@as(usize, 0), capture.feedback_count);
    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.pending().len);
    try std.testing.expect(app.agent().worker.events.pending()[0] == .error_text);
    try std.testing.expect(app.agent().worker.events.pending()[1] == .append_user_feedback);

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 3), capture.drain_count);
    try std.testing.expectEqual(@as(usize, 1), capture.error_count);
    try std.testing.expectEqual(@as(usize, 1), capture.feedback_count);
    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "core.app_worker_runtime counts each streamed reply piece in the reply's stream and the process's metrics" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    for ([_][]const u8{ "line one\n", "line two\n", "line three\n", "line four" }) |text| {
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast(text) } });
    }
    try queueToolStart(&app, 1, "read", "read_file");

    try tickNoop(&app);

    // Four text pieces and a tool's start in the reply; the process counts the reply's pieces.
    try std.testing.expectEqual(@as(usize, 5), app.agent().stream.chunks);
    try std.testing.expectEqual(@as(usize, 1), app.agent().stream.read_count);
    try std.testing.expectEqual(@as(usize, 4), app.metrics.stream_chunks);
}

test "core.app_worker_runtime tick drains events and updates thinking state" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    app.agent().worker.processing = true;
    app.agent().stream.active = true;
    try queueToolStart(&app, 1, "command", "run_command");
    try queueToolStart(&app, 1, "read", "read_file");

    try tickNoop(&app);

    try std.testing.expect(app.agent().stream.active);
    try std.testing.expectEqual(@as(usize, 2), app.agent().stream.chunks);
    try std.testing.expectEqual(@as(usize, 1), app.agent().stream.command_count);
    try std.testing.expectEqual(@as(usize, 1), app.agent().stream.read_count);
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "core.app_worker_runtime writes queued approval feedback after a tool terminal without reset" {
    const Capture = struct {
        app: *FakeApp,
        user_count: usize = 0,
        saw_feedback: bool = false,
        stream_remained_active: bool = false,

        fn user(raw: *anyopaque, prompt: types.UserTurn) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.user_count += 1;
            self.saw_feedback = std.mem.eql(u8, prompt.text, "read it after writing");
            self.stream_remained_active = self.app.agent().stream.active and
                self.app.agent().stream.token_progress.output_tokens == 7;
        }
    };

    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.agent().stream = .{ .active = true, .token_progress = .{ .output_tokens = 7 } };
    try queueToolStart(&app, 1, "call_feedback", "write_file");
    try queueToolTerminal(&app, 1, "call_feedback", .completed, "Wrote note.txt");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{
        .append_user_feedback = @constCast("read it after writing"),
    });

    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.write_user_prompt = Capture.user;
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 1), capture.user_count);
    try std.testing.expect(capture.saw_feedback);
    try std.testing.expect(capture.stream_remained_active);
}

test "core.app_worker_runtime drains diff block through bridge handler" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try Runtime(FakeApp).pushDiffBlock(&app, (&app).agent(), .{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    });

    const Capture = struct {
        diff_count: usize = 0,
        preview_buf: std.ArrayList(u8) = .empty,
        payload: ?diff_mod.DiffEntryPayload = null,

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            if (self.payload) |payload| diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
            self.preview_buf.deinit(alloc);
        }

        fn user(_: *anyopaque, _: types.UserTurn) !void {}
        fn text(_: *anyopaque, _: []const u8) !void {}
        fn notice(_: *anyopaque, _: types.SemanticNotice) !void {}
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) !void {}
        fn outputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
        fn diff(raw: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.diff_count += 1;
            self.payload = payload;
            try self.preview_buf.appendSlice(std.testing.allocator, payload.preview);
        }
        fn history(_: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            return .{ .settled = .committed };
        }
        fn grant(_: *anyopaque, _: types.PermissionGrant) !void {}
        fn err(_: *anyopaque, _: types.SemanticNotice) !void {}
    };
    var capture = Capture{};
    defer capture.deinit(std.testing.allocator);

    try Runtime(FakeApp).tick(&app, (&app).agent(), .{
        .ctx = @ptrCast(&capture),
        .tool_lifecycle = NoopBridge.lifecyclePresenter(&app),
        .write_user_prompt = Capture.user,
        .append_text = Capture.text,
        .drain_assistant_text = NoopBridge.drain,
        .open_model_picker = NoopBridge.openModelPicker,
        .semantic_notice = Capture.notice,
        .command_output = Capture.output,
        .command_output_complete = Capture.outputComplete,
        .diff_block = Capture.diff,
        .append_history_turn = Capture.history,
        .session_grant = Capture.grant,
        .error_text = Capture.err,
    });

    try std.testing.expectEqual(@as(usize, 1), capture.diff_count);
    try std.testing.expectEqualStrings("diff preview", capture.preview_buf.items);
}

test "core.app_worker_runtime failure before diff transfer leaves batch ownership intact" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try app.agent().worker.pushEvent(c_alloc, .{ .assistant_presentation = .{
        .text = @constCast("fail"),
    } });
    try Runtime(FakeApp).pushDiffBlock(&app, (&app).agent(), .{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    });

    const Capture = struct {
        diff_count: usize = 0,

        fn text(_: *anyopaque, _: []const u8) !void {
            return error.InjectedBeforeDiffTransfer;
        }

        fn diff(raw: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.diff_count += 1;
            diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.append_text = Capture.text;
    handlers.diff_block = Capture.diff;

    try std.testing.expectError(
        error.InjectedBeforeDiffTransfer,
        Runtime(FakeApp).tick(&app, (&app).agent(), handlers),
    );
    try std.testing.expectEqual(@as(usize, 0), capture.diff_count);
}

test "core.app_worker_runtime diff receiver cleans transferred payload on error" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try Runtime(FakeApp).pushDiffBlock(&app, (&app).agent(), .{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    });
    try app.agent().worker.pushEvent(c_alloc, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "suffix",
    } });

    const Capture = struct {
        diff_count: usize = 0,
        suffix_count: usize = 0,

        fn diff(raw: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
            self.diff_count += 1;
            return error.InjectedAfterDiffTransfer;
        }

        fn err(raw: *anyopaque, _: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.suffix_count += 1;
        }
    };
    var capture = Capture{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.diff_block = Capture.diff;
    handlers.error_text = Capture.err;

    try std.testing.expectError(
        error.InjectedAfterDiffTransfer,
        Runtime(FakeApp).tick(&app, (&app).agent(), handlers),
    );
    try std.testing.expectEqual(@as(usize, 1), capture.diff_count);
    try std.testing.expectEqual(@as(usize, 0), capture.suffix_count);
}

test "core.app_worker_runtime records accepted command output once and drops rejected or cancelled suffix" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 5, .call_id = "cmd-5" };

    const Capture = struct {
        app: *FakeApp,
        fail_output: bool = false,
        chunk_count: usize = 0,
        completion_count: usize = 0,
        terminal_completion_count: usize = 0,

        fn matchesLifecycle(id: ?types.ToolLifecycleId) bool {
            const actual = id orelse return false;
            return actual.turn_id == 5 and std.mem.eql(u8, actual.call_id, "cmd-5");
        }

        fn output(raw: *anyopaque, id: ?types.ToolLifecycleId, stream: command_output_content.Stream, text: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (self.fail_output) return error.InjectedCommandOutputFailure;
            const expected_streams = [_]command_output_content.Stream{ .stdout, .stderr, .stdout, .stderr };
            const expected_chunks = [_][]const u8{ "stdout-one\n", "stderr-one\n", "stdout-two\n", "stderr-two\n" };
            try std.testing.expect(self.chunk_count < expected_chunks.len);
            try std.testing.expect(matchesLifecycle(id));
            try std.testing.expectEqual(expected_streams[self.chunk_count], stream);
            try std.testing.expectEqualStrings(expected_chunks[self.chunk_count], text);
            self.chunk_count += 1;
        }

        fn outputComplete(raw: *anyopaque, id: ?types.ToolLifecycleId) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(matchesLifecycle(id));
            if (self.completion_count == 1) {
                const record = self.app.shell.toolActivityRecord(id.?) orelse return error.TestExpectedEqual;
                try std.testing.expectEqual(activity_runtime.ToolLifecyclePhase.terminal, record.phase);
                try std.testing.expectEqual(types.ToolActivityKind.command, record.activity_kind);
                self.terminal_completion_count += 1;
            }
            self.completion_count += 1;
        }
    };
    var capture = Capture{ .app = &app };

    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.command_output = Capture.output;
    handlers.command_output_complete = Capture.outputComplete;

    capture.fail_output = true;
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stdout, "rejected\n");
    try std.testing.expectError(
        error.InjectedCommandOutputFailure,
        Runtime(FakeApp).tick(&app, (&app).agent(), handlers),
    );
    try std.testing.expect(app.agent().session_persistence.pending_cancelled_command == null);

    capture.fail_output = false;
    try queueToolStart(&app, lifecycle_id.turn_id, lifecycle_id.call_id, "run_command");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stdout, "stdout-one\n");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stderr, "stderr-one\n");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stdout, "stdout-two\n");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stderr, "stderr-two\n");
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), lifecycle_id);
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 4), capture.chunk_count);
    try std.testing.expectEqual(@as(usize, 1), capture.completion_count);
    try std.testing.expect(app.agent().session_persistence.pending_cancelled_command == null);

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stdout, "late-stdout\n");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stderr, "late-stderr\n");
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), lifecycle_id);
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), null);
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), .{ .turn_id = 5, .call_id = "other" });
    try queueToolTerminal(&app, lifecycle_id.turn_id, lifecycle_id.call_id, .cancelled, "Cancelled run_command");
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), lifecycle_id);
    try queueTurnFinished(&app, lifecycle_id.turn_id, .interrupted);
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 4), capture.chunk_count);
    try std.testing.expectEqual(@as(usize, 2), capture.completion_count);
    try std.testing.expectEqual(@as(usize, 1), capture.terminal_completion_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.toolActivityRecordCount());
}

test "core.app_worker_runtime finalizes open command output at the turn boundary" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 6,
        .call_id = "boundary-command",
    };
    var metrics: types.Metrics = .{};
    const styles: transcript_runtime.Styles = .{
        .system_notice_label_style = "",
        .system_notice_text_style = "",
        .reset_style = "",
        .dim_style = "",
        .red_style = "",
    };
    try app.shell.lifecycle.writeCommandOutputChunkForLifecycle(
        app.alloc,
        &metrics,
        styles,
        lifecycle_id,
        .stdout,
        "retained output\n",
        true,
    );

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = .{ .compacted_summary = .{
            .summary = @constCast("finished"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    } });

    const Capture = struct {
        app: *FakeApp,
        metrics: types.Metrics = .{},
        completions: usize = 0,

        fn outputComplete(
            raw: *anyopaque,
            id: ?types.ToolLifecycleId,
        ) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.completions += 1;
            try self.app.shell.lifecycle.flushCommandOutputSummaryForLifecycle(
                self.app.alloc,
                &self.metrics,
                .{
                    .system_notice_label_style = "",
                    .system_notice_text_style = "",
                    .reset_style = "",
                    .dim_style = "",
                    .red_style = "",
                },
                id,
                true,
            );
        }
    };
    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.command_output_complete = Capture.outputComplete;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 1), capture.completions);
    try std.testing.expect(app.shell.lifecycle.notebook.command_output_display.open_command_block == null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.command_output_blocks.items.len);
    try std.testing.expect(app.shell.lifecycle.notebook.command_output_blocks.items[0].entry_id != null);
}

test "core.app_worker_runtime idle sync preserves command output pending its turn boundary" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 6,
        .call_id = "pending-boundary-command",
    };
    var metrics: types.Metrics = .{};
    try app.shell.lifecycle.writeCommandOutputChunkForLifecycle(
        app.alloc,
        &metrics,
        .{
            .system_notice_label_style = "",
            .system_notice_text_style = "",
            .reset_style = "",
            .dim_style = "",
            .red_style = "",
        },
        lifecycle_id,
        .stdout,
        "retained output\n",
        true,
    );
    app.agent().stream.active = true;
    app.agent().worker.processing = false;

    Runtime(FakeApp).syncState(&app, (&app).agent(), NoopBridge.lifecyclePresenter(&app));

    try std.testing.expect(!app.agent().stream.active);
    try std.testing.expect(app.shell.lifecycle.notebook.command_output_display.open_command_block != null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.lifecycle.notebook.command_output_blocks.items.len);
}

test "core.app_worker_runtime blocks frame attempts until worker event batch settles" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 9, .call_id = "cmd-9" };
    try queueToolStart(&app, lifecycle_id.turn_id, lifecycle_id.call_id, "run_command");
    try Runtime(FakeApp).pushCommandOutput(&app, (&app).agent(), lifecycle_id, .stdout, "one\n");
    try Runtime(FakeApp).pushCommandOutputComplete(&app, (&app).agent(), lifecycle_id);
    try queueToolTerminal(&app, lifecycle_id.turn_id, lifecycle_id.call_id, .failed, "failed");
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .error_text = &.{
        .topic = "system",
        .tone = .@"error",
        .body = "request failed",
    } });

    const Capture = struct {
        app: *FakeApp,
        reentrant_checks: usize = 0,
        blocked_checks: usize = 0,
        admitted_frames: usize = 0,

        fn checkFrameAdmission(self: *@This()) !void {
            self.reentrant_checks += 1;
            if (self.app.shell.render_requests.blocksFrameCommit()) {
                self.blocked_checks += 1;
            }
            if (try self.app.shell.render_requests.beginAttempt()) |value| {
                var attempt = value;
                defer attempt.deinit();
                self.admitted_frames += 1;
                attempt.restore();
            }
        }

        fn output(raw: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.app.shell.render_requests.request(.transcript);
            try self.checkFrameAdmission();
        }

        fn outputComplete(raw: *anyopaque, _: ?types.ToolLifecycleId) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.app.shell.render_requests.request(.transcript);
            try self.checkFrameAdmission();
        }

        fn err(raw: *anyopaque, _: types.SemanticNotice) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.app.shell.render_requests.request(.transcript);
            try self.checkFrameAdmission();
        }
    };

    var capture = Capture{ .app = &app };
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = @ptrCast(&capture);
    handlers.command_output = Capture.output;
    handlers.command_output_complete = Capture.outputComplete;
    handlers.error_text = Capture.err;

    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);

    try std.testing.expectEqual(@as(usize, 3), capture.reentrant_checks);
    try std.testing.expectEqual(capture.reentrant_checks, capture.blocked_checks);
    try std.testing.expectEqual(@as(usize, 0), capture.admitted_frames);
    try std.testing.expect(!app.shell.render_requests.blocksFrameCommit());

    var settled_attempt = (try app.shell.render_requests.beginAttempt()) orelse
        return error.MissingSettledFrameSnapshot;
    defer settled_attempt.deinit();
    try std.testing.expect(settled_attempt.snapshot.reasons.contains(.transcript));
    try std.testing.expect(settled_attempt.snapshot.reasons.contains(.footer));
    try std.testing.expect(settled_attempt.snapshot.reasons.contains(.animation));
    try std.testing.expectEqual(@as(usize, 3), settled_attempt.snapshot.reasons.count());
    settled_attempt.restore();
}

test "core.app_worker_runtime cancelled drain preserves notification events" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    try std.testing.expectEqual(
        CancelledEventAdmission.admit,
        Runtime(FakeApp).cancelledEventAdmission(
            NoopBridge.lifecyclePresenter(&app),
            .{ .notification = .{ .kind = .turn_end } },
            &.{},
        ),
    );
    try std.testing.expectEqual(
        CancelledEventAdmission.admit,
        Runtime(FakeApp).cancelledEventAdmission(
            NoopBridge.lifecyclePresenter(&app),
            .{ .prompt_given_back = &.{ .text = @constCast("  rejected prompt  ") } },
            &.{},
        ),
    );
    // A copy whose turn keeps the prompt: the one Esc gives comes in, and
    // one a failure gave before the person stopped the turn does not.
    try std.testing.expectEqual(
        CancelledEventAdmission.admit,
        Runtime(FakeApp).cancelledEventAdmission(
            NoopBridge.lifecyclePresenter(&app),
            .{ .prompt_given_back = &.{ .text = @constCast("look at [Image #1]"), .copy = .after_cancel } },
            &.{},
        ),
    );
    try std.testing.expectEqual(
        CancelledEventAdmission.drop,
        Runtime(FakeApp).cancelledEventAdmission(
            NoopBridge.lifecyclePresenter(&app),
            .{ .prompt_given_back = &.{ .text = @constCast("look at [Image #1]"), .copy = .after_failure } },
            &.{},
        ),
    );
}

test "core.app_worker_runtime a copy of a prompt goes only to an empty composer and never follows a draft" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "", "my draft" }) |draft| {
        var app = FakeApp.init(alloc);
        defer app.deinit();
        try app.input_runtime.textReplacementState().replace(alloc, draft);
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
            .text = @constCast("look at [Image #1]"),
            .copy = .after_cancel,
        } });

        try tickNoop(&app);

        const expected = if (draft.len == 0) "look at [Image #1]" else draft;
        try std.testing.expectEqualStrings(expected, app.input_runtime.edit_state.input.items);
    }
}

test "core.app_worker_runtime a prompt given back by a session the agent no longer shows stays in that session's log" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("from the other chat"),
        .input_id = 7,
        .session_id = @constCast("left-session"),
    } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

test "core.app_worker_runtime a cancelled drain puts every given-back prompt in the composer, after what it holds, as typed" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("  keep outer spaces\n") } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("  keep outer spaces\n", app.input_runtime.edit_state.input.items);

    // An occupied composer is never overwritten, and the prompt is never dropped.
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("second") } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("  keep outer spaces\n\n\nsecond", app.input_runtime.edit_state.input.items);
}

test "core.app_worker_runtime cancelled drain skips diff block" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    try Runtime(FakeApp).pushDiffBlock(&app, (&app).agent(), .{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    });

    const Capture = struct {
        diff_count: usize = 0,

        fn user(_: *anyopaque, _: types.UserTurn) !void {}
        fn text(_: *anyopaque, _: []const u8) !void {}
        fn notice(_: *anyopaque, _: types.SemanticNotice) !void {}
        fn output(_: *anyopaque, _: ?types.ToolLifecycleId, _: command_output_content.Stream, _: []const u8) !void {}
        fn outputComplete(_: *anyopaque, _: ?types.ToolLifecycleId) !void {}
        fn diff(raw: *anyopaque, payload: @import("../output/diff.zig").DiffEntryPayload) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            defer @import("../output/diff.zig").freeDiffEntryPayload(std.heap.c_allocator, payload);
            self.diff_count += 1;
        }
        fn history(_: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            return .{ .settled = .committed };
        }
        fn grant(_: *anyopaque, _: types.PermissionGrant) !void {}
        fn err(_: *anyopaque, _: types.SemanticNotice) !void {}
    };
    var capture = Capture{};

    try Runtime(FakeApp).tick(&app, (&app).agent(), .{
        .ctx = @ptrCast(&capture),
        .tool_lifecycle = NoopBridge.lifecyclePresenter(&app),
        .write_user_prompt = Capture.user,
        .append_text = Capture.text,
        .drain_assistant_text = NoopBridge.drain,
        .open_model_picker = NoopBridge.openModelPicker,
        .semantic_notice = Capture.notice,
        .command_output = Capture.output,
        .command_output_complete = Capture.outputComplete,
        .diff_block = Capture.diff,
        .append_history_turn = Capture.history,
        .session_grant = Capture.grant,
        .error_text = Capture.err,
    });

    try std.testing.expectEqual(@as(usize, 0), capture.diff_count);
}

test "worker finish delivery separates unaccepted work from committed presentation failure" {
    for ([_]bool{ false, true }) |committed| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        app.agent().worker.processing = true;
        const Capture = struct {
            app: *FakeApp,
            committed: bool,
            fn history(raw: *anyopaque, finished: types.FinishedPrompt) !HistoryDelivery {
                const self: *@This() = @ptrCast(@alignCast(raw));
                if (!self.committed) return error.InjectedDeliveryFailure;
                try self.app.appendFinishedPrompt(finished);
                return .{ .settled = .{ .presentation_failed = error.InjectedDeliveryFailure } };
            }
        };
        var capture = Capture{ .app = &app, .committed = committed };
        var handlers = NoopBridge.handlers(&app);
        handlers.ctx = &capture;
        handlers.append_history_turn = Capture.history;
        for ([_][]const u8{ "first answer", "second answer" }) |answer| {
            try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .assistant = .{
                .user = .{ .text = @constCast("request") },
                .assistant = @constCast(answer),
            } } } });
        }
        try std.testing.expectError(error.InjectedDeliveryFailure, Runtime(FakeApp).tick(&app, (&app).agent(), handlers));
        try std.testing.expectEqual(@as(usize, 2), app.persisted_finishes.items.len);
        try std.testing.expectEqualStrings("first answer", app.persisted_finishes.items[0].turn.assistant.assistant);
        try std.testing.expectEqualStrings("second answer", app.persisted_finishes.items[1].turn.assistant.assistant);
        try std.testing.expectEqual(@as(?anyerror, null), app.agent().session_persistence.shutdown_failure);
    }
}

test "one drain that takes a finished turn and the next turn's compaction commits the turn before it saves the compaction" {
    // `tests/tla/subagent/MainMail.tla` CommitBeforeCompaction: saved first,
    // the compaction's line would come before the finished turn's late end
    // (`tests/tla/session/HistoryReadBack.tla` readback-late-compact-first).
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    const Capture = struct {
        order: [4]u8 = undefined,
        len: usize = 0,

        fn note(self: *@This(), kind: u8) void {
            self.order[self.len] = kind;
            self.len += 1;
        }

        fn history(raw: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.note('f');
            return .{ .settled = .committed };
        }

        fn compaction(raw: *anyopaque, _: worker_runtime.ContextCompaction) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.note('c');
        }
    };
    var capture: Capture = .{};
    var handlers = NoopBridge.handlers(&app);
    handlers.ctx = &capture;
    handlers.append_history_turn = Capture.history;
    handlers.context_compaction = Capture.compaction;
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .assistant = .{
        .user = .{ .text = @constCast("first") },
        .assistant = @constCast("answer"),
    } } } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .context_compaction = &.{
        .turn_id = 2,
        .summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 },
        .active_prefix = null,
        .retained_from = null,
        .max_history_turns = 8,
    } });
    try Runtime(FakeApp).tick(&app, (&app).agent(), handlers);
    try std.testing.expectEqualStrings("fc", capture.order[0..capture.len]);
}

test "unaccepted worker finish records save failure, keeps deferred presentation intact, and stops the detached suffix" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.processing = true;
    app.finish_persistence_error = error.InputOutput;
    app.pacer.deferred_presentation = .{ .is_assistant = true, .terminal_outcome = .completed };
    const Capture = struct {
        fn history(_: *anyopaque, _: types.FinishedPrompt) !HistoryDelivery {
            return error.InjectedDeliveryFailure;
        }
    };
    var handlers = NoopBridge.handlers(&app);
    handlers.append_history_turn = Capture.history;
    for ([_][]const u8{ "earlier answer", "answer" }) |answer| {
        try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = .{ .assistant = .{
            .user = .{ .text = @constCast("request") },
            .assistant = @constCast(answer),
        } } } });
    }
    try std.testing.expectError(error.InjectedDeliveryFailure, Runtime(FakeApp).tick(&app, (&app).agent(), handlers));
    try std.testing.expectEqual(@as(?anyerror, error.InputOutput), app.agent().session_persistence.shutdown_failure);
    try std.testing.expectEqual(@as(usize, 0), app.persisted_finishes.items.len);
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.committed_finishes);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.dropped_finishes);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.pending().len);
}

test "a segment scan carried by any give-back decides like one full scan" {
    const interrupted_5: types.ToolLifecycleEvent = .{ .turn_finished = .{ .turn_id = 5, .outcome = .interrupted } };
    const completed_6: types.ToolLifecycleEvent = .{ .turn_finished = .{ .turn_id = 6, .outcome = .completed } };
    const finished = struct {
        fn phase(turn_id: u64) WorkerEvent {
            return .{ .turn_phase_update = .{ .turn_id = turn_id, .step_id = 1, .phase = .generating } };
        }
    };
    var prompt_text = "p".*;
    const alphabet = [_]WorkerEvent{
        .clear_route_recovery_status,
        .{ .begin_prompt = &.{ .text = &prompt_text } },
        .{ .begin_presented_prompt = 5 },
        .{ .begin_resumed_prompt = .{ .turn_id = 6, .author = .user } },
        finished.phase(5),
        finished.phase(6),
        .{ .tool_lifecycle = &interrupted_5 },
        .{ .tool_lifecycle = &completed_6 },
    };
    const max_len = 6;
    var events: [max_len]WorkerEvent = undefined;
    var checked: usize = 0;
    for (1..max_len + 1) |len| {
        var digits: [max_len]usize = @splat(0);
        while (true) {
            for (0..len) |i| events[i] = alphabet[digits[i]];
            const sequence = events[0..len];
            const whole = SegmentScan.fresh(0).advance(sequence);
            const segment_end = for (sequence, 0..) |event, i| {
                if (i > 0 and startsSegment(event)) break i;
            } else len;
            // A drain took the first `taken` events, scanned them, and gave
            // back from `head` on; the worker pushed the rest after the take.
            for (1..len + 1) |taken| {
                for (0..taken) |head| for ([_]bool{ true, false }) |budget_stop| {
                    // A time budget stops inside the segment the take began,
                    // at its first event too when the pass does not guarantee
                    // one; a blocked event's scan began at that event.
                    if (budget_stop and head >= segment_end) continue;
                    const scanned = if (budget_stop) SegmentScan.fresh(0) else SegmentScan.fresh(head);
                    const progress = scanned.advance(sequence[0..taken]).progressFrom(head, budget_stop, startsSegment(sequence[head])) orelse {
                        // A budget stop always carries its scan, so the next
                        // drain does not read the segment again.
                        try std.testing.expect(!budget_stop);
                        continue;
                    };
                    const resumed = SegmentScan.carried(progress, 0).advance(sequence[head..]);
                    const expected = if (budget_stop) whole else SegmentScan.fresh(0).advance(sequence[head..]);
                    try std.testing.expectEqual(expected.complete, resumed.complete);
                    for ([_]?u64{ null, 5, 6 }) |cancelled| {
                        try std.testing.expectEqual(segmentInterrupted(expected.state, cancelled), segmentInterrupted(resumed.state, cancelled));
                        checked += 1;
                    }
                };
            }
            var carry: usize = 0;
            while (carry < len) : (carry += 1) {
                digits[carry] += 1;
                if (digits[carry] < alphabet.len) break;
                digits[carry] = 0;
            }
            if (carry == len) break;
        }
    }
    try std.testing.expect(checked > 100_000);
}

const BudgetCapture = struct {
    texts: std.ArrayList([]const u8) = .empty,
    prompts: usize = 0,

    fn deinit(self: *BudgetCapture) void {
        for (self.texts.items) |shown| std.testing.allocator.free(shown);
        self.texts.deinit(std.testing.allocator);
    }

    fn text(raw: *anyopaque, value: []const u8) !void {
        const self: *BudgetCapture = @ptrCast(@alignCast(raw));
        try self.texts.append(std.testing.allocator, try std.testing.allocator.dupe(u8, value));
    }

    fn prompt(raw: *anyopaque, _: types.UserTurn) !void {
        const self: *BudgetCapture = @ptrCast(@alignCast(raw));
        self.prompts += 1;
    }

    fn handlers(self: *BudgetCapture, app: *FakeApp) WorkerEventHandlers {
        var value = NoopBridge.handlers(app);
        value.ctx = @ptrCast(self);
        value.append_text = text;
        value.write_user_prompt = prompt;
        return value;
    }

    fn joined(self: *const BudgetCapture) ![]u8 {
        return std.mem.join(std.testing.allocator, ",", self.texts.items);
    }
};

const BudgetEvent = union(enum) {
    phase: u64,
    text: []const u8,
    prompt: []const u8,
    finished: struct { turn_id: u64, outcome: types.TurnPresentationOutcome },
};

fn queueBudgetEvents(app: *FakeApp, events: []const BudgetEvent) !void {
    for (events) |event| switch (event) {
        .phase => |turn_id| try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .turn_phase_update = .{
            .turn_id = turn_id,
            .step_id = 1,
            .phase = .generating,
        } }),
        .text => |value| try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{
            .text = @constCast(value),
        } }),
        .prompt => |value| try app.main_agent.worker.pushEvent(std.heap.c_allocator, .{ .begin_prompt = &.{ .text = @constCast(value) } }),
        .finished => |finished| try queueTurnFinished(app, finished.turn_id, finished.outcome),
    };
}

/// Drains `events` once unbounded and once one event per tick (budget 0),
/// returning both texts shown so a test can compare them.
fn expectBudgetMatchesUnbounded(
    events: []const BudgetEvent,
    cancelled_active_turn: ?u64,
    expected_texts: []const u8,
) !void {
    var results: [2][]u8 = undefined;
    var filled: usize = 0;
    defer for (results[0..filled]) |value| std.testing.allocator.free(value);
    for ([_]bool{ false, true }) |bounded| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        if (cancelled_active_turn) |turn_id| {
            app.main_agent.worker.active_turn_id = turn_id;
            app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
        }
        var capture = BudgetCapture{};
        defer capture.deinit();
        try queueBudgetEvents(&app, events);
        if (bounded) {
            var ticks: usize = 0;
            while (app.main_agent.worker.events.pending().len > 0) : (ticks += 1) {
                try std.testing.expect(ticks < events.len * 2 + 2);
                try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
            }
        } else {
            try Runtime(FakeApp).tick(&app, (&app).agent(), capture.handlers(&app));
        }
        results[filled] = try capture.joined();
        filled += 1;
    }
    try std.testing.expectEqualStrings(expected_texts, results[0]);
    try std.testing.expectEqualStrings(results[0], results[1]);
}

test "a time-bounded drain applies one event per tick at budget 0 in order" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" } });

    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try std.testing.expectEqual(@as(usize, 1), capture.texts.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.worker.events.pending().len);
    try std.testing.expect(app.main_agent.worker.takeDrainContinuationDue());
    try std.testing.expect(!app.main_agent.worker.takeDrainContinuationDue());

    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.events.pending().len);
    try std.testing.expect(app.main_agent.worker.takeDrainContinuationDue());
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try std.testing.expect(!app.main_agent.worker.takeDrainContinuationDue());
    const shown = try capture.joined();
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings("a,b,c", shown);
}

test "a time-bounded drain scans each event of a long turn a fixed number of times" {
    const turn_events = 2_000;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{.{ .phase = 5 }});
    for (1..turn_events) |_| try queueBudgetEvents(&app, &.{.{ .text = "a" }});

    segment_scan_steps_for_test = 0;
    while (app.main_agent.worker.events.pending().len > 0) {
        try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    }
    try std.testing.expectEqual(@as(usize, turn_events - 1), capture.texts.items.len);
    try std.testing.expect(segment_scan_steps_for_test < 3 * turn_events);
}

test "a time-bounded drain with a large budget applies the whole batch" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" } });
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), std.time.ns_per_s * 60);
    try std.testing.expectEqual(@as(usize, 3), capture.texts.items.len);
    try std.testing.expect(!app.main_agent.worker.takeDrainContinuationDue());
}

test "a drain leaves an event whose cost estimate the budget left cannot cover for the next pass" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .text = "a" }, .{ .text = "b" }, .{ .text = "c" } });
    const kind = std.meta.activeTag(app.main_agent.worker.events.pending()[0]);
    const budget_ns: i128 = std.time.ns_per_s * 60;
    // After the first event's cheap cost takes an eighth off, the estimate
    // still passes the whole budget.
    app.drain_costs.observe(kind, 10 * budget_ns);

    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), budget_ns);
    try std.testing.expectEqual(@as(usize, 1), capture.texts.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.worker.events.pending().len);
    try std.testing.expect(app.main_agent.worker.takeDrainContinuationDue());

    // The first event of a pass always runs, so the queue still empties.
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), budget_ns);
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), budget_ns);
    const shown = try capture.joined();
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings("a,b,c", shown);
}

test "an agent the pass does not guarantee starts no event that its share cannot cover" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .text = "a" }, .{ .text = "b" } });
    const kind = std.meta.activeTag(app.main_agent.worker.events.pending()[0]);
    const budget_ns: i128 = std.time.ns_per_s * 60;
    app.drain_costs.observe(kind, 10 * budget_ns);

    try Runtime(FakeApp).tickWithinAllowance(&app, (&app).agent(), capture.handlers(&app), .{ .fitting_ns = budget_ns });
    try std.testing.expectEqual(@as(usize, 0), capture.texts.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.main_agent.worker.events.pending().len);
    try std.testing.expect(app.main_agent.worker.takeDrainContinuationDue());

    // A guaranteed allowance still applies the first event.
    try Runtime(FakeApp).tickWithinAllowance(&app, (&app).agent(), capture.handlers(&app), .{ .budget_ns = budget_ns });
    try std.testing.expectEqual(@as(usize, 1), capture.texts.items.len);
}

test "a drain that leaves a prompt at the head for its cost does not scan the prompt's turn again" {
    const turn_events = 2_000;
    const passes = 50;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{.{ .prompt = "next" }});
    for (1..turn_events) |_| try queueBudgetEvents(&app, &.{.{ .text = "a" }});
    const budget_ns: i128 = std.time.ns_per_s * 60;
    app.drain_costs.observe(.begin_prompt, 10 * budget_ns);

    segment_scan_steps_for_test = 0;
    for (0..passes) |_| {
        try Runtime(FakeApp).tickWithinAllowance(&app, (&app).agent(), capture.handlers(&app), .{ .fitting_ns = budget_ns });
    }
    try std.testing.expectEqual(@as(usize, 0), capture.prompts);
    try std.testing.expectEqual(@as(usize, turn_events), app.main_agent.worker.events.pending().len);
    try std.testing.expect(segment_scan_steps_for_test < 2 * turn_events);
}

test "a drain that a pass does not guarantee still applies a cancelled take whole" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.main_agent.worker.active_turn_id = 6;
    app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .phase = 5 }, .{ .text = "a" }, .{ .text = "b" } });
    const budget_ns: i128 = std.time.ns_per_s * 60;
    app.drain_costs.observe(.turn_phase_update, 10 * budget_ns);
    app.drain_costs.observe(.assistant_presentation, 10 * budget_ns);

    // A take's cancellation snapshot stays with all the events taken under it.
    try Runtime(FakeApp).tickWithinAllowance(&app, (&app).agent(), capture.handlers(&app), .{ .fitting_ns = budget_ns });
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.events.pending().len);
    try std.testing.expect(!app.main_agent.worker.takeDrainContinuationDue());
    const shown = try capture.joined();
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings("a,b", shown);
}

test "an event a drain gives back or drops does not lower its kind's cost estimate" {
    const estimate_ns: i128 = 32 * std.time.ns_per_ms;
    const budget_ns: i128 = std.time.ns_per_s * 60;

    var blocked_app = FakeApp.init(std.testing.allocator);
    defer blocked_app.deinit();
    try queueToolStart(&blocked_app, 1, "call-1", "read_file");
    var handlers = NoopBridge.handlers(&blocked_app);
    handlers.drain_assistant_text = struct {
        fn drain(_: *anyopaque) !AssistantTextDrainResult {
            return .blocked;
        }
    }.drain;
    blocked_app.drain_costs.observe(.tool_lifecycle, estimate_ns);
    for (0..3) |_| try Runtime(FakeApp).tickWithinBudget(&blocked_app, (&blocked_app).agent(), handlers, budget_ns);
    try std.testing.expectEqual(@as(usize, 1), blocked_app.main_agent.worker.events.pending().len);
    try std.testing.expectEqual(estimate_ns, blocked_app.drain_costs.estimate(.tool_lifecycle));

    var cancelled_app = FakeApp.init(std.testing.allocator);
    defer cancelled_app.deinit();
    cancelled_app.main_agent.worker.active_turn_id = 6;
    cancelled_app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&cancelled_app, &.{ .{ .phase = 6 }, .{ .text = "c" } });
    cancelled_app.drain_costs.observe(.assistant_presentation, estimate_ns);
    try Runtime(FakeApp).tickWithinBudget(&cancelled_app, (&cancelled_app).agent(), capture.handlers(&cancelled_app), budget_ns);
    try std.testing.expectEqual(@as(usize, 0), capture.texts.items.len);
    try std.testing.expectEqual(estimate_ns, cancelled_app.drain_costs.estimate(.assistant_presentation));
}

test "a time-bounded split keeps an earlier turn's tail when a later turn is cancelled" {
    const two_turns = [_]BudgetEvent{
        .{ .phase = 5 },
        .{ .text = "a" },
        .{ .text = "b" },
        .{ .prompt = "next" },
        .{ .phase = 6 },
        .{ .text = "c" },
    };
    try expectBudgetMatchesUnbounded(&two_turns, null, "a,b,c");
    // The cancel is in the first take, so that batch is never split.
    try expectBudgetMatchesUnbounded(&two_turns, 6, "a,b");
}

test "a time-bounded split resumes the earlier turn's scan after a cancel between slices" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{
        .{ .phase = 5 },
        .{ .text = "a" },
        .{ .text = "b" },
        .{ .prompt = "next" },
        .{ .phase = 6 },
        .{ .text = "c" },
    });
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    // Turn 6 is cancelled after the first slice: turn 5's tail still shows,
    // and turn 6's text is dropped as if it had arrived after the cancel.
    app.main_agent.worker.active_turn_id = 6;
    app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
    while (app.main_agent.worker.events.pending().len > 0) {
        try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    }
    const shown = try capture.joined();
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings("a,b", shown);
}

test "a time-bounded split keeps a settled interrupted finish for the rest of its segment" {
    try expectBudgetMatchesUnbounded(&.{
        .{ .phase = 5 },
        .{ .finished = .{ .turn_id = 5, .outcome = .interrupted } },
        .{ .text = "late" },
        .{ .prompt = "next" },
        .{ .text = "shown" },
    }, null, "shown");
}

test "a time-bounded split right before a prompt starts that segment's scan fresh" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{
        .{ .phase = 5 },
        .{ .text = "a" },
        .{ .prompt = "next" },
        .{ .text = "b" },
    });
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try std.testing.expect(app.main_agent.worker.events.pending()[0] == .begin_prompt);
    try std.testing.expectEqual(@as(?HeadSegmentProgress, null), app.main_agent.worker.head_segment);
    // A cancel now applies to the new prompt's segment, which names no turn.
    app.main_agent.worker.active_turn_id = 6;
    app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
    while (app.main_agent.worker.events.pending().len > 0) {
        try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    }
    const shown = try capture.joined();
    defer std.testing.allocator.free(shown);
    try std.testing.expectEqualStrings("a", shown);
    try std.testing.expectEqual(@as(usize, 1), capture.prompts);
}

test "a time-bounded drain applies a cancelled take whole" {
    // This take's cancel snapshot is the only one that drops turn 5, so its
    // events must not be put back for a later take that no longer cancels.
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.main_agent.worker.active_turn_id = 5;
    app.main_agent.worker.worker_cancel_requested.store(true, .seq_cst);
    app.main_agent.worker.reset_cancel_after_take_events = true;
    var capture = BudgetCapture{};
    defer capture.deinit();
    try queueBudgetEvents(&app, &.{ .{ .phase = 5 }, .{ .text = "a" }, .{ .text = "b" } });
    try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.events.pending().len);
    try std.testing.expectEqual(@as(usize, 0), capture.texts.items.len);
    try std.testing.expect(!app.main_agent.worker.takeDrainContinuationDue());
}

test "a cancelled turn split by the time budget still ends on the screen when its end comes after the take" {
    // The turn's end is pushed after the first take, so each later drain
    // finds that its segment ended interrupted only by reading on from the
    // scan it carried, over many give-backs.
    for ([_]bool{ false, true }) |bounded| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        var capture = BudgetCapture{};
        defer capture.deinit();
        try queueBudgetEvents(&app, &.{ .{ .phase = 5 }, .{ .text = "a" } });
        for (0..40) |_| try queueBudgetEvents(&app, &.{.{ .text = "dropped" }});
        try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
        try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
        try queueBudgetEvents(&app, &.{
            .{ .text = "late" },
            .{ .finished = .{ .turn_id = 5, .outcome = .interrupted } },
            .{ .text = "after the end" },
        });

        var ticks: usize = 0;
        while (app.main_agent.worker.events.pending().len > 0) : (ticks += 1) {
            if (bounded) {
                try Runtime(FakeApp).tickWithinBudget(&app, (&app).agent(), capture.handlers(&app), 0);
            } else {
                try Runtime(FakeApp).tick(&app, (&app).agent(), capture.handlers(&app));
            }
        }
        if (bounded) try std.testing.expect(ticks > 40);
        const shown = try capture.joined();
        defer std.testing.allocator.free(shown);
        try std.testing.expectEqualStrings("a", shown);
        try std.testing.expectEqual(@as(u64, 5), app.shell.finalizedToolTurnWatermark());
    }
}

const GateApp = struct {
    alloc: std.mem.Allocator,
    pacer: assistant_pacer.AssistantPacer = .{},
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        session: @import("../session/session.zig").SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
    } = .{},

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    fn pushFinish(self: *GateApp, answer: []const u8) !void {
        const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast(answer) } };
        try self.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn } });
    }

    /// What the loop does with the events it took: applies them, here by dropping them.
    fn takeAndDrop(self: *GateApp) void {
        var events = self.agent().worker.takeEvents();
        for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
    }
};

/// An app whose transcript counts the "Cancelled" lines a cancel's notice
/// writes (`finishCancelNotice`).
const NoticeApp = struct {
    alloc: std.mem.Allocator,
    metrics: u8 = 0,
    main_agent: struct {
        worker: worker_runtime.WorkerRuntime = .{},
        cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
        closing_cancel_notices: agents.ClosingCancelNotices = .{},
    } = .{},
    shell: struct {
        cancelled_lines: usize = 0,
        below_lines: usize = 0,
        /// The "Cancelled" writes in order: 'o' for a turn's own line, 'b'
        /// for a line below.
        order: [8]u8 = undefined,
        order_len: usize = 0,
        render_requests: struct {
            fn request(_: *@This(), _: anytype) void {}
        } = .{},

        pub fn finishTurnCancelling(self: *@This(), _: std.mem.Allocator, _: anytype, _: u32, _: anytype) !void {
            self.cancelled_lines += 1;
            self.note('o');
        }

        pub fn writeCancelledBelow(self: *@This(), _: std.mem.Allocator, _: anytype) !void {
            self.cancelled_lines += 1;
            self.below_lines += 1;
            self.note('b');
        }

        fn note(self: *@This(), kind: u8) void {
            if (self.order_len == self.order.len) return;
            self.order[self.order_len] = kind;
            self.order_len += 1;
        }
    } = .{},

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    /// The worker ends turn `turn_id`, which the person cancelled, and
    /// pushes its finish, which the loop takes and acknowledges.
    fn endCancelledTurn(self: *NoticeApp, turn_id: u64) !void {
        const worker = &self.main_agent.worker;
        const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
        try worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn, .turn_id = turn_id } });
        worker.finishProcessing();
        try Runtime(NoticeApp).finishCancelNotice(self, self.agent());
        // `tests/tla/recovery/Resume.tla` ShownCancelKept: a kill now lets
        // the next launch continue the turn, so it still says "Cancelling…".
        try std.testing.expect(self.main_agent.cancel_notice != null);
        var events = worker.takeEvents();
        for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
        worker.acknowledgeFinishCommitted();
    }
};

test "a cancel whose mark is not synced says Cancelled once the loop saved its turn's end (D108)" {
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.cancel_notice = testNotice(41, .line);

    try app.endCancelledTurn(41);
    // The commit saved the turn's end.
    Runtime(NoticeApp).noteTurnEnd(agent, 41, true);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
}

test "a later turn's synced mark never says Cancelled for an earlier cancel whose end failed to save (D108)" {
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.cancel_notice = testNotice(41, .line);
    // `tests/tla/subagent/TurnStop.tla` ShownCancelKept: turn 41's end failed
    // to save, and its mark never synced.
    try app.endCancelledTurn(41);
    // Turn 42 begins, and its own cancel's mark syncs, as a parent's stop
    // of the next work does, before the loop looks at turn 41's notice.
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    _ = agent.worker.stopTurn(42, .kept_in_log);
    noteMarkSyncedForTest(agent, 42);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);
    agent.worker.finishProcessing();
}

test "an earlier turn's cancel whose log turn a later turn's write closed says Cancelled below, once (D108)" {
    // `tests/tla/turn_cancel/TurnCancel.tla` ShownCancelKept, and Q2 in
    // `tests/tla/turn_cancel/design/DESIGN.md`: no launch
    // resumes a turn whose log turn another turn's write closed.
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.cancel_notice = testNotice(41, .line);
    // Turn 41's end failed to save, and turn 42 began.
    try app.endCancelledTurn(41);
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);
    // Turn 42's first write closed turn 41's log turn, which the session
    // reports as final (`turn_marks.closed_by_another_turn_is_final`).
    agent.worker.turn_marks.noteFinal(41);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
    try std.testing.expectEqual(@as(usize, 1), app.shell.below_lines);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    agent.worker.finishProcessing();
}

test "when the current turn and an earlier waiting turn are final in one tick, the current turn's line says Cancelled first and the earlier one goes below it (D108)" {
    // Turn 42 is cancelled before its
    // first write while turn 41's notice waits below it. That write closes
    // turn 41's log turn and carries turn 42's mark, so both turns are final
    // at once. Turn 41's "Cancelled" written first would become the last
    // line, and turn 42's "Cancelling…" could no longer be replaced
    // (`tests/tla/turn_cancel/TurnCancel.tla` NoticeOffLaterRows).
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    takeCancelNotice(agent, testNotice(41, .line));
    try app.endCancelledTurn(41);
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    takeCancelNotice(agent, testNotice(42, .line));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    agent.worker.turn_marks.noteFinal(41);
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqualStrings("ob", app.shell.order[0..app.shell.order_len]);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    agent.worker.finishProcessing();
}

test "when the current turn and three earlier waiting turns are final in one tick, the current turn's line says Cancelled first and each earlier one goes below it (D108)" {
    // The same tick as the test above, with more than one earlier notice
    // waiting (`tests/tla/turn_cancel/TurnCancel.tla` NoticeOffLaterRows,
    // NoticeKept).
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    for ([_]u64{ 41, 42, 43 }) |turn| {
        try std.testing.expect(agent.worker.beginDirectProcessing(turn));
        takeCancelNotice(agent, testNotice(turn, .line));
        try app.endCancelledTurn(turn);
    }
    try std.testing.expect(agent.worker.beginDirectProcessing(44));
    takeCancelNotice(agent, testNotice(44, .line));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 3), agent.closing_cancel_notices.len);
    for ([_]u64{ 41, 42, 43, 44 }) |turn| agent.worker.turn_marks.noteFinal(turn);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqualStrings("obbb", app.shell.order[0..app.shell.order_len]);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    agent.worker.finishProcessing();
}

/// An app whose transcript is the real runtime, for what the cancel notices'
/// lines say.
const TranscriptNoticeApp = struct {
    const NoticeAgent = struct {
        worker: worker_runtime.WorkerRuntime = .{},
        cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
        closing_cancel_notices: agents.ClosingCancelNotices = .{},
    };

    alloc: std.mem.Allocator,
    metrics: types.Metrics = .{},
    main_agent: NoticeAgent = .{},
    /// Another agent the screen can show instead of main, as a subagent's.
    other_agent: NoticeAgent = .{},
    screen_owner: ?*NoticeAgent = null,
    shell: transcript_runtime.TranscriptRuntime = .{
        .layout = .{ .rows = 24, .cols = 80, .content_bottom = 20, .divider_top_row = 21, .input_row = 22, .divider_bottom_row = 23, .hint_row = 24 },
        .owned_top_row = 1,
    },

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    fn deinit(self: *TranscriptNoticeApp) void {
        self.main_agent.worker.deinit(std.heap.c_allocator);
        self.other_agent.worker.deinit(std.heap.c_allocator);
        self.shell.deinit(self.alloc);
    }

    /// Turn `turn_id` begins, and the person cancels it: "Cancelling…" on a
    /// line of its own, and its notice.
    fn cancelRunningTurn(self: *TranscriptNoticeApp, turn_id: u64) !void {
        try std.testing.expect(self.main_agent.worker.beginDirectProcessing(turn_id));
        const line = try self.shell.writeTurnCancelling(self.alloc, &self.metrics, .ask);
        try takeCancelNoticeOnScreen(self, self.agent(), .{ .turn = agents.NoticeTurn.of(turn_id).?, .shown_on = .line, .line = line });
    }

    /// The worker ends turn `turn_id`, and the loop takes and acknowledges
    /// its finish.
    fn endTurn(self: *TranscriptNoticeApp, turn_id: u64) !void {
        const worker = &self.main_agent.worker;
        const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
        try worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn, .turn_id = turn_id } });
        worker.finishProcessing();
        var events = worker.takeEvents();
        for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        events.deinit(std.heap.c_allocator);
        worker.acknowledgeFinishCommitted();
    }

    fn count(self: *TranscriptNoticeApp, text: []const u8) usize {
        return std.mem.count(u8, self.shell.notebook.transcript.items, text);
    }

    /// Whether a pinned line holds the lines after it out of scrollback.
    fn pinHoldsLines(self: *TranscriptNoticeApp) !bool {
        var source = try self.shell.prepareTranscriptSource(self.alloc, null);
        defer source.deinit(self.alloc);
        return source.finality.mutation_pin_start != null;
    }

    /// The app's write of a replaceable line, which a question's settle uses
    /// when its pinned line is gone.
    pub fn appendReplaceableTranscriptLineClassified(self: *TranscriptNoticeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        return self.shell.appendReplaceableTranscriptLineClassified(self.alloc, &self.metrics, text, class);
    }

    /// Turn 41 is cancelled and ends with its mark not synced, and turn 42
    /// begins, moves the notice below it, and ends. Returns the notice's line.
    fn waitBelowEndedTurn(self: *TranscriptNoticeApp) !u32 {
        const main = self.agent();
        try self.cancelRunningTurn(41);
        const line_id = main.cancel_notice.?.line;
        try self.endTurn(41);
        try std.testing.expect(main.worker.beginDirectProcessing(42));
        try Runtime(TranscriptNoticeApp).finishCancelNotice(self, main);
        try self.endTurn(42);
        try std.testing.expectEqual(@as(usize, 1), main.closing_cancel_notices.len);
        return line_id;
    }

    /// The line `entry_id`, or null when it is gone.
    fn entryLine(self: *TranscriptNoticeApp, entry_id: u32) ?@FieldType(transcript_runtime.TranscriptEntry, "raw_bytes") {
        for (self.shell.notebook.entries.items) |entry| {
            if (entry == .raw_bytes and entry.raw_bytes.id == entry_id) return entry.raw_bytes;
        }
        return null;
    }
};

test "an earlier cancel whose mark never syncs releases its line's pin once the later turn ends, so that turn's lines reach scrollback (D108)" {
    // Esc's "Cancelling…" line stays pinned until it settles, and a pinned
    // line holds every line after it out of scrollback. A turn whose mark
    // never syncs keeps its notice for ever (ShownCancelKept), so the pin is
    // released once the later turn ends, and the notice then says
    // "Cancelled" below (`tests/tla/turn_cancel/TurnCancel.tla`
    // NoticePinBounded, NoticeOnScreenLine).
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try app.cancelRunningTurn(41);
    try app.endTurn(41);
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    try app.shell.writeTranscript(app.alloc, &app.metrics, "LATER_OUTPUT\n", true);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expect(try app.pinHoldsLines());

    try app.endTurn(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(!try app.pinHoldsLines());
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 1), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));

    // Its turn is final after all: "Cancelled" goes below, and the released
    // line, which may be in scrollback, is not rewritten.
    agent.worker.turn_marks.noteFinal(41);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 1), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 1), app.count("Cancelled"));
    const output_at = std.mem.find(u8, app.shell.notebook.transcript.items, "LATER_OUTPUT").?;
    try std.testing.expect(output_at < std.mem.find(u8, app.shell.notebook.transcript.items, "Cancelled").?);
}

test "a cancel notice that no slot keeps releases its line's pin and keeps saying Cancelling, on a new cancel and on a later turn's begin (D108)" {
    // A pinned line holds the lines after it out of scrollback,
    // and a notice that the full list of earlier notices refuses never
    // settles, so its pin must be released, whether a new cancel or a later
    // turn's begin finds the list full (`takeCancelNoticeOnScreen`,
    // `finishCancelNotice`).
    const alloc = std.testing.allocator;
    var app: TranscriptNoticeApp = .{ .alloc = alloc };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const slots = agent.closing_cancel_notices.items.len;
    const lines = try alloc.alloc(u32, slots + 2);
    defer alloc.free(lines);
    // Each cancel moves the one before it below its turn. None is final.
    for (lines, 1..) |*line_id, turn| {
        try app.cancelRunningTurn(turn);
        line_id.* = agent.cancel_notice.?.line;
        try app.endTurn(turn);
    }
    try std.testing.expectEqual(slots, agent.closing_cancel_notices.len);
    // The last cancel found the list full: the notice before it is kept
    // nowhere, so its line keeps saying "Cancelling…" with no pin.
    const refused = app.entryLine(lines[slots]).?;
    try std.testing.expect(!refused.lifecycle_pinned);
    try std.testing.expect(std.mem.find(u8, refused.bytes, transcript_runtime.TranscriptRuntime.cancelling_label) != null);
    try std.testing.expect(app.entryLine(lines[0]).?.lifecycle_pinned);
    try std.testing.expect(app.entryLine(lines[slots + 1]).?.lifecycle_pinned);

    // A later turn begins with the list still full: the notice in the slot
    // is kept nowhere either, and its pin is released.
    try std.testing.expect(agent.worker.beginDirectProcessing(slots + 3));
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    const begun_over = app.entryLine(lines[slots + 1]).?;
    try std.testing.expect(!begun_over.lifecycle_pinned);
    try std.testing.expect(std.mem.find(u8, begun_over.bytes, transcript_runtime.TranscriptRuntime.cancelling_label) != null);
    agent.worker.finishProcessing();
}

/// Fills the list of earlier notices and the slot, with turns 1 to the
/// list's length plus one, none of them final. Returns the slot's line.
fn fillCancelNotices(app: *TranscriptNoticeApp) !u32 {
    const agent = app.agent();
    const slots = agent.closing_cancel_notices.items.len;
    for (1..slots + 2) |turn| {
        try app.cancelRunningTurn(turn);
        try app.endTurn(turn);
    }
    try std.testing.expectEqual(slots, agent.closing_cancel_notices.len);
    return agent.cancel_notice.?.line;
}

test "a cancel notice that a new cancel drops keeps the slot until its line's release succeeds (D108)" {
    // `takeCancelNoticeOnScreen` gives the slot to the new notice only after
    // it releases the dropped one's line, so a release that fails never
    // leaves that line pinned with no notice to release it.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const slot_line = try fillCancelNotices(&app);
    const slots = agent.closing_cancel_notices.items.len;
    try std.testing.expect(agent.worker.beginDirectProcessing(slots + 2));
    const line = try app.shell.writeTurnCancelling(app.alloc, &app.metrics, .ask);
    const notice: CancelNotice = .{ .turn = agents.NoticeTurn.of(slots + 2).?, .shown_on = .line, .line = line };

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, takeCancelNoticeOnScreen(&app, agent, notice));
    app.alloc = std.testing.allocator;
    try std.testing.expectEqual(slot_line, agent.cancel_notice.?.line);
    try std.testing.expect(app.entryLine(slot_line).?.lifecycle_pinned);

    try takeCancelNoticeOnScreen(&app, agent, notice);
    try std.testing.expectEqual(line, agent.cancel_notice.?.line);
    try std.testing.expect(!app.entryLine(slot_line).?.lifecycle_pinned);
    agent.worker.finishProcessing();
}

test "off the screen, a new cancel notice still takes the slot, and the earlier one's release changes no line of the screen (D108)" {
    // The slot holds one notice and goes to the person's latest cancel. No
    // caller is off the screen, since the inbox's commands run on main's
    // screen, so the earlier line keeps
    // its pin here with no notice left to release it; the release only
    // never touches another agent's transcript.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const slot_line = try fillCancelNotices(&app);
    const slots = agent.closing_cancel_notices.items.len;
    try std.testing.expect(agent.worker.beginDirectProcessing(slots + 2));
    const line = try app.shell.writeTurnCancelling(app.alloc, &app.metrics, .ask);

    app.screen_owner = &app.other_agent;
    try takeCancelNoticeOnScreen(&app, agent, .{ .turn = agents.NoticeTurn.of(slots + 2).?, .shown_on = .line, .line = line });
    try std.testing.expectEqual(line, agent.cancel_notice.?.line);
    // The release changed no line of the other agent's screen.
    try std.testing.expect(app.entryLine(slot_line).?.lifecycle_pinned);
    try std.testing.expectEqual(slots, agent.closing_cancel_notices.len);
    app.screen_owner = null;
    agent.worker.finishProcessing();
}

test "a cancel notice that a later turn's begin finds with the list full keeps the slot until its line's release succeeds (D108)" {
    // `finishCancelNotice` empties the slot only after the release.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const slot_line = try fillCancelNotices(&app);
    const slots = agent.closing_cancel_notices.items.len;
    try std.testing.expect(agent.worker.beginDirectProcessing(slots + 2));

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent));
    app.alloc = std.testing.allocator;
    try std.testing.expectEqual(slot_line, agent.cancel_notice.?.line);
    try std.testing.expect(app.entryLine(slot_line).?.lifecycle_pinned);

    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expect(!app.entryLine(slot_line).?.lifecycle_pinned);
    agent.worker.finishProcessing();
}

test "a cancel notice that a later turn's begin finds with the list full keeps the slot while another agent is on the screen, and releases its line once its own is back (D108)" {
    // `finishCancelNotice`'s release of a notice that the full list refuses
    // asks whose transcript the screen holds.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const slot_line = try fillCancelNotices(&app);
    const slots = agent.closing_cancel_notices.items.len;
    try std.testing.expect(agent.worker.beginDirectProcessing(slots + 2));

    app.screen_owner = &app.other_agent;
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice != null);
    try std.testing.expectEqual(slot_line, agent.cancel_notice.?.line);
    try std.testing.expect(app.entryLine(slot_line).?.lifecycle_pinned);
    try std.testing.expectEqual(slots, agent.closing_cancel_notices.len);

    app.screen_owner = null;
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expect(!app.entryLine(slot_line).?.lifecycle_pinned);
    agent.worker.finishProcessing();
}

test "a waiting cancel notice releases its line's pin only while its own agent is on the screen, and keeps the line until then (D108)" {
    // The release asks whose transcript the screen holds, so a subagent's
    // notice never releases a line of the agent on the screen, and the notice
    // keeps its line until the release.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const line_id = try app.waitBelowEndedTurn();
    try std.testing.expect(app.entryLine(line_id).?.lifecycle_pinned);

    app.screen_owner = &app.other_agent;
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(line_id, agent.closing_cancel_notices.slice()[0].line);

    app.screen_owner = null;
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(!app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(@as(u32, 0), agent.closing_cancel_notices.slice()[0].line);
}

test "a cancel notice whose turn is final while another agent is on the screen changes no line of that screen (D108)" {
    // The settle paths ask whose transcript the screen holds, as the release
    // does. A hidden agent's ticks run inside `visitScreen`, which puts its
    // own transcript on the screen, so here the check only keeps a settle off
    // another agent's.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    // Turn 41's notice waits below turn 42, whose own notice has the slot.
    try app.cancelRunningTurn(41);
    const waiting_line = agent.cancel_notice.?.line;
    try app.endTurn(41);
    try app.cancelRunningTurn(42);
    const slot_line = agent.cancel_notice.?.line;
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);

    app.screen_owner = &app.other_agent;
    agent.worker.turn_marks.noteFinal(41);
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(app.entryLine(waiting_line).?.lifecycle_pinned);
    try std.testing.expect(app.entryLine(slot_line).?.lifecycle_pinned);
    try std.testing.expectEqual(@as(usize, 2), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 0), app.count("Cancelled"));
    // Both notices are kept, so once this agent is on
    // the screen again, each says it.
    try std.testing.expect(agent.cancel_notice != null);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    app.screen_owner = null;
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 0), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 2), app.count("Cancelled"));
    agent.worker.finishProcessing();
}

test "a cancel notice whose settle fails keeps the notice, and the next tick says Cancelled (D108)" {
    // The notice is kept until its settle succeeds, so a failed settle never
    // leaves "Cancelling…" pinned for ever.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try app.cancelRunningTurn(41);
    const line_id = agent.cancel_notice.?.line;
    agent.worker.turn_marks.noteFinal(41);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent));
    app.alloc = std.testing.allocator;
    try std.testing.expectEqual(line_id, agent.cancel_notice.?.line);
    try std.testing.expect(app.entryLine(line_id).?.lifecycle_pinned);

    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expect(!app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(@as(usize, 1), app.count("Cancelled"));
    try std.testing.expectEqual(@as(usize, 0), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    agent.worker.finishProcessing();
}

test "a waiting cancel notice whose settle fails stays waiting, and the next tick says Cancelled (D108)" {
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try app.cancelRunningTurn(41);
    const line_id = agent.cancel_notice.?.line;
    try app.endTurn(41);
    try app.cancelRunningTurn(42);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    agent.worker.turn_marks.noteFinal(41);

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent));
    app.alloc = std.testing.allocator;
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expect(app.entryLine(line_id).?.lifecycle_pinned);

    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    try std.testing.expect(!app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(@as(usize, 1), app.count("Cancelled"));
    agent.worker.finishProcessing();
}

test "a waiting cancel notice whose release fails keeps its line, and the next tick releases it (D108)" {
    // The notice keeps its line until the release succeeds, so a failed
    // release is tried again and the pin never holds every later line out of
    // scrollback.
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    const line_id = try app.waitBelowEndedTurn();

    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent));
    app.alloc = std.testing.allocator;
    try std.testing.expect(app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(line_id, agent.closing_cancel_notices.slice()[0].line);

    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(!app.entryLine(line_id).?.lifecycle_pinned);
    try std.testing.expectEqual(@as(u32, 0), agent.closing_cancel_notices.slice()[0].line);
}

test "a question's cancel says Cancelled on its own pinned line, above a line that came after it (D108)" {
    // The in-place settle above a later line, for a question's notice.
    const alloc = std.testing.allocator;
    var app: TranscriptNoticeApp = .{ .alloc = alloc };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    const cancelling = try question_ui.composeCancelResolution(alloc, "Cancelling\u{2026}");
    defer alloc.free(cancelling);
    const line_id = try app.shell.appendPinnedLine(alloc, cancelling, .question_resolution);
    try takeCancelNoticeOnScreen(&app, agent, .{ .turn = agents.NoticeTurn.of(41).?, .shown_on = .question, .line = line_id });
    try app.shell.writeTranscript(alloc, &app.metrics, "LATER_LINE\n", true);

    agent.worker.turn_marks.noteFinal(41);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    const settled = app.entryLine(line_id).?;
    try std.testing.expect(!settled.lifecycle_pinned);
    try std.testing.expect(std.mem.find(u8, settled.bytes, "Cancelled") != null);
    try std.testing.expectEqual(@as(usize, 0), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 1), app.count("Cancelled"));
    const transcript = app.shell.notebook.transcript.items;
    try std.testing.expect(std.mem.find(u8, transcript, "Cancelled").? < std.mem.find(u8, transcript, "LATER_LINE").?);
    agent.worker.finishProcessing();
}

test "a cancel whose turn is final a tick after an earlier waiting turn's says Cancelled on its own line, which the earlier one's line no longer follows (D108)" {
    // Turn 41's notice waits below turn 42, turn 41 is
    // final first and says "Cancelled" in a tick of its own, and then turn
    // 42 is final. Turn 42's settle must not replace the transcript's last
    // line, which turn 41's "Cancelled" now is, or it would write a second
    // bare "Cancelled" while its own line kept saying "Cancelling…"
    // (`tests/tla/turn_cancel/TurnCancel.tla` NoticeLineSettles).
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try app.cancelRunningTurn(41);
    try app.endTurn(41);
    try app.cancelRunningTurn(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 2), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));

    agent.worker.turn_marks.noteFinal(41);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 0), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 2), app.count("Cancelled"));
    agent.worker.finishProcessing();
}

test "when an earlier waiting turn and the current turn are final in one tick, each says Cancelled on its own line (D108)" {
    var app: TranscriptNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try app.cancelRunningTurn(41);
    try app.endTurn(41);
    try app.cancelRunningTurn(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    agent.worker.turn_marks.noteFinal(41);
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(TranscriptNoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 0), app.count(transcript_runtime.TranscriptRuntime.cancelling_label));
    try std.testing.expectEqual(@as(usize, 2), app.count("Cancelled"));
    agent.worker.finishProcessing();
}

test "two earlier turns' cancels that wait below a later turn each say Cancelled once their turn is final (D108)" {
    // More than one earlier notice can wait below a later turn, so a second
    // is not dropped to keep saying "Cancelling…" for ever
    // (`tests/tla/turn_cancel/TurnCancel.tla` NoticeKept, one_closing_slot).
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    // Turns 41 and 42 are each cancelled, their ends fail to save, and the
    // next turn begins.
    for ([_]u64{ 41, 42 }) |turn| {
        try std.testing.expect(agent.worker.beginDirectProcessing(turn));
        takeCancelNotice(agent, testNotice(turn, .line));
        try app.endCancelledTurn(turn);
    }
    try std.testing.expect(agent.worker.beginDirectProcessing(43));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 2), agent.closing_cancel_notices.len);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);
    // Turn 43's first write closes the open log turn, and both turns are final.
    agent.worker.turn_marks.noteFinal(41);
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 2), app.shell.below_lines);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    agent.worker.finishProcessing();
}

test "of three earlier turns' cancels that wait below a later turn, the middle one says Cancelled first when only its turn is final, and the others keep waiting in order (D108)" {
    // A notice that settles while an older one still
    // waits leaves the others waiting, oldest first
    // (`tests/tla/turn_cancel/TurnCancel.tla` NoticeKept).
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    for ([_]u64{ 41, 42, 43 }) |turn| {
        try std.testing.expect(agent.worker.beginDirectProcessing(turn));
        takeCancelNotice(agent, testNotice(turn, .line));
        try app.endCancelledTurn(turn);
    }
    try std.testing.expect(agent.worker.beginDirectProcessing(44));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 3), agent.closing_cancel_notices.len);

    // Only turn 42 is final.
    agent.worker.turn_marks.noteFinal(42);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), app.shell.below_lines);
    const waiting = agent.closing_cancel_notices.slice();
    try std.testing.expectEqual(@as(usize, 2), waiting.len);
    try std.testing.expectEqual(@as(u64, 41), waiting[0].turn.id());
    try std.testing.expectEqual(@as(u64, 43), waiting[1].turn.id());

    // Then turns 43 and 41 are final.
    agent.worker.turn_marks.noteFinal(43);
    agent.worker.turn_marks.noteFinal(41);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 3), app.shell.below_lines);
    try std.testing.expectEqual(@as(usize, 0), agent.closing_cancel_notices.len);
    agent.worker.finishProcessing();
}

test "an earlier turn's cancel that a later turn's write settled before the loop looked says Cancelled below, never on the later turn's rows (D108)" {
    // `tests/tla/turn_cancel/TurnCancel.tla` NoticeOffLaterRows: the later
    // turn's rows and lines follow the earlier turn's, whether it still runs
    // or already ended.
    for ([_]bool{ true, false }) |later_runs| {
        var app: NoticeApp = .{ .alloc = std.testing.allocator };
        const agent = app.agent();
        defer agent.worker.deinit(std.heap.c_allocator);
        agent.worker.enableCommitGate();
        try std.testing.expect(agent.worker.beginDirectProcessing(41));
        agent.cancel_notice = testNotice(41, .line);
        // Turn 41's end failed to save, turn 42 began, and its first write
        // closed turn 41's log turn before the loop's tick.
        try app.endCancelledTurn(41);
        try std.testing.expect(agent.worker.beginDirectProcessing(42));
        if (!later_runs) agent.worker.finishProcessing();
        agent.worker.turn_marks.noteFinal(41);
        try Runtime(NoticeApp).finishCancelNotice(&app, agent);
        try Runtime(NoticeApp).finishCancelNotice(&app, agent);
        try std.testing.expect(agent.cancel_notice == null and agent.closing_cancel_notices.len == 0);
        try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
        try std.testing.expectEqual(@as(usize, 1), app.shell.below_lines);
        if (later_runs) agent.worker.finishProcessing();
    }
}

test "a cancel of a later turn never drops an earlier turn's notice that did not settle: it says Cancelled below once that turn is final (D108)" {
    // A second Esc before the loop's tick.
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    takeCancelNotice(agent, testNotice(41, .line));
    try app.endCancelledTurn(41);
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    // The person cancels turn 42 before the loop looked at turn 41's notice.
    takeCancelNotice(agent, testNotice(42, .line));
    try std.testing.expectEqual(@as(u64, 42), agent.cancel_notice.?.turn.id());
    try std.testing.expectEqual(@as(u64, 41), agent.closing_cancel_notices.slice()[0].turn.id());
    // Turn 42's write closed turn 41's log turn.
    agent.worker.turn_marks.noteFinal(41);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), app.shell.below_lines);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
    try std.testing.expectEqual(@as(u64, 42), agent.cancel_notice.?.turn.id());
    agent.worker.finishProcessing();
}

/// The session's report that turn `turn_id`'s cancel mark is synced, so the
/// turn is final (`Session.watchTurns`).
fn noteMarkSyncedForTest(agent: anytype, turn_id: u64) void {
    agent.worker.turn_marks.noteFinal(turn_id);
}

test "a cancel whose turn's end failed to save never says Cancelled without its synced mark (D108)" {
    var app: NoticeApp = .{ .alloc = std.testing.allocator };
    const agent = app.agent();
    defer agent.worker.deinit(std.heap.c_allocator);
    agent.worker.enableCommitGate();
    try std.testing.expect(agent.worker.beginDirectProcessing(41));
    agent.cancel_notice = testNotice(41, .line);

    // The commit failed, and the loop still acknowledged the finish, as a
    // failed save does, so the turn stays open in the log with no mark.
    try app.endCancelledTurn(41);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice != null);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);
    // A later turn began, so no mark comes for turn 41: its line keeps
    // saying "Cancelling…".
    try std.testing.expect(agent.worker.beginDirectProcessing(42));
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expect(agent.cancel_notice == null);
    try std.testing.expectEqual(@as(usize, 0), app.shell.cancelled_lines);

    // A cancel of turn 42 whose mark is synced says it at once.
    agent.cancel_notice = testNotice(42, .line);
    noteMarkSyncedForTest(agent, 42);
    try Runtime(NoticeApp).finishCancelNotice(&app, agent);
    try std.testing.expectEqual(@as(usize, 1), app.shell.cancelled_lines);
    agent.worker.finishProcessing();
}

/// An app whose screen is a real transcript, to show what a cancel whose
/// running rows said "Cancelling…" ends with once it is kept
/// (`finishCancelNotice`).
const RowsNoticeApp = struct {
    alloc: std.mem.Allocator,
    metrics: types.Metrics = .{},
    main_agent: struct {
        worker: worker_runtime.WorkerRuntime = .{},
        cancel_notice: @FieldType(agents.Agent, "cancel_notice") = null,
    } = .{},
    shell: transcript_runtime.TranscriptRuntime = .{ .layout = .{
        .rows = 24,
        .cols = 80,
        .content_bottom = 20,
        .divider_top_row = 21,
        .input_row = 22,
        .divider_bottom_row = 23,
        .hint_row = 24,
    } },

    const turn_id: u64 = 41;
    const call: types.ToolLifecycleId = .{ .turn_id = turn_id, .call_id = "head" };

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    fn deinit(self: *RowsNoticeApp) void {
        self.shell.deinit(self.alloc);
        self.main_agent.worker.deinit(std.heap.c_allocator);
    }

    /// The person presses Esc while the turn's call runs, in a saved
    /// session: its row says "Cancelling…" until the cancel is kept.
    fn startAndCancel(self: *RowsNoticeApp) !void {
        try self.apply(.{ .authoritative_started = .{
            .id = call,
            .reconciles_provisional_call_id = null,
            .tool_name = "shell",
            .activity_kind = .command,
        } });
        try std.testing.expect(try self.shell.presentActiveToolCancelling(self.alloc));
        self.main_agent.cancel_notice = testNotice(turn_id, .tool_rows);
    }

    fn apply(self: *RowsNoticeApp, event: types.ToolLifecycleEvent) !void {
        _ = try self.shell.applyToolLifecycle(self.alloc, event);
    }

    fn endCall(self: *RowsNoticeApp, kind: types.ToolOutcomeKind, summary: []const u8) !void {
        try self.apply(.{ .terminal = .{ .id = call, .outcome = .{ .kind = kind, .summary = summary } } });
    }

    /// The turn's interrupted end reaches the screen, and the drain that
    /// carried it commits its batch.
    fn endTurn(self: *RowsNoticeApp) !void {
        try self.apply(.{ .turn_finished = .{ .turn_id = turn_id, .outcome = .interrupted } });
        try self.shell.finishLifecycleBatch(self.alloc);
    }

    /// The turn's end is saved, so the cancel is kept, and the loop settles
    /// its notice.
    fn keepCancel(self: *RowsNoticeApp) !void {
        Runtime(RowsNoticeApp).noteTurnEnd(self.agent(), turn_id, true);
        try Runtime(RowsNoticeApp).finishCancelNotice(self, self.agent());
        try std.testing.expect(self.main_agent.cancel_notice == null);
    }

    /// How many times the screen says the turn was cancelled: a cancelled
    /// row and the turn's own line each end with the same question.
    fn cancelNoticeCount(self: *RowsNoticeApp) !usize {
        var rendered = try self.shell.prepareTranscriptSource(self.alloc, null);
        defer rendered.deinit(self.alloc);
        return std.mem.count(u8, rendered.bytes, "What can fx do differently?");
    }
};

test "a cancel kept after its running row ended on its own says Cancelled at the turn's end" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.keepCancel();
    try app.endTurn();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a cancel kept after its row ended on its own and its turn ended says Cancelled" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.endTurn();
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a cancel whose row ended cancelled before it was kept says Cancelled once" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.cancelled, "Cancelled head");
    try app.endTurn();
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a cancel kept while its row runs says Cancelled on the row once" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.keepCancel();
    try app.endCall(.completed, "Ran head");
    try app.endTurn();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a cancel with nothing to ask says Cancelled without the question, before or after its turn ends" {
    for ([_]bool{ true, false }) |kept_first| {
        var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
        defer app.deinit();
        try app.startAndCancel();
        app.main_agent.cancel_notice.?.asks = false;
        try app.endCall(.completed, "Ran head");
        if (kept_first) {
            try app.keepCancel();
            try app.endTurn();
        } else {
            try app.endTurn();
            try app.keepCancel();
        }
        var rendered = try app.shell.prepareTranscriptSource(app.alloc, null);
        defer rendered.deinit(app.alloc);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered.bytes, "Cancelled"));
        try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, rendered.bytes, "What can fx do differently?"));
    }
}

test "a cancel kept before its turn ends shows no line until the turn's end" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 0), try app.cancelNoticeCount());
    try app.endTurn();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a second settle after the line it wrote writes no second line" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.endTurn();
    try app.keepCancel();
    app.main_agent.cancel_notice = testNotice(RowsNoticeApp.turn_id, .tool_rows);
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a second settle after the line the turn's end wrote writes no second line" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.keepCancel();
    try app.endTurn();
    app.main_agent.cancel_notice = testNotice(RowsNoticeApp.turn_id, .tool_rows);
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a second settle after its row said Cancelled writes no line" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    // The settle says Cancelled on the row that still runs.
    try app.keepCancel();
    try app.endTurn();
    app.main_agent.cancel_notice = testNotice(RowsNoticeApp.turn_id, .tool_rows);
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a cancel kept after the turn's end closed its running row says Cancelled once" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endTurn();
    try app.keepCancel();
    try std.testing.expectEqual(@as(usize, 1), try app.cancelNoticeCount());
}

test "a settle that names no turn writes no line above the turn's later rows" {
    var app: RowsNoticeApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    try app.startAndCancel();
    try app.endCall(.completed, "Ran head");
    try app.shell.finishToolCancelling(app.alloc, &app.metrics, 0, .ask);
    try std.testing.expectEqual(@as(usize, 0), try app.cancelNoticeCount());
}

test "clearing or replacing a deferred presentation in the pacer does not drop or touch the worker commit gate" {
    const alloc = std.testing.allocator;
    var app: GateApp = .{ .alloc = alloc };
    defer app.agent().session_persistence.deinit(alloc);
    defer app.agent().session.deinit(alloc);
    defer app.agent().worker.deinit(std.heap.c_allocator);
    defer app.pacer.deinit(alloc);
    const agent = app.agent();
    agent.worker.enableCommitGate();

    try app.pushFinish("first");
    try app.pushFinish("second");
    app.takeAndDrop();
    try std.testing.expectEqual(@as(u32, 2), agent.worker.unacknowledged_finishes);

    // Replacing or clearing deferred presentations in the pacer touches
    // presentation only and never calls acknowledgeFinishDropped.
    try app.pacer.enqueue(alloc, "text still showing");
    try std.testing.expect(app.pacer.deferFinish(.{ .is_assistant = true, .terminal_outcome = .completed }));
    try std.testing.expect(app.pacer.deferFinish(.{ .is_assistant = true, .terminal_outcome = .interrupted }));
    try std.testing.expectEqual(@as(u32, 2), agent.worker.unacknowledged_finishes);

    Runtime(GateApp).clearPacer(&app, agent, "cancel");
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(u32, 2), agent.worker.unacknowledged_finishes);
}

test "a finished turn the loop does not save after an earlier save failure is acknowledged as dropped" {
    const alloc = std.testing.allocator;
    var app: GateApp = .{ .alloc = alloc };
    defer app.agent().session_persistence.deinit(alloc);
    defer app.agent().session.deinit(alloc);
    defer app.agent().worker.deinit(std.heap.c_allocator);
    defer app.pacer.deinit(alloc);
    const agent = app.agent();
    agent.worker.enableCommitGate();

    try app.pushFinish("one");
    try app.pushFinish("two");
    try std.testing.expectEqual(@as(u32, 2), agent.worker.unacknowledged_finishes);
    const taken = agent.worker.takeEventBatch();
    var batch = DetachedWorkerEventBatch.fromTake(std.heap.c_allocator, taken);
    defer batch.deinit();
    // The drain failed after a save failure, so it may not save what is left.
    Runtime(GateApp).preserveFinishedAfterDrainFailure(&app, agent, &batch, false);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
}

test "a cancelled turn's finish the loop drops unsaved keeps its cancel unsaid (D108)" {
    const alloc = std.testing.allocator;
    var app: GateApp = .{ .alloc = alloc };
    defer app.agent().session_persistence.deinit(alloc);
    defer app.agent().session.deinit(alloc);
    defer app.agent().worker.deinit(std.heap.c_allocator);
    defer app.pacer.deinit(alloc);
    const agent = app.agent();
    agent.worker.enableCommitGate();
    agent.cancel_notice = testNotice(41, .line);

    const turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn, .turn_id = 41 } });
    const taken = agent.worker.takeEventBatch();
    var batch = DetachedWorkerEventBatch.fromTake(std.heap.c_allocator, taken);
    defer batch.deinit();
    Runtime(GateApp).preserveFinishedAfterDrainFailure(&app, agent, &batch, false);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(!agent.worker.turnFinal(41));
}

/// An app whose drain commits history and acknowledges the commit gate
/// immediately, while its pacer shows text into `emitted` and defers only
/// presentation.
const FlushApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "",
    input_runtime: InputRuntime = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: @import("../session/session.zig").SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        stream: types.StreamState = .{},
        approval_prompt: FakeApprovalPrompt = .{},
        question_prompt: FakeQuestionPrompt = .{},
    } = .{},
    shell: struct {
        shimmer_active: bool = false,
        render_requests: render_request.RenderRequestState = .{},
        status_state: worker_status.State = .none,
        pub fn activityProjection(_: *const @This()) activity_runtime.ActivityProjection {
            return .none;
        }
        pub fn worker_status_state(self: *@This()) *worker_status.State {
            return &self.status_state;
        }
        fn appendTurnSummaryEntry(_: *@This(), _: std.mem.Allocator, _: types.TurnSummary) !u32 {
            return 0;
        }
        fn finishLifecycleBatch(_: *@This(), _: std.mem.Allocator) !void {}
        fn resetCommandOutputDisplay(_: *@This(), _: std.mem.Allocator, _: []const u8) void {}
    } = .{},
    emitted: std.ArrayList(u8) = .empty,
    emit_attempts: usize = 0,
    present_attempts: usize = 0,
    fail_emit: bool = false,
    fail_commit: bool = false,
    fail_presentation: bool = false,
    commits: usize = 0,
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},

    const finished_turn: types.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("answer") } };

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn toolAdvertisementSet(_: *const @This(), _: anytype) @import("../tooling/tool_set.zig").ToolSet {
        return @import("../../builtins/tools.zig").advertisement_set;
    }

    pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}

    fn deinit(self: *FlushApp) void {
        self.agent().session_persistence.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.input_runtime.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.emitted.deinit(self.alloc);
    }

    fn pacerCallbacks(self: *FlushApp) assistant_pacer.TickCallbacks {
        return .{ .emit_ctx = self, .emit_fn = FlushApp.emit, .finish_ctx = self, .finish_fn = FlushApp.presentFinish };
    }

    fn noopLifecycleSnapshot(_: *anyopaque) activity_runtime.LifecycleSnapshot {
        return .{
            .finalized_turn_watermark = 0,
            .active_tool_count = 0,
            .focused_entry_id = null,
            .focused_activity_kind = null,
            .activity = .none,
        };
    }

    fn noopLifecycleRecord(_: *anyopaque, _: types.ToolLifecycleId) ?activity_runtime.ToolPresentationRecord {
        return null;
    }

    fn noopApplyLifecycle(raw: *anyopaque, _: std.mem.Allocator, _: types.ToolLifecycleEvent) !activity_runtime.LifecycleTransition {
        return .{
            .previous_focused_entry_id = null,
            .snapshot = noopLifecycleSnapshot(raw),
            .applied_activity_kind = null,
            .terminal_record = null,
        };
    }

    fn noopFinishLifecycleBatch(_: *anyopaque, _: std.mem.Allocator) !void {}

    fn handlers(self: *FlushApp) WorkerEventHandlers {
        return .{
            .ctx = self,
            .tool_lifecycle = .{
                .ctx = self,
                .snapshot_fn = noopLifecycleSnapshot,
                .record_fn = noopLifecycleRecord,
                .apply_fn = noopApplyLifecycle,
                .finish_batch_fn = noopFinishLifecycleBatch,
            },
            .write_user_prompt = NoopBridge.user,
            .append_text = appendText,
            .drain_assistant_text = NoopBridge.drain,
            .open_model_picker = NoopBridge.openModelPicker,
            .semantic_notice = NoopBridge.notice,
            .command_output = NoopBridge.output,
            .command_output_complete = NoopBridge.outputComplete,
            .diff_block = NoopBridge.diff,
            .append_history_turn = appendHistoryTurn,
            .session_grant = NoopBridge.grant,
            .error_text = NoopBridge.err,
        };
    }

    fn appendText(raw: *anyopaque, text: []const u8) anyerror!void {
        const self: *FlushApp = @ptrCast(@alignCast(raw));
        try self.pacer.enqueue(self.alloc, text);
    }

    fn appendHistoryTurn(raw: *anyopaque, finished: types.FinishedPrompt) anyerror!HistoryDelivery {
        const self: *FlushApp = @ptrCast(@alignCast(raw));
        self.commits += 1;
        self.agent().worker.acknowledgeFinishCommitted();
        if (self.fail_commit) return error.OutOfMemory;
        const presentation = assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished);
        if (self.pacer.deferFinish(presentation)) return .retained;
        return .{ .settled = try FlushApp.presentFinish(self, presentation) };
    }

    fn emit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *FlushApp = @ptrCast(@alignCast(ctx));
        self.emit_attempts += 1;
        if (self.fail_emit) return error.BrokenPipe;
        try self.emitted.appendSlice(self.alloc, text);
    }

    fn presentFinish(ctx: *anyopaque, _: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *FlushApp = @ptrCast(@alignCast(ctx));
        self.present_attempts += 1;
        if (self.fail_presentation) return .{ .presentation_failed = error.BrokenPipe };
        return .committed;
    }

    fn queuedRequest(gpa: std.mem.Allocator, prompt: []const u8) !worker_runtime.QueuedPrompt {
        return .{
            .author = .user,
            .prompt = try gpa.dupe(u8, prompt),
            .images = &.{},
            .model = try gpa.dupe(u8, "test-model"),
            .api_key = try gpa.dupe(u8, "test-key"),
            .permission_mode = .auto,
            .history = try gpa.alloc(types.HistoryTurn, 0),
            .grants = try gpa.alloc(types.PermissionGrant, 0),
        };
    }

    fn drainTurnWithMailBehindPacer(self: *FlushApp, shown: []const u8) !void {
        const gpa = std.heap.c_allocator;
        const worker = &self.agent().worker;
        worker.enableCommitGate();
        worker.worker_processing = true;
        worker.active_turn_id = 9;
        worker.direct_steering_closed = true;
        try worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast(shown) } });
        try worker.pushEvent(gpa, .{ .finish_prompt = &.{ .turn = finished_turn } });
        try worker.postMail(gpa, try queuedRequest(gpa, "a report"));
        try std.testing.expect(worker.queued_prompts.items[0].delivery.isContinuation());
        worker.finishProcessing();
        try Runtime(FlushApp).tick(self, self.agent(), self.handlers());
    }
};

test "a finished turn with held mail behind paced text commits at drain and releases the gate immediately" {
    var app: FlushApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    try app.drainTurnWithMailBehindPacer("still showing");

    // Committed and acknowledged at drain while presentation remains deferred in pacer.
    try std.testing.expectEqual(@as(usize, 1), app.commits);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(usize, 0), app.present_attempts);

    const work = (try agent.worker.tryTakeNextWork(std.heap.c_allocator)) orelse return error.TestExpectedReportToStart;
    defer worker_runtime.freeWorkItem(std.heap.c_allocator, work);
    try std.testing.expectEqualStrings("a report", work.prompt.prompt);

    try app.pacer.flushPresentationAtBoundary(app.alloc, 0, app.pacerCallbacks());
    try std.testing.expectEqualStrings("still showing", app.emitted.items);
    try std.testing.expectEqual(@as(usize, 1), app.present_attempts);
    try std.testing.expect(!app.pacer.hasPending());
}

test "a typed prompt behind a deferred presentation starts immediately once drained" {
    const gpa = std.heap.c_allocator;
    var app: FlushApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    agent.worker.enableCommitGate();
    try agent.worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast("still showing") } });
    try agent.worker.pushEvent(gpa, .{ .finish_prompt = &.{ .turn = FlushApp.finished_turn } });
    try agent.worker.enqueuePrompt(gpa, try FlushApp.queuedRequest(gpa, "typed"));
    try std.testing.expect(agent.worker.commitGateWaitsForCommit());

    try Runtime(FlushApp).tick(&app, agent, app.handlers());
    try std.testing.expectEqual(@as(usize, 1), app.commits);
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());

    const work = (try agent.worker.tryTakeNextWork(gpa)) orelse return error.TestExpectedTypedPromptToStart;
    defer worker_runtime.freeWorkItem(gpa, work);
    try std.testing.expectEqualStrings("typed", work.prompt.prompt);
}

test "a drain commit failure is acknowledged without blocking the next hold" {
    var app: FlushApp = .{ .alloc = std.testing.allocator, .fail_commit = true };
    defer app.deinit();
    const agent = app.agent();
    try std.testing.expectError(error.OutOfMemory, app.drainTurnWithMailBehindPacer("still showing"));

    try std.testing.expectEqual(@as(usize, 1), app.commits);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());

    app.fail_commit = false;
    app.pacer.clear(app.alloc);
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("second") } });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = FlushApp.finished_turn } });
    try Runtime(FlushApp).tick(&app, agent, app.handlers());
    try std.testing.expectEqual(@as(usize, 2), app.commits);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
}

test "typed text that missed a finished turn starts immediately after drain commit while presentation stays deferred" {
    var app: FlushApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    const agent = app.agent();
    const gpa = std.heap.c_allocator;
    const worker = &agent.worker;
    worker.enableCommitGate();
    worker.worker_processing = true;
    worker.active_turn_id = 9;
    try worker.admitInteractivePrompt(gpa, try FlushApp.queuedRequest(gpa, "typed while the turn ran"));
    try worker.pushEvent(gpa, .{ .assistant_presentation = .{ .text = @constCast("still showing") } });
    try worker.pushEvent(gpa, .{ .finish_prompt = &.{ .turn = FlushApp.finished_turn } });
    worker.finishProcessing();
    try std.testing.expect(worker.queued_prompts.items[0].delivery.isContinuation());

    try Runtime(FlushApp).tick(&app, agent, app.handlers());

    try std.testing.expectEqual(@as(usize, 1), app.commits);
    try std.testing.expectEqual(@as(u32, 0), worker.unacknowledged_finishes);
    try std.testing.expect(app.pacer.deferred_presentation != null);
    const work = (try worker.tryTakeNextWork(gpa)) orelse return error.TestExpectedTextToStart;
    defer worker_runtime.freeWorkItem(gpa, work);
    try std.testing.expectEqualStrings("typed while the turn ran", work.prompt.prompt);
}

test "deferred presentation failure traces once, clears deferred_presentation, and does not block the commit gate" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "presentation-fail-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "pacer");

    var app: FlushApp = .{ .alloc = alloc, .fail_presentation = true };
    defer app.deinit();
    const agent = app.agent();
    try app.drainTurnWithMailBehindPacer("still showing");
    try std.testing.expectEqual(@as(usize, 1), app.commits);
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(app.pacer.deferred_presentation != null);

    // Draining the pacer hits presentation_failed: traced, cleared, and does not error.
    try app.pacer.flushPresentationAtBoundary(alloc, 0, app.pacerCallbacks());
    try std.testing.expectEqual(@as(usize, 1), app.present_attempts);
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "deferred finish presentation failed"));
}

test "B1828 U3: a given-back prompt closes /usage with empty search and comes back" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.active = true;
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("fix the bug") } });
    try tickNoop(&app);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("fix the bug", app.input_runtime.edit_state.input.items);
}

test "B1828 U4: a given-back prompt closes /usage with typed search and comes back" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();

    app.input_runtime.usage_menu.active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "op");

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("fix the bug") } });
    try tickNoop(&app);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("fix the bug", app.input_runtime.edit_state.input.items);
}

test "B1828 U5: a given-back prompt over /usage follows the draft it set aside" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "restore-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "worker,input");

    var app = FakeApp.init(alloc);
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "keep draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("fix the bug") } });
    try tickNoop(&app);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expectEqualStrings("keep draft\n\nfix the bug", app.input_runtime.edit_state.input.items);

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=given_back_prompt_appended prompt_bytes=11 draft_bytes=10") != null);
}

test "a given-back prompt over /usage follows a draft history browsing set aside behind the empty composer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "restore-trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "worker");

    var app = FakeApp.init(alloc);
    defer app.deinit();

    // Up recalled an entry over a typed draft, and the entry was cleared.
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{"history entry"});
    app.input_runtime.composer_history.index = 0;
    app.input_runtime.composer_history.draft = .{};
    try app.input_runtime.composer_history.draft.?.text.appendSlice(alloc, "kept draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{ .text = @constCast("fix the bug") } });
    try tickNoop(&app);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    // Browsing ends as Down past the newest entry ends it, and the prompt follows the draft.
    try std.testing.expectEqualStrings("kept draft\n\nfix the bug", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.composer_history.activeIndex() == null);

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 1024 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(u8, trace, "event=given_back_prompt_appended prompt_bytes=11 draft_bytes=10") != null);
    try std.testing.expect(std.mem.find(u8, trace, "fix the bug") == null);
}

test "monitor activity: worker runtime keeps program_status working and blinks wait row for live watches only" {
    const alloc = std.testing.allocator;
    const MonitorFakeApp = struct {
        alloc: std.mem.Allocator,
        main_agent: agents.Agent,
        shell: transcript_runtime.TranscriptRuntime = .{},
        pacer: assistant_pacer.AssistantPacer = .{},
        program_status: program_status.Reporter = .{},
        program_status_reports: std.ArrayList(u8) = .empty,
        monitor_enabled: bool = true,

        fn writeProgramStatus(self: *@This(), report: []const u8) void {
            self.program_status_reports.appendSlice(self.alloc, report) catch unreachable;
        }
    };

    var app: MonitorFakeApp = .{
        .alloc = alloc,
        .main_agent = .{ .monitors = .{ .alloc = alloc } },
    };
    defer {
        app.main_agent.monitors.deinit();
        app.main_agent.approval_prompt.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
        app.program_status_reports.deinit(alloc);
    }
    const RT = Runtime(MonitorFakeApp);

    // Reminder alone settles program_status and does not blink the wait row.
    const rem_id = try app.main_agent.monitors.addReminder(alloc, "daily", "Check CI", "1d", 86_400_000, 999_000, null);
    defer alloc.free(rem_id);
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_000);
    try std.testing.expectEqualStrings("\x1b]7501;state=idle:app=fx\x1b\\", app.program_status_reports.items);
    app.program_status_reports.clearRetainingCapacity();
    app.shell.shimmer_active = true;
    app.shell.render_requests.animation_visible = true;
    app.shell.render_requests.animation_next_deadline_ms = 10_000;
    try std.testing.expect(!RT.advanceSubagentWaitBlink(&app, &app.main_agent, 10_000));

    // Adding a live stream monitor switches program_status to working and drives wait-row blink.
    const mon_id = try app.main_agent.monitors.add(alloc, "shell-1", "poll", "sleep 60", null);
    defer alloc.free(mon_id);
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_100);
    try std.testing.expectEqualStrings("\x1b]7501;state=working:app=fx\x1b\\", app.program_status_reports.items);
    app.program_status_reports.clearRetainingCapacity();
    app.shell.render_requests.animation_next_deadline_ms = 10_100;
    try std.testing.expect(RT.advanceSubagentWaitBlink(&app, &app.main_agent, 10_100));

    // An approval prompt outranks monitoring in program_status and stops wait-row blink.
    try std.testing.expect(try app.main_agent.approval_prompt.syncRequest(alloc, .{ .label = "shell.run echo hi" }));
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_200);
    try std.testing.expect(std.mem.find(u8, app.program_status_reports.items, "state=blocked:kind=permission") != null);
    app.program_status_reports.clearRetainingCapacity();
    app.shell.render_requests.animation_next_deadline_ms = 10_500;
    try std.testing.expect(!RT.advanceSubagentWaitBlink(&app, &app.main_agent, 10_500));
    app.main_agent.approval_prompt.clear(alloc);

    // Stopping the stream monitor clears program_status back to settled and stops wait-row blink.
    try std.testing.expect(app.main_agent.monitors.remove(mon_id));
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_600);
    try std.testing.expectEqualStrings("\x1b]7501;state=idle:app=fx\x1b\\", app.program_status_reports.items);
    app.shell.render_requests.animation_next_deadline_ms = 11_000;
    try std.testing.expect(!RT.advanceSubagentWaitBlink(&app, &app.main_agent, 11_000));
}

test "program status writes only a turn's result once a restart lets the held turns go or fx exits" {
    const alloc = std.testing.allocator;
    const ExitFakeApp = struct {
        alloc: std.mem.Allocator,
        main_agent: agents.Agent,
        shell: transcript_runtime.TranscriptRuntime = .{},
        pacer: assistant_pacer.AssistantPacer = .{},
        program_status: program_status.Reporter = .{},
        program_status_reports: std.ArrayList(u8) = .empty,
        should_exit: bool = false,
        releasing: bool = false,

        fn writeProgramStatus(self: *@This(), report: []const u8) void {
            self.program_status_reports.appendSlice(self.alloc, report) catch unreachable;
        }

        pub fn restartReleasing(self: *const @This()) bool {
            return self.releasing;
        }
    };

    var app: ExitFakeApp = .{
        .alloc = alloc,
        .main_agent = .{ .monitors = .{ .alloc = alloc } },
    };
    defer {
        app.main_agent.monitors.deinit();
        app.main_agent.approval_prompt.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
        app.program_status_reports.deinit(alloc);
    }
    const RT = Runtime(ExitFakeApp);
    const working = "\x1b]7501;state=working:app=fx\x1b\\";
    const idle = "\x1b]7501;state=idle:app=fx\x1b\\";
    const done = "\x1b]7501;state=done:app=fx\x1b\\";

    app.program_status.noteTurnStarted();
    RT.reportProgramStatus(&app, &app.main_agent, true, .{}, 10_000);
    try std.testing.expectEqualStrings(working, app.program_status_reports.items);
    app.program_status_reports.clearRetainingCapacity();

    // A held turn returns only to go on after the relaunch, with no result,
    // so the record stays working and goes to the next fx as working.
    app.releasing = true;
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_100);
    try std.testing.expectEqualStrings("", app.program_status_reports.items);
    try std.testing.expectEqual(@as(?program_status.Held, .working), app.program_status.heldRecord());

    // A failed handoff cancels the restart, and the turn stopped in this fx.
    app.releasing = false;
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_200);
    try std.testing.expectEqualStrings(idle, app.program_status_reports.items);
    app.program_status_reports.clearRetainingCapacity();

    // A turn whose answer ends it as fx exits still reports its result.
    app.program_status.noteTurnStarted();
    RT.reportProgramStatus(&app, &app.main_agent, true, .{}, 10_300);
    app.program_status_reports.clearRetainingCapacity();
    app.should_exit = true;
    app.program_status.noteTurnFinished(.completed);
    RT.reportProgramStatus(&app, &app.main_agent, false, .{}, 10_400);
    try std.testing.expectEqualStrings(done, app.program_status_reports.items);
    app.program_status_reports.clearRetainingCapacity();
    RT.reportProgramStatus(&app, &app.main_agent, true, .{}, 10_500);
    try std.testing.expectEqualStrings("", app.program_status_reports.items);
}

test "core.app_worker_runtime two prompts with the same text restore their own images" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const Hooks = app_hooks_runtime.Runtime(FakeApp);
    const addImage = struct {
        fn add(a: std.mem.Allocator, app_in: *FakeApp, name: []const u8) !void {
            try app_in.main_agent.pending_images.append(a, .{
                .id = 1,
                .path = try a.dupe(u8, name),
                .media_type = try a.dupe(u8, "image/png"),
            });
        }
    };
    try app.input_runtime.textReplacementState().replace(alloc, "look [Image #1]");
    try addImage.add(alloc, &app, "image-A.png");
    Hooks.keepPrompt(&app, 1, try Hooks.capturePrompt(&app, &app.main_agent, "look [Image #1]"));
    for (app.main_agent.pending_images.items) |image| types.freeImageAttachment(alloc, image);
    app.main_agent.pending_images.clearRetainingCapacity();
    try app.input_runtime.textReplacementState().replace(alloc, "look [Image #1]");
    try addImage.add(alloc, &app, "image-B.png");
    Hooks.keepPrompt(&app, 2, try Hooks.capturePrompt(&app, &app.main_agent, "look [Image #1]"));
    for (app.main_agent.pending_images.items) |image| types.freeImageAttachment(alloc, image);
    app.main_agent.pending_images.clearRetainingCapacity();
    try app.input_runtime.textReplacementState().replace(alloc, "");

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("look [Image #1]"),
        .turn_id = 2,
    } });
    try tickNoop(&app);
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
    try std.testing.expectEqualStrings("image-B.png", app.main_agent.pending_images.items[0].path);
    try std.testing.expectEqualStrings("look [Image #1]", app.input_runtime.edit_state.input.items);
}

test "core.app_worker_runtime a queued prompt restores its own snapshot by turn ID" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const Hooks = app_hooks_runtime.Runtime(FakeApp);
    Hooks.keepPrompt(&app, 3, .{
        .sent_text = try alloc.dupe(u8, "same text"),
        .raw_input = try alloc.dupe(u8, "first prompt"),
        .pasted_blocks = &.{},
        .image_tokens = &.{},
        .images = &.{},
        .next_paste_id = 1,
    });
    Hooks.keepPrompt(&app, 4, .{
        .sent_text = try alloc.dupe(u8, "same text"),
        .raw_input = try alloc.dupe(u8, "queued prompt"),
        .pasted_blocks = &.{},
        .image_tokens = &.{},
        .images = &.{},
        .next_paste_id = 1,
    });
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("same text"),
        .turn_id = 4,
    } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("queued prompt", app.input_runtime.edit_state.input.items);
    var first = Hooks.takePrompt(&app, 3).?;
    defer first.deinit(alloc);
    try std.testing.expectEqualStrings("first prompt", first.raw_input);
}

test "core.app_worker_runtime a given back prompt with images after a draft says so in the message" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const Hooks = app_hooks_runtime.Runtime(FakeApp);
    try app.input_runtime.textReplacementState().replace(alloc, "look [Image #1]");
    try app.main_agent.pending_images.append(alloc, .{
        .id = 1,
        .path = try alloc.dupe(u8, "image-A.png"),
        .media_type = try alloc.dupe(u8, "image/png"),
    });
    Hooks.keepPrompt(&app, 9, try Hooks.capturePrompt(&app, &app.main_agent, "look [Image #1]"));
    for (app.main_agent.pending_images.items) |image| types.freeImageAttachment(alloc, image);
    app.main_agent.pending_images.clearRetainingCapacity();
    try app.input_runtime.textReplacementState().replace(alloc, "my draft");

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("look [Image #1]"),
        .turn_id = 9,
    } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("my draft\n\nlook [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "could not go back into the draft") != null);
}

test "core.app_worker_runtime a given back prompt with a big paste restores the pasted block" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const Hooks = app_hooks_runtime.Runtime(FakeApp);
    try app.input_runtime.textReplacementState().replace(alloc, "see [Pasted text #1]");
    try app.input_runtime.entities.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "the big pasted text"),
        .line_count = 1,
        .span = .{ .raw_start = 4, .raw_end = 22 },
    });
    Hooks.keepPrompt(&app, 12, try Hooks.capturePrompt(&app, &app.main_agent, "see [Pasted text #1]"));
    try app.input_runtime.textReplacementState().replace(alloc, "");
    for (app.input_runtime.entities.pasted_blocks.items) |*block| alloc.free(block.text);
    app.input_runtime.entities.pasted_blocks.clearRetainingCapacity();

    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("see [Pasted text #1]"),
        .turn_id = 12,
    } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("see [Pasted text #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
    try std.testing.expectEqualStrings("the big pasted text", app.input_runtime.entities.pasted_blocks.items[0].text);
}

test "core.app_worker_runtime a given back prompt with images and no snapshot says the images did not come back" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    try app.agent().worker.pushEvent(std.heap.c_allocator, .{ .prompt_given_back = &.{
        .text = @constCast("look [Image #1]"),
        .turn_id = 77,
    } });
    try tickNoop(&app);
    try std.testing.expectEqualStrings("look [Image #1]", app.input_runtime.edit_state.input.items);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "did not come back") != null);
}
