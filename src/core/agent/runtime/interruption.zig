const std = @import("std");
const build_options = @import("build_options");
const experiment_build = @import("../../config/experiment_build.zig");
const lifecycle_hooks = @import("../../hooks/hooks.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const execution_memory_helpers = @import("../execution_memory.zig");

const runtime_execution_memory = @import("execution_memory.zig");
const runtime_finalization = @import("finalization.zig");
const runtime_deps = @import("deps.zig");
const runtime_telemetry = @import("telemetry.zig");
const worker_runtime = @import("../worker_runtime.zig");

const Allocator = std.mem.Allocator;
const HistoryTurn = types.HistoryTurn;
const ToolCall = types.ToolCall;
const TraceContext = debug_trace.TraceContext;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const TurnFinalizationGuard = runtime_finalization.TurnFinalizationGuard;
const QueuedPrompt = worker_runtime.QueuedPrompt;

pub fn persistInterruptedTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    partial_assistant: ?[]const u8,
    active_tool_call: ?ToolCall,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
) !void {
    return persistInterruptedTurnWithPresentation(
        hooks,
        finalization,
        &job,
        partial_assistant,
        active_tool_call,
        completed_tool_names,
        persisted,
        trace_ctx,
        current_turn_messages,
        retained_candidate,
        terminal_materializing,
        null,
        null,
        &.{},
        .turn,
    );
}

/// Persists a turn cancelled mid-step along with the remaining queued sibling
/// calls that never ran (`finishPendingCancelledCalls`).
pub fn persistInterruptedTurnWithPendingOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: ?[]const u8,
    active_tool_call: ?ToolCall,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
    cancelled_pending_calls: []const ToolCall,
) !void {
    return persistInterruptedTurnWithPresentation(
        hooks,
        finalization,
        job,
        partial_assistant,
        active_tool_call,
        completed_tool_names,
        persisted,
        trace_ctx,
        current_turn_messages,
        retained_candidate,
        terminal_materializing,
        null,
        null,
        cancelled_pending_calls,
        .turn,
    );
}

/// Persists a turn the person cancelled while `origin` ran, such as its
/// compaction, with the reply text it showed.
pub fn persistCancelledTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: []const u8,
    origin: types.CancellationOrigin,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
) !void {
    return persistInterruptedTurnWithPresentation(
        hooks,
        finalization,
        job,
        partial_assistant,
        null,
        completed_tool_names,
        persisted,
        trace_ctx,
        current_turn_messages,
        retained_candidate,
        terminal_materializing,
        null,
        null,
        &.{},
        origin,
    );
}

pub fn persistInterruptedCommandTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: ?[]const u8,
    active_tool_call: ToolCall,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
    cancelled_command: ?types.CancelledCommandPresentation,
    cancelled_pending_calls: []const ToolCall,
) !void {
    return persistInterruptedTurnWithPresentation(
        hooks,
        finalization,
        job,
        partial_assistant,
        active_tool_call,
        completed_tool_names,
        persisted,
        trace_ctx,
        current_turn_messages,
        retained_candidate,
        terminal_materializing,
        cancelled_command,
        null,
        cancelled_pending_calls,
        .turn,
    );
}

/// Persists a turn cancelled while its `subagent` wait `active_tool_call`
/// waited, with the subagents its row named, so a resume shows the row
/// (D102).
pub fn persistInterruptedWaitTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: ?[]const u8,
    active_tool_call: ToolCall,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
    cancelled_wait: types.CancelledWaitPresentation,
    cancelled_pending_calls: []const ToolCall,
) !void {
    return persistInterruptedTurnWithPresentation(
        hooks,
        finalization,
        job,
        partial_assistant,
        active_tool_call,
        completed_tool_names,
        persisted,
        trace_ctx,
        current_turn_messages,
        retained_candidate,
        terminal_materializing,
        null,
        cancelled_wait,
        cancelled_pending_calls,
        .turn,
    );
}

/// What the person's cancel of this turn decided its "Cancelled" line asks,
/// so the saved turn shows the same line on resume.
fn cancelQuestion(hooks: *const AgentRuntimeDeps, finalization: *const TurnFinalizationGuard) types.CancelQuestion {
    // libfx's kernel leaves `cancel_question` null (`src/acp/prompt.zig`).
    if (comptime build_options.libfx_kernel) return .ask;
    const decided = hooks.cancel_question orelse return .ask;
    return decided(hooks.ctx, finalization.turn_id);
}

fn dupePendingCancelledCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    active_tool_call: ?ToolCall,
) ![]ToolCall {
    if (calls.len == 0) return &.{};
    var out: std.ArrayList(ToolCall) = .empty;
    errdefer {
        for (out.items) |call| types.freeToolCall(alloc, call);
        out.deinit(alloc);
    }
    for (calls) |call| {
        if (call.provenance == .provider_executed and call.provider_result != null) continue;
        if (active_tool_call) |active| if (std.mem.eql(u8, active.id, call.id)) continue;
        try out.append(alloc, try execution_memory_helpers.dupePersistedToolCall(alloc, call));
    }
    if (out.items.len == 0) {
        out.deinit(alloc);
        return &.{};
    }
    return out.toOwnedSlice(alloc);
}

fn persistInterruptedTurnWithPresentation(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: ?[]const u8,
    given_active_call: ?ToolCall,
    completed_tool_names: [][]u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    given_turn_messages: []const types.ChatMessage,
    retained_candidate: ?[]const u8,
    terminal_materializing: *bool,
    cancelled_command: ?types.CancelledCommandPresentation,
    cancelled_wait: ?types.CancelledWaitPresentation,
    cancelled_pending_calls: []const ToolCall,
    cancellation_origin: types.CancellationOrigin,
) !void {
    if (persisted.*) return;
    const carried = if (comptime experiment_build.early_start_built) try finalization.carryEarly() else null;
    const current_turn_messages = carried orelse given_turn_messages;
    const active_tool_call: ?ToolCall = if (given_active_call) |call| (if (comptime experiment_build.early_start_built) (if (carried != null and runtime_execution_memory.hasToolResultForCall(current_turn_messages, call.id)) null else call) else call) else null;

    const durable_active_tool_call = if (active_tool_call) |call|
        try execution_memory_helpers.dupePersistedToolCall(
            std.heap.c_allocator,
            call,
        )
    else
        null;
    defer if (durable_active_tool_call) |call| {
        types.freeToolCall(std.heap.c_allocator, call);
    };
    const durable_pending_calls = try dupePendingCancelledCalls(
        std.heap.c_allocator,
        cancelled_pending_calls,
        active_tool_call,
    );
    defer types.freeToolCallSlice(std.heap.c_allocator, durable_pending_calls);
    var full_execution = try runtime_execution_memory.buildInterruptedExecutionMemory(
        std.heap.c_allocator,
        current_turn_messages,
        active_tool_call,
    );
    defer types.freeExecutionMemory(std.heap.c_allocator, full_execution);
    var effective_partial_assistant: ?[]const u8 = if (runtime_execution_memory.interruptedStepPersistedAssistant(
        current_turn_messages,
        active_tool_call,
        partial_assistant,
    )) null else partial_assistant;
    var projection_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer projection_arena.deinit();
    if (comptime !build_options.libfx) {
        if (finalization.hasRecordedSearches()) {
            const folded = try finalization.foldRecordedSearches(std.heap.c_allocator, &full_execution, full_execution);
            if (folded.consumed_prefix.len > 0) if (effective_partial_assistant) |partial| {
                if (std.mem.startsWith(u8, partial, folded.consumed_prefix)) {
                    effective_partial_assistant = if (partial.len == folded.consumed_prefix.len) null else partial[folded.consumed_prefix.len..];
                }
            };
        }
    }
    const execution = try finalization.persistedExecution(projection_arena.allocator(), full_execution);
    terminal_materializing.* = true;

    const handed_off = if (hooks.turn_handed_off) |check|
        active_tool_call == null and check(hooks.ctx, finalization.turn_id)
    else
        false;
    if (retained_candidate) |candidate| {
        const assistant = try runtime_finalization.stopTerminalText(
            std.heap.c_allocator,
            candidate,
            effective_partial_assistant,
        );
        defer if (assistant.presentation) |text| std.heap.c_allocator.free(text);
        const turn: HistoryTurn = .{ .interrupted = .{
            .user = .{ .text = job.prompt, .images = job.images, .work_id = job.work_id, .author = job.author, .input_id = job.input_id },
            .assistant = @constCast(assistant.history),
            .tool_call = durable_active_tool_call,
            .completed_tool_names = completed_tool_names,
            .execution = execution,
            .cancelled_command = cancelled_command,
            .cancelled_wait = cancelled_wait,
            .cancelled_pending_calls = durable_pending_calls,
            .steering_handoff = handed_off,
            .cancellation_origin = cancellation_origin,
            .cancel_question = cancelQuestion(hooks, finalization),
            .saved_execution = finalization.savedExecution(full_execution),
        } };
        const finished = try types.dupeFinishedPrompt(
            std.heap.c_allocator,
            .{
                .turn = turn,
                .presentation_text = assistant.presentation,
            },
        );

        persisted.* = true;
        var propagation_error: ?anyerror = null;
        hooks.propagate_history_turn(hooks.ctx, turn) catch |err| {
            propagation_error = err;
        };
        try traceInterruptedPersistence(
            std.heap.c_allocator,
            job,
            assistant.history,
            active_tool_call,
            completed_tool_names,
            trace_ctx,
        );
        try finalization.finish(.interrupted, null, finished);
        debug_trace.eventf(
            "interrupt",
            "finish_event_emitted",
            trace_ctx,
            "outcome_kind=interrupted",
            .{},
        );
        if (propagation_error) |err| return err;
        return;
    }

    persisted.* = true;
    const turn: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = job.prompt, .images = job.images, .work_id = job.work_id, .author = job.author, .input_id = job.input_id },
        .assistant = if (effective_partial_assistant) |text| if (text.len > 0) @constCast(text) else null else null,
        .tool_call = durable_active_tool_call,
        .completed_tool_names = completed_tool_names,
        .execution = execution,
        .cancelled_command = cancelled_command,
        .cancelled_wait = cancelled_wait,
        .cancelled_pending_calls = durable_pending_calls,
        .steering_handoff = handed_off,
        .cancellation_origin = cancellation_origin,
        .cancel_question = cancelQuestion(hooks, finalization),
        .saved_execution = finalization.savedExecution(full_execution),
    } };

    var propagation_error: ?anyerror = null;
    hooks.propagate_history_turn(hooks.ctx, turn) catch |err| {
        propagation_error = err;
    };
    try traceInterruptedPersistence(
        std.heap.c_allocator,
        job,
        partial_assistant,
        active_tool_call,
        completed_tool_names,
        trace_ctx,
    );
    try finalization.finish(.interrupted, null, .{
        .turn = try types.dupeHistoryTurn(std.heap.c_allocator, turn),
    });
    debug_trace.eventf("interrupt", "finish_event_emitted", trace_ctx, "outcome_kind=interrupted", .{});
    if (propagation_error) |err| return err;
}

pub fn persistFailedPartialTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: QueuedPrompt,
    partial_assistant: []const u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    terminal_materializing: *bool,
) !void {
    if (partial_assistant.len == 0) return;
    try persistFailedTurnOnce(hooks, finalization, &job, partial_assistant, persisted, trace_ctx, current_turn_messages, terminal_materializing);
}

/// Saves the turn as interrupted with a failed terminal reason, with or
/// without partial text, and with the user's message and the turn's steps so
/// far, so no launch finds it open. A turn that failed before the model wrote
/// anything saves none; the crash-loop guard saves the text its earlier run
/// wrote, as a cancel before the first step does.
pub fn persistFailedTurnOnce(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: []const u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    current_turn_messages: []const types.ChatMessage,
    terminal_materializing: *bool,
) !void {
    if (persisted.*) return;

    const full_execution = try runtime_execution_memory.buildInterruptedExecutionMemory(
        std.heap.c_allocator,
        (if (comptime experiment_build.early_start_built) try finalization.carryEarly() else null) orelse current_turn_messages,
        null,
    );
    defer types.freeExecutionMemory(std.heap.c_allocator, full_execution);
    try persistFailedTurn(
        hooks,
        finalization,
        job,
        partial_assistant,
        persisted,
        trace_ctx,
        full_execution,
        terminal_materializing,
    );
}

/// Borrows `full_execution`; the caller keeps ownership.
fn persistFailedTurn(
    hooks: *const AgentRuntimeDeps,
    finalization: *TurnFinalizationGuard,
    job: *const QueuedPrompt,
    partial_assistant: []const u8,
    persisted: *bool,
    trace_ctx: TraceContext,
    full_execution: types.ExecutionMemory,
    terminal_materializing: *bool,
) !void {
    var projection_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer projection_arena.deinit();
    const execution = try finalization.persistedExecution(projection_arena.allocator(), full_execution);
    terminal_materializing.* = true;

    const turn: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = job.prompt, .images = job.images, .work_id = job.work_id, .author = job.author, .input_id = job.input_id },
        .assistant = if (std.mem.trim(u8, partial_assistant, " \t\r\n").len > 0) @constCast(partial_assistant) else null,
        .execution = execution,
        .terminal_reason = .failed,
        .saved_execution = finalization.savedExecution(full_execution),
    } };
    const finished = try types.dupeFinishedPrompt(
        std.heap.c_allocator,
        .{
            .turn = turn,
        },
    );

    persisted.* = true;
    var propagation_error: ?anyerror = null;
    hooks.propagate_history_turn(hooks.ctx, turn) catch |err| {
        propagation_error = err;
    };
    debug_trace.eventf(
        "gateway",
        "stream_failure_history_persisted",
        trace_ctx,
        "prompt_bytes={d} partial_assistant_bytes={d}",
        .{ job.prompt.len, partial_assistant.len },
    );
    try finalization.finish(.failed, null, finished);
    debug_trace.eventf(
        "gateway",
        "stream_failure_finish_event_emitted",
        trace_ctx,
        "outcome_kind=failed",
        .{},
    );
    if (propagation_error) |err| return err;
}

fn traceInterruptedPersistence(
    alloc: Allocator,
    job: *const QueuedPrompt,
    partial_assistant: ?[]const u8,
    active_tool_call: ?ToolCall,
    completed_tool_names: [][]u8,
    trace_ctx: TraceContext,
) !void {
    if (!debug_trace.isScopeEnabled("agent") and !debug_trace.isScopeEnabled("interrupt")) return;
    const completed_tool_names_text = try runtime_telemetry.formatCompletedToolNamesCompact(alloc, completed_tool_names);
    defer alloc.free(completed_tool_names_text);
    debug_trace.logf("agent", "interrupted marker persisted prompt_bytes={d} partial_assistant_bytes={d} active_tool={s} completed_tool_count={d} completed_tool_names={s}", .{
        job.prompt.len,
        if (partial_assistant) |text| text.len else 0,
        if (active_tool_call != null) "true" else "false",
        completed_tool_names.len,
        completed_tool_names_text,
    });
    debug_trace.eventf("interrupt", "interrupted_history_persisted", trace_ctx, "prompt_bytes={d} partial_assistant_bytes={d} active_tool_known={s} completed_tool_count={d} completed_tool_names={s}", .{
        job.prompt.len,
        if (partial_assistant) |text| text.len else 0,
        if (active_tool_call != null) "true" else "false",
        completed_tool_names.len,
        completed_tool_names_text,
    });
    debug_trace.eventf("interrupt", "interrupt_persisted", trace_ctx, "prompt_bytes={d} partial_assistant_bytes={d} active_tool={s} completed_tool_count={d} completed_tool_names={s} active_tool_reason={s}", .{
        job.prompt.len,
        if (partial_assistant) |text| text.len else 0,
        if (active_tool_call != null) "true" else "false",
        completed_tool_names.len,
        completed_tool_names_text,
        interruptPersistenceReason(partial_assistant, active_tool_call, completed_tool_names),
    });
    if (active_tool_call) |tool_call| {
        debug_trace.logf("agent", "aborted tool output persisted call_id={s} name={s}", .{ tool_call.id, tool_call.name });
        debug_trace.eventf("interrupt", "aborted_tool_persisted", trace_ctx, "call_id={s} name={s}", .{ tool_call.id, tool_call.name });
    }
}

pub fn recordCompletedToolName(arena: Allocator, completed_tool_names: *std.ArrayList([]u8), name: []const u8) !void {
    try completed_tool_names.append(arena, try arena.dupe(u8, name));
}

pub fn countInterruptedHistory(history: []const HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| {
        if (turn == .interrupted) count += 1;
    }
    return count;
}

pub fn countPartialTextInterruptedClosures(history: []const HistoryTurn) usize {
    var count: usize = 0;
    for (history) |turn| {
        const entry = switch (turn) {
            .interrupted => |value| value,
            else => continue,
        };
        if (entry.tool_call != null) continue;
        if (entry.completed_tool_names.len > 0) continue;
        if (entry.assistant) |assistant| {
            if (assistant.len > 0) count += 1;
        }
    }
    return count;
}

fn interruptPersistenceReason(partial_assistant: ?[]const u8, active_tool_call: ?ToolCall, completed_tool_names: []const []u8) []const u8 {
    if (active_tool_call != null) return "active_tool_call_present";
    if (completed_tool_names.len > 0) return "completed_tools_present";
    if (partial_assistant) |text| {
        if (text.len > 0) return "partial_assistant_only";
    }
    return "no_assistant_output";
}

test "eb03: persistInterruptedTurnOnce and persistFailedPartialTurnOnce carry job.input_id to UserTurn.input_id" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    const deps = fake.deps();

    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 1,
        .input_id = 91,
        .prompt = @constCast("interrupted prompt"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    const lc = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp");

    // 1. retained_candidate branch
    {
        var guard = TurnFinalizationGuard.init(&deps, 1, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistInterruptedTurnOnce(&deps, &guard, job, "partial", null, &.{}, &persisted, .{}, &.{}, "candidate", &materializing);
    }
    // 2. fallback branch (no retained_candidate)
    {
        var guard = TurnFinalizationGuard.init(&deps, 2, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistInterruptedTurnOnce(&deps, &guard, job, "partial", null, &.{}, &persisted, .{}, &.{}, null, &materializing);
    }
    // 3. persistFailedPartialTurnOnce
    {
        var guard = TurnFinalizationGuard.init(&deps, 3, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistFailedPartialTurnOnce(&deps, &guard, job, "partial", &persisted, .{}, &.{}, &materializing);
    }

    try std.testing.expectEqual(@as(usize, 3), fake.history_turns.items.len);
    for (fake.history_turns.items) |turn| {
        try std.testing.expectEqual(@as(?u64, 91), turn.interrupted.user.input_id);
    }
    try std.testing.expectEqual(@as(usize, 3), fake.finish_event_count);
    try std.testing.expectEqual(@as(?u64, 91), fake.finish_user_input_id);
}

test "traceInterruptedPersistence skips formatting when off or filtered and gates agent vs interrupt" {
    const io_mod = @import("../../shared/io.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const filtered_path = try std.Io.Dir.path.join(alloc, &.{ root, "filtered.log" });
    defer alloc.free(filtered_path);
    const agent_path = try std.Io.Dir.path.join(alloc, &.{ root, "agent.log" });
    defer alloc.free(agent_path);
    const interrupt_path = try std.Io.Dir.path.join(alloc, &.{ root, "interrupt.log" });
    defer alloc.free(interrupt_path);

    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 4,
        .input_id = 12,
        .prompt = @constCast("interrupted prompt"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    var tool_name = "shell".*;
    var completed_names = [_][]u8{&tool_name};
    const active_tool: ToolCall = .{
        .id = @constCast("call_1"),
        .name = @constCast("read_file"),
        .arguments_json = @constCast("{}"),
    };
    const ctx: TraceContext = .{ .turn_id = 4, .step_id = 1 };

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();

    // Off: skips formatting allocation.
    try traceInterruptedPersistence(std.testing.failing_allocator, &job, "partial", active_tool, &completed_names, ctx);

    // Unrelated scope: skips formatting allocation and writes nothing.
    try debug_trace.configureForTestWithScopes(alloc, filtered_path, "mcp");
    try traceInterruptedPersistence(std.testing.failing_allocator, &job, "partial", active_tool, &completed_names, ctx);
    debug_trace.shutdown();
    const filtered_trace = try tmp.dir.readFileAlloc(std.testing.io, "filtered.log", alloc, .limited(1 << 16));
    defer alloc.free(filtered_trace);
    try std.testing.expectEqualStrings("", filtered_trace);

    // agent only: emits [agent] lines and zero [interrupt] lines.
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, agent_path, "agent");
    try traceInterruptedPersistence(alloc, &job, "partial", active_tool, &completed_names, ctx);
    debug_trace.shutdown();
    const agent_trace = try tmp.dir.readFileAlloc(std.testing.io, "agent.log", alloc, .limited(1 << 16));
    defer alloc.free(agent_trace);
    try std.testing.expect(std.mem.find(u8, agent_trace, "[agent] interrupted marker persisted ") != null);
    try std.testing.expect(std.mem.find(u8, agent_trace, "[agent] aborted tool output persisted call_id=call_1 name=read_file") != null);
    try std.testing.expect(std.mem.find(u8, agent_trace, "[interrupt]") == null);

    // interrupt only: emits [interrupt] lines and zero [agent] lines.
    debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, interrupt_path, "interrupt");
    try traceInterruptedPersistence(alloc, &job, "partial", active_tool, &completed_names, ctx);
    debug_trace.shutdown();
    const interrupt_trace = try tmp.dir.readFileAlloc(std.testing.io, "interrupt.log", alloc, .limited(1 << 16));
    defer alloc.free(interrupt_trace);
    try std.testing.expect(std.mem.find(u8, interrupt_trace, "[interrupt] event=interrupted_history_persisted ") != null);
    try std.testing.expect(std.mem.find(u8, interrupt_trace, "[interrupt] event=interrupt_persisted ") != null);
    try std.testing.expect(std.mem.find(u8, interrupt_trace, "[interrupt] event=aborted_tool_persisted ") != null);
    try std.testing.expect(std.mem.find(u8, interrupt_trace, "[agent]") == null);
}

test "mid-step cancel does not duplicate step prose onto interrupted.assistant when sibling calls completed" {
    const support = @import("tests/support.zig");
    const alloc = std.testing.allocator;
    var fake = support.FakeAgentRuntimeDeps.init(alloc);
    defer fake.deinit();
    const deps = fake.deps();

    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 1,
        .prompt = @constCast("run mixed cancel"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    const lc = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp");

    const c1: ToolCall = .{ .id = @constCast("c1"), .name = @constCast("shell"), .arguments_json = @constCast("{\"action\":\"run\",\"command\":\"echo ok\"}") };
    const c2: ToolCall = .{ .id = @constCast("c2"), .name = @constCast("shell"), .arguments_json = @constCast("{\"action\":\"run\",\"command\":\"false\"}") };
    const c3: ToolCall = .{ .id = @constCast("c3"), .name = @constCast("shell"), .arguments_json = @constCast("{\"action\":\"run\",\"command\":\"sleep 8\"}") };
    const step_calls = [_]ToolCall{ c1, c2, c3 };

    // 1. Sibling calls c1 and c2 completed; cancelling c3 must not duplicate "Mixed cancel.".
    {
        const messages = [_]types.ChatMessage{
            .{ .role = .assistant, .content = "Mixed cancel.", .tool_calls = &step_calls },
            .{ .role = .tool, .tool_call_id = "c1", .tool_name = "shell", .content = "ok", .tool_result_status = .success },
            .{ .role = .tool, .tool_call_id = "c2", .tool_name = "shell", .content = "exit 1", .tool_result_status = .failure },
        };
        var guard = TurnFinalizationGuard.init(&deps, 1, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistInterruptedTurnOnce(&deps, &guard, job, "Mixed cancel.", c3, &.{}, &persisted, .{}, &messages, null, &materializing);
        const turn = fake.history_turns.items[0].interrupted;
        try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
        try std.testing.expectEqualStrings("Mixed cancel.", turn.execution.tool_steps[0].assistant.?);
        try std.testing.expect(turn.assistant == null);
    }

    // 2. First call cancelled with zero completed siblings: prose stays on interrupted.assistant.
    {
        const messages = [_]types.ChatMessage{
            .{ .role = .assistant, .content = "Starting.", .tool_calls = &.{c3} },
        };
        var guard = TurnFinalizationGuard.init(&deps, 2, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistInterruptedTurnOnce(&deps, &guard, job, "Starting.", c3, &.{}, &persisted, .{}, &messages, null, &materializing);
        const turn = fake.history_turns.items[1].interrupted;
        try std.testing.expectEqual(@as(usize, 0), turn.execution.tool_steps.len);
        try std.testing.expectEqualStrings("Starting.", turn.assistant.?);
    }

    // 3. Step 0 completed with prose; Step 1 cancelled on its first call keeps Step 1's prose.
    {
        const messages = [_]types.ChatMessage{
            .{ .role = .assistant, .content = "Step 0.", .tool_calls = &.{c1} },
            .{ .role = .tool, .tool_call_id = "c1", .tool_name = "shell", .content = "ok", .tool_result_status = .success },
            .{ .role = .assistant, .content = "Step 1.", .tool_calls = &.{c3} },
        };
        var guard = TurnFinalizationGuard.init(&deps, 3, lc);
        defer guard.deinit();
        var persisted = false;
        var materializing = false;
        try persistInterruptedTurnOnce(&deps, &guard, job, "Step 1.", c3, &.{}, &persisted, .{}, &messages, null, &materializing);
        const turn = fake.history_turns.items[2].interrupted;
        try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
        try std.testing.expectEqualStrings("Step 0.", turn.execution.tool_steps[0].assistant.?);
        try std.testing.expectEqualStrings("Step 1.", turn.assistant.?);
    }
}

test "recorded provider searches fold once across cancel, compaction, retained candidate, handoff, and command interruption" {
    const support = @import("tests/support.zig");
    const json_depth = @import("../../shared/json_depth.zig");
    const alloc = std.testing.allocator;
    const job: QueuedPrompt = .{
        .author = .user,
        .turn_id = 1,
        .prompt = @constCast("search and run"),
        .images = &.{},
        .model = @constCast("model"),
        .api_key = @constCast("key"),
        .permission_mode = .auto,
        .history = &.{},
        .grants = &.{},
    };
    const lc = support.testLifecycleContext(lifecycle_hooks.RuntimeView.empty(), alloc, "/tmp");

    // 1. Over-depth arguments clamp to "{}" / .malformed_json; duplicate call_id is skipped;
    //    uncommitted preparation frees cleanly; noteEmittedAssistants clears prefixes.
    {
        var fake = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake.deinit();
        const deps = fake.deps();
        var guard = TurnFinalizationGuard.init(&deps, 1, lc);
        guard.lease_allocator = alloc;
        defer guard.deinit();

        const depth = json_depth.stringify_max_depth + 4;
        const deep_args = try alloc.alloc(u8, depth * 2);
        defer alloc.free(deep_args);
        @memset(deep_args[0..depth], '[');
        @memset(deep_args[depth..], ']');
        const e1: ToolCall = .{
            .id = "s1",
            .name = "exa_search",
            .arguments_json = deep_args,
            .provider_result = "Tool exa_search failed: rate_limited",
            .provenance = .provider_executed,
        };
        var discarded = (try guard.prepareRecordedSearch(e1, "Discarded")).?;
        discarded.deinit(alloc);
        try std.testing.expect(!guard.hasRecordedSearches());

        var p1 = (try guard.prepareRecordedSearch(e1, "Checking")).?;
        guard.commitRecordedSearch(&p1);
        try std.testing.expect((try guard.prepareRecordedSearch(e1, "Dup")) == null);

        // Emitting one assistant clears "Checking" so e2 keeps its own identical prefix.
        var one_step = [_]types.ToolExecutionStep{.{ .assistant = @constCast("Checking") }};
        guard.noteEmittedAssistants(.{ .tool_steps = &one_step });
        const e2: ToolCall = .{
            .id = "s2",
            .name = "exa_search",
            .arguments_json = "{\"q\":\"ok\"}",
            .provider_result = "{\"results\":[\"hit\"]}",
            .provenance = .provider_executed,
        };
        var p2 = (try guard.prepareRecordedSearch(e2, "Checking")).?;
        guard.commitRecordedSearch(&p2);

        var persisted = false;
        var materializing = false;
        try persistCancelledTurnOnce(&deps, &guard, &job, "Checking tail", .compaction, &.{}, &persisted, .{}, &.{}, null, &materializing);
        const turn = fake.history_turns.items[0].interrupted;
        try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
        const saved_e1 = turn.execution.tool_steps[0];
        try std.testing.expect(saved_e1.assistant == null);
        try std.testing.expectEqualStrings("{}", saved_e1.tool_calls[0].arguments_json);
        try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, saved_e1.tool_calls[0].argument_integrity);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, saved_e1.tool_results[0].status);
        const saved_e2 = turn.execution.tool_steps[1];
        try std.testing.expectEqualStrings("Checking", saved_e2.assistant.?);
        try std.testing.expectEqual(types.PersistedToolStatus.success, saved_e2.tool_results[0].status);
        try std.testing.expectEqualStrings(" tail", turn.assistant.?);
    }

    // 2. retained_candidate trims consumed prefix and hook:explicit_cancel fires strictly once.
    {
        var fake = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake.deinit();
        fake.steering_detached_explicit_cancel = true;
        const deps = fake.deps();
        var guard = TurnFinalizationGuard.init(&deps, 2, lc);
        guard.lease_allocator = alloc;
        defer guard.deinit();
        const e1: ToolCall = .{
            .id = "s1",
            .name = "exa_search",
            .arguments_json = "{\"q\":\"a\"}",
            .provider_result = "{\"results\":[\"ok\"]}",
            .provenance = .provider_executed,
        };
        var p1 = (try guard.prepareRecordedSearch(e1, "Intro.")).?;
        guard.commitRecordedSearch(&p1);
        var persisted = false;
        var materializing = false;
        try persistCancelledTurnOnce(&deps, &guard, &job, "Intro.Tail", .turn, &.{}, &persisted, .{}, &.{}, "Earlier.", &materializing);
        const turn = fake.history_turns.items[0].interrupted;
        try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
        try std.testing.expectEqualStrings("Intro.", turn.execution.tool_steps[0].assistant.?);
        try std.testing.expect(std.mem.find(u8, turn.assistant.?, "Tail") != null);
        try std.testing.expect(std.mem.find(u8, turn.assistant.?, "Intro.") == null);
        var explicit_calls: usize = 0;
        for (fake.log.items) |entry| {
            if (std.mem.eql(u8, entry, "hook:explicit_cancel")) explicit_calls += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), explicit_calls);
    }

    // 3. Steering handoff and mid-command cancel both keep e1, deduplicated when already represented.
    {
        var fake = support.FakeAgentRuntimeDeps.init(alloc);
        defer fake.deinit();
        fake.steering_handoff = true;
        fake.steering_take_at = 0;
        const deps = fake.deps();
        const e1: ToolCall = .{
            .id = "s1",
            .name = "exa_search",
            .arguments_json = "{\"q\":\"cmd\"}",
            .provider_result = "{\"results\":[\"hit\"]}",
            .provenance = .provider_executed,
        };
        const sh: ToolCall = .{ .id = "sh1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"sleep 9\"}" };

        // Handoff without e1 in messages folds e1 once.
        {
            var guard = TurnFinalizationGuard.init(&deps, 3, lc);
            guard.lease_allocator = alloc;
            defer guard.deinit();
            var p1 = (try guard.prepareRecordedSearch(e1, null)).?;
            guard.commitRecordedSearch(&p1);
            var persisted = false;
            var materializing = false;
            try persistInterruptedTurnOnce(&deps, &guard, job, null, null, &.{}, &persisted, .{}, &.{}, null, &materializing);
            const turn = fake.history_turns.items[0].interrupted;
            try std.testing.expect(turn.steering_handoff);
            try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
        }

        // Command cancelled with [shell, e1] (e1 not yet appended to messages) folds e1 once.
        {
            var guard = TurnFinalizationGuard.init(&deps, 4, lc);
            guard.lease_allocator = alloc;
            defer guard.deinit();
            var p1 = (try guard.prepareRecordedSearch(e1, "Run")).?;
            guard.commitRecordedSearch(&p1);
            const calls = [_]ToolCall{ sh, e1 };
            const messages = [_]types.ChatMessage{.{ .role = .assistant, .content = "Run", .tool_calls = &calls }};
            var persisted = false;
            var materializing = false;
            try persistInterruptedCommandTurnOnce(&deps, &guard, &job, "Run", sh, &.{}, &persisted, .{}, &messages, null, &materializing, null, &.{e1});
            const turn = fake.history_turns.items[1].interrupted;
            try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
            try std.testing.expectEqualStrings("s1", turn.execution.tool_steps[0].tool_calls[0].id);
            try std.testing.expectEqual(@as(usize, 0), turn.cancelled_pending_calls.len);
            try std.testing.expect(turn.assistant == null);
        }

        // Command cancelled with [e1, shell] (e1 already has a tool result) does not duplicate e1.
        {
            var guard = TurnFinalizationGuard.init(&deps, 5, lc);
            guard.lease_allocator = alloc;
            defer guard.deinit();
            var p1 = (try guard.prepareRecordedSearch(e1, "Run")).?;
            guard.commitRecordedSearch(&p1);
            const calls = [_]ToolCall{ e1, sh };
            const messages = [_]types.ChatMessage{
                .{ .role = .assistant, .content = "Run", .tool_calls = &calls },
                .{ .role = .tool, .tool_call_id = "s1", .tool_name = "exa_search", .content = "{\"results\":[\"hit\"]}", .tool_result_status = .success },
            };
            var persisted = false;
            var materializing = false;
            try persistInterruptedCommandTurnOnce(&deps, &guard, &job, "Run", sh, &.{}, &persisted, .{}, &messages, null, &materializing, null, &.{});
            const turn = fake.history_turns.items[2].interrupted;
            try std.testing.expectEqual(@as(usize, 1), turn.execution.tool_steps.len);
            try std.testing.expectEqualStrings("s1", turn.execution.tool_steps[0].tool_calls[0].id);
        }

        // Mixed-batch cancels [read_file, shell, e1] and [e1, shell, e2] clear stale prefixes
        // already persisted on step 0 instead of duplicating prose onto step 1.
        {
            const rf: ToolCall = .{ .id = "rf1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" };
            var guard = TurnFinalizationGuard.init(&deps, 6, lc);
            guard.lease_allocator = alloc;
            defer guard.deinit();
            var p1 = (try guard.prepareRecordedSearch(e1, "Run")).?;
            guard.commitRecordedSearch(&p1);
            const calls = [_]ToolCall{ rf, sh, e1 };
            const messages = [_]types.ChatMessage{
                .{ .role = .assistant, .content = "Run", .tool_calls = &calls },
                .{ .role = .tool, .tool_call_id = "rf1", .tool_name = "read_file", .content = "ok", .tool_result_status = .success },
            };
            var persisted = false;
            var materializing = false;
            try persistInterruptedCommandTurnOnce(&deps, &guard, &job, "Run", sh, &.{}, &persisted, .{}, &messages, null, &materializing, null, &.{e1});
            const turn = fake.history_turns.items[3].interrupted;
            try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
            try std.testing.expectEqualStrings("Run", turn.execution.tool_steps[0].assistant.?);
            try std.testing.expect(turn.execution.tool_steps[1].assistant == null);
            try std.testing.expectEqualStrings("s1", turn.execution.tool_steps[1].tool_calls[0].id);
            try std.testing.expect(turn.assistant == null);
        }
        {
            const e2: ToolCall = .{
                .id = "s2",
                .name = "exa_search",
                .arguments_json = "{\"q\":\"cmd2\"}",
                .provider_result = "{\"results\":[\"hit2\"]}",
                .provenance = .provider_executed,
            };
            var guard = TurnFinalizationGuard.init(&deps, 7, lc);
            guard.lease_allocator = alloc;
            defer guard.deinit();
            var p1 = (try guard.prepareRecordedSearch(e1, "Run")).?;
            guard.commitRecordedSearch(&p1);
            var p2 = (try guard.prepareRecordedSearch(e2, "Run more")).?;
            guard.commitRecordedSearch(&p2);
            const calls = [_]ToolCall{ e1, sh, e2 };
            const messages = [_]types.ChatMessage{
                .{ .role = .assistant, .content = "Run more", .tool_calls = &calls },
                .{ .role = .tool, .tool_call_id = "s1", .tool_name = "exa_search", .content = "{\"results\":[\"hit\"]}", .tool_result_status = .success },
            };
            var persisted = false;
            var materializing = false;
            try persistInterruptedCommandTurnOnce(&deps, &guard, &job, "Run more", sh, &.{}, &persisted, .{}, &messages, null, &materializing, null, &.{e2});
            const turn = fake.history_turns.items[4].interrupted;
            try std.testing.expectEqual(@as(usize, 2), turn.execution.tool_steps.len);
            try std.testing.expectEqualStrings("Run more", turn.execution.tool_steps[0].assistant.?);
            try std.testing.expect(turn.execution.tool_steps[1].assistant == null);
            try std.testing.expectEqualStrings("s2", turn.execution.tool_steps[1].tool_calls[0].id);
            try std.testing.expect(turn.assistant == null);
        }
    }
}
