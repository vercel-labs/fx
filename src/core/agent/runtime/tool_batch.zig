const std = @import("std");
const observation = @import("observation.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const text_utils = @import("../../shared/text_utils.zig");
const diff = @import("../../output/diff.zig");
const tool_dispatch = @import("../../tooling/tool_dispatch.zig");
const tool_result_errors = @import("../../tooling/tool_result_errors.zig");
const tool_result_limits = @import("../../tooling/tool_result_limits.zig");
const result_store = @import("../../session/result_store.zig");

const runtime_config = @import("config.zig");
const runtime_execution_memory = @import("execution_memory.zig");
const runtime_deps = @import("deps.zig");
const runtime_interruption = @import("interruption.zig");
const runtime_parallel_execution = @import("parallel_execution.zig");
const runtime_telemetry = @import("telemetry.zig");
const runtime_tool_admission = @import("tool_admission.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const runtime_tool_presentation = @import("tool_presentation.zig");
const runtime_user_hooks = @import("user_hooks.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;
const TraceContext = debug_trace.TraceContext;
const AgentRuntimeDeps = runtime_deps.AgentRuntimeDeps;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub const StepBatchState = struct {
    observer: ?*observation.Observer = null,
    step_error_count: usize = 0,
    step_total_count: usize = 0,
    /// Whether a write or edit in this step succeeded and changed a file.
    step_changed_files: bool = false,
    pending_user_suffix: std.ArrayList(ChatMessage) = .empty,
    /// What the step's tools told the model on their own, held until the step's
    /// results are in (`appendToolNotice`). Drained after `pending_user_suffix`.
    pending_notices: std.ArrayList(ChatMessage) = .empty,
    /// Turn-scoped identical-failure tracker owned by the orchestrator step
    /// loop. Null disables escalation (tests and non-turn callers).
    identical_failure_escalation: ?*runtime_tool_admission.IdenticalFailureEscalationState = null,
    max_tool_result_bytes: usize = tool_result_limits.default_max_tool_result_bytes,
    /// Set when a hook asked to end the turn; the turn ends after this step.
    stop_reason: ?[]const u8 = null,
    /// The turn's user hooks, which see each executed tool's result; null in tests and outside a turn.
    user_hooks: ?*runtime_user_hooks.TurnHooks = null,
};

const ToolResultAccounting = struct {
    increment_total: bool = true,
    increment_error: bool = false,
    record_completion: bool = false,
    status: ?types.PersistedToolStatus = null,
    /// The tool ran, so the user's post-tool hooks see this result.
    post_hook: bool = false,
    /// False for pre-execution rejections (such as validation failures) that
    /// keep their own hard-stop path and structured JSON error payloads.
    escalate: bool = true,
};

pub const denied_accounting: ToolResultAccounting = .{
    .increment_total = false,
    .increment_error = false,
    .post_hook = false,
    .status = .failure,
};

fn isEscalationEligible(
    call: ToolCall,
    failure_kind: runtime_tool_contracts.ToolFailureKind,
    cancelled: bool,
    safe_output: []const u8,
) bool {
    if (call.argument_integrity != .valid or call.provider_result != null or cancelled or failure_kind == .denied) return false;
    return !types.isDeferredToolOutput(safe_output) and tool_result_errors.toolPermissionDenialReason(safe_output) == null;
}

fn applyEscalationToMemory(arena: Allocator, tool_name: []const u8, max_bytes: usize, content: []const u8, suffix: []const u8, memory: *types.ToolResultMemory) Allocator.Error!void {
    if (memory.display_output) |display| memory.display_output = try std.mem.concat(arena, u8, &.{ display, suffix });
    if (!memory.truncated) {
        memory.output_handle = null;
        memory.preview = null;
        memory.output_bytes = content.len;
        memory.stored_output_bytes = content.len;
        return;
    }
    memory.output_bytes +|= suffix.len;
    const existing = memory.preview orelse return;
    const kept = text_utils.utf8PrefixByBytes(existing, result_store.summary_preview_bytes -| suffix.len);
    if (kept.len < existing.len and memory.view_cap_bytes == null) {
        const inline_cap = tool_result_limits.effectiveInlineCapForTool(tool_name, max_bytes);
        if (inline_cap > result_store.summary_preview_bytes) memory.view_cap_bytes = inline_cap;
    }
    memory.preview = try std.mem.concat(arena, u8, &.{ kept, suffix });
}

pub fn appendAssistantToolCallStep(
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    content: ?[]const u8,
    tool_calls: []const ToolCall,
    provider_replay: ?types.ProviderReplay,
) !void {
    try within_turn_suffix.append(arena, .{
        .role = .assistant,
        .content = content,
        .tool_calls = tool_calls,
        .provider_replay = provider_replay,
    });
}

/// The tool message that gives the model `content`, the result of
/// `tool_call`, the call that ran, which a toolbox run carries. Borrows
/// `content` and `memory`; allocates in `arena`.
pub fn toolResultMessage(
    arena: Allocator,
    tool_call: ToolCall,
    content: []const u8,
    memory: ?types.ToolResultMemory,
    status: types.PersistedToolStatus,
) !ChatMessage {
    return .{
        .role = .tool,
        .content = content,
        .tool_call_id = tool_call.id,
        .tool_name = tool_call.calledName(),
        .tool_result_status = status,
        .tool_result_memory = memory,
        .tool_result_created_at_ms = io_mod.milliTimestamp(),
        .user_answer = try types.isUserAnswer(arena, tool_call.name, status, content),
        .user_answer_source = try types.userAnswerSource(arena, tool_call.name, status, content, memory),
    };
}

pub fn appendToolResultContent(
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *StepBatchState,
    tool_call: ToolCall,
    model_output: []const u8,
    memory: ?types.ToolResultMemory,
    accounting: ToolResultAccounting,
) !void {
    if (accounting.increment_total) batch.step_total_count += 1;
    if (accounting.increment_error) batch.step_error_count += 1;
    var content = model_output;
    var result_memory = memory;
    var hook_replaced = false;
    const result_status: types.PersistedToolStatus = accounting.status orelse
        if (accounting.increment_error) .failure else .success;
    // A post-tool hook sees the tool's own output and may replace it, before escalation.
    if (accounting.post_hook) {
        if (batch.user_hooks) |hooks| {
            const applied = hooks.postToolResult(arena, batch, tool_call, model_output, result_status == .success);
            if (applied.replaced) {
                // The saved copy of the tool's output is dropped, so resume cannot send the original.
                debug_trace.logf("hooks", "post-tool hook replaced the output of {s}; its saved memory is dropped", .{tool_call.name});
                content = applied.output;
                result_memory = null;
                hook_replaced = true;
            }
        }
    }
    // Only well-formed calls escalate: malformed-argument rejections never
    // execute and already have their own hard-stop path. Escalation adds to the
    // final output, so a hook's replacement keeps the escalation text.
    var escalated = false;
    if (batch.identical_failure_escalation) |escalation| {
        if (accounting.increment_error and accounting.escalate) {
            if (isEscalationEligible(tool_call, .none, false, model_output)) {
                const failure_fingerprint = if (result_memory) |mem| mem.failureFingerprint() else null;
                const failure_count = try escalation.observe(
                    arena,
                    tool_call,
                    true,
                    failure_fingerprint,
                    if (hook_replaced) content else model_output,
                );
                if (failure_count >= 2) {
                    content = try runtime_tool_admission.appendIdenticalFailureEscalation(
                        arena,
                        content,
                        failure_count,
                    );
                    if (result_memory) |*mem| {
                        var suffix_buf: [tool_result_errors.identical_failure_escalation_max_bytes]u8 = undefined;
                        const suffix = tool_result_errors.formatIdenticalFailureEscalation(&suffix_buf, failure_count);
                        try applyEscalationToMemory(arena, tool_call.name, batch.max_tool_result_bytes, content, suffix, mem);
                    }
                    escalated = true;
                }
            }
        } else if (result_status == .success and tool_call.argument_integrity == .valid) {
            _ = try escalation.observe(arena, tool_call, false, null, "");
        }
    }
    try within_turn_suffix.append(arena, try toolResultMessage(arena, tool_call, content, result_memory, result_status));
    if (accounting.record_completion) {
        try runtime_interruption.recordCompletedToolName(arena, completed_tool_names, tool_call.name);
    }
    if (batch.observer) |observer| observer.emit(.{ .tool_result = .{
        .call = tool_call,
        .output = content,
        .status = result_status,
        .hook_replaced = hook_replaced,
        .escalated = escalated,
    } });
}

pub fn appendPermissionFeedback(
    arena: Allocator,
    batch: *StepBatchState,
    source_tool_call_id: []const u8,
    feedback: []const []const u8,
) !void {
    for (feedback) |text| {
        if (text.len == 0) continue;
        const owned = try arena.dupe(u8, text);
        try batch.pending_user_suffix.append(arena, .{
            .role = .user,
            .content = owned,
            .tool_call_id = source_tool_call_id,
            .permission_feedback = true,
        });
    }
}

/// Holds a notice a tool handed the model, such as Vision's when it could not
/// read an image, until every result of the step is in. It joins the turn as
/// fx's own message, `recovery_prompt`, so the saved turn keeps it. A saved turn
/// counts steering only at a step's boundary, after the step's results and
/// their permission feedback, so the notice waits for that boundary. Appended
/// right after its own result it would sit between two results, the save would
/// end the step there and drop the later results, and the next request would
/// put the notice after both. The notes the step's calls queue join before it
/// at the next step (`insertBoundaryNotes` in the orchestrator), as they do
/// before any steering. An empty notice says nothing, so none is held.
pub fn appendToolNotice(
    arena: Allocator,
    batch: *StepBatchState,
    notice: []const u8,
) !void {
    if (notice.len == 0) return;
    try batch.pending_notices.append(arena, .{
        .role = .user,
        // The tool's own text may be freed with its result before the step ends.
        .content = try arena.dupe(u8, notice),
        .recovery_prompt = true,
    });
}

/// Adds what the step held to the turn: the permission feedback of its calls,
/// then its tools' notices, the order a saved turn restores them in.
pub fn drainPendingUserSuffix(
    arena: Allocator,
    batch: *StepBatchState,
    within_turn_suffix: *std.ArrayList(ChatMessage),
) !void {
    try within_turn_suffix.appendSlice(arena, batch.pending_user_suffix.items);
    batch.pending_user_suffix.clearRetainingCapacity();
    try within_turn_suffix.appendSlice(arena, batch.pending_notices.items);
    batch.pending_notices.clearRetainingCapacity();
}

pub fn reserveCommittedFileBookkeeping(
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    tool_name: []const u8,
) ![]u8 {
    try within_turn_suffix.ensureUnusedCapacity(arena, 1);
    try completed_tool_names.ensureUnusedCapacity(arena, 1);
    return try arena.dupe(u8, tool_name);
}

/// Prepares one batch result: the model text, the plain display text, and the
/// retained memory. The caller owns no extra state; every slice lives in `arena`.
/// A sequential permission denial prepares its output here too, so it is bounded
/// and sanitized as a parallel one is.
pub fn prepareParallelResult(
    arena: Allocator,
    config: runtime_config.Config,
    max_tool_result_bytes: usize,
    call: ToolCall,
    execution: ToolExecutionResult,
) !result_store.PreparedResult {
    var prepared = try runtime_execution_memory.prepareToolExecutionOutput(arena, config, max_tool_result_bytes, call, execution, null);
    runtime_execution_memory.applyToolResultMemory(
        &prepared.memory,
        execution.tool_result_memory,
    );
    // ParallelBatchScope releases `parallel_run_arena` when the parallel group
    // exits, while history keeps `prepared.memory` on the turn arena. Transfer
    // attempt-owned slices into `arena` before that batch arena is freed.
    prepared.memory = try types.dupeToolResultMemory(arena, prepared.memory);
    try runtime_execution_memory.retainToolImages(arena, config, max_tool_result_bytes, call, &prepared);
    return prepared;
}

/// Prepares each precomputed result once, before the batch sends any live
/// update for it, so the update and the history show the same bounded text.
/// Entries stay null where the result comes from a run attempt, which
/// `assembleParallelToolResults` prepares later.
pub fn prepareParallelPrecomputed(
    arena: Allocator,
    config: runtime_config.Config,
    max_tool_result_bytes: usize,
    parallel_calls: []const ToolCall,
    precomputed_results: []const ?ToolExecutionResult,
) ![]?result_store.PreparedResult {
    const prepared = try arena.alloc(?result_store.PreparedResult, parallel_calls.len);
    for (parallel_calls, precomputed_results, prepared) |call, precomputed, *slot| {
        slot.* = if (precomputed) |execution| try prepareParallelResult(arena, config, max_tool_result_bytes, call, execution) else null;
    }
    return prepared;
}

pub fn assembleParallelToolResults(
    arena: Allocator,
    hooks: *const AgentRuntimeDeps,
    config: runtime_config.Config,
    max_tool_result_bytes: usize,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *StepBatchState,
    provisional_statuses: *runtime_tool_presentation.ProvisionalToolStatuses,
    provisional_alloc: Allocator,
    parallel_calls: []const ToolCall,
    precomputed_results: []const ?ToolExecutionResult,
    precomputed_prepared: []const ?result_store.PreparedResult,
    parallel_attempts: []const runtime_parallel_execution.ParallelToolAttempt,
    parallel_status_started: []const bool,
    parallel_status_terminalized: []const bool,
    turn_id: u64,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
) !?ToolCall {
    var parallel_result_index: usize = 0;
    var cancelled_call: ?ToolCall = null;
    for (parallel_calls, precomputed_results, 0..) |original_call, precomputed, original_index| {
        const execution = precomputed orelse blk: {
            const attempt = parallel_attempts[parallel_result_index];
            parallel_result_index += 1;
            switch (attempt) {
                .completed => |result| break :blk result.execution,
                .cancelled => {
                    if (cancelled_call == null) cancelled_call = original_call;
                    _ = try provisional_statuses.finishDeniedCall(
                        hooks,
                        provisional_alloc,
                        arena,
                        turn_id,
                        original_call,
                        parallel_status_started[original_index],
                        null,
                        "Cancelled",
                        advertised_dynamic_tool_names,
                    );
                    continue;
                },
            }
        };
        const prepared = if (precomputed_prepared[original_index]) |ready|
            ready
        else
            try prepareParallelResult(arena, config, max_tool_result_bytes, original_call, execution);
        const safe_tool_output = prepared.model_output;
        if (precomputed == null) {
            runtime_parallel_execution.reportInnerToolUsage(hooks, original_call.name, execution);
            _ = try provisional_statuses.finishExecutedCall(
                hooks,
                provisional_alloc,
                arena,
                turn_id,
                original_call,
                parallel_status_started[original_index],
                null,
                execution,
                safe_tool_output,
                prepared.memory,
                null,
                advertised_dynamic_tool_names,
            );
            debug_trace.eventf("tool", "after_tool_execution", step_ctx, "call_id={s} name={s} result_kind={s} model_output_bytes={d}", .{ original_call.id, original_call.name, runtime_telemetry.toolExecutionResultKind(execution), safe_tool_output.len });
            if (hooks.tool_activity_recorder) |recorder| {
                const phase: runtime_deps.ToolActivityPhase = if (execution.status == .success)
                    .succeeded
                else
                    .failed;
                recorder.record(original_call.id, original_call.name, phase) catch |err| {
                    debug_trace.eventf(
                        "subagent",
                        "tool_activity_projection_lag",
                        step_ctx,
                        "call_id={s} tool_name={s} phase={s} outcome={s}",
                        .{
                            original_call.id,
                            original_call.name,
                            @tagName(phase),
                            @errorName(err),
                        },
                    );
                };
            }
        } else if (original_call.argument_integrity != .valid) {
            _ = try provisional_statuses.finishExecutedCall(
                hooks,
                provisional_alloc,
                arena,
                turn_id,
                original_call,
                parallel_status_started[original_index],
                null,
                execution,
                safe_tool_output,
                prepared.memory,
                null,
                advertised_dynamic_tool_names,
            );
            debug_trace.eventf(
                "tool",
                "argument_integrity_rejected",
                step_ctx,
                "call_id={s} name={s} failure={s} provenance=fx_local",
                .{ original_call.id, original_call.name, @tagName(original_call.argument_integrity) },
            );
            try runtime_tool_admission.recordRejectedToolCall(
                hooks,
                arena,
                original_call,
                safe_tool_output,
                null,
                null,
                step_ctx,
            );
        } else if (!parallel_status_terminalized[original_index]) {
            _ = try provisional_statuses.finishExecutedCall(
                hooks,
                provisional_alloc,
                arena,
                turn_id,
                original_call,
                parallel_status_started[original_index],
                null,
                execution,
                safe_tool_output,
                prepared.memory,
                null,
                advertised_dynamic_tool_names,
            );
        }
        for (execution.context_notices) |notice| {
            try hooks.pushContextNotice(notice);
        }
        debug_trace.eventf("tool", "execution_result", step_ctx, "call_id={s} name={s} result_kind={s} model_output_bytes={d}", .{ original_call.id, original_call.name, runtime_telemetry.toolExecutionResultKind(execution), safe_tool_output.len });
        const is_denied = precomputed != null and
            (execution.failure_kind == .denied or tool_result_errors.toolPermissionDenialReason(safe_tool_output) != null);
        try appendToolResultContent(
            arena,
            within_turn_suffix,
            completed_tool_names,
            batch,
            original_call,
            safe_tool_output,
            prepared.memory,
            if (is_denied) denied_accounting else .{
                .increment_error = execution.status == .failure or tool_result_errors.isToolOutputError(safe_tool_output),
                .record_completion = execution.status == .success,
                .post_hook = precomputed == null,
                .status = runtime_execution_memory.persistedStatusForCurrentFxLocalResult(
                    execution.status,
                    safe_tool_output,
                ),
            },
        );
    }
    return cancelled_call;
}

pub fn processCommittedFileResult(
    hooks: *const AgentRuntimeDeps,
    presentation_allocator: Allocator,
    history_allocator: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *StepBatchState,
    tool_call: ToolCall,
    execution_call: ToolCall,
    execution: ToolExecutionResult,
    model_output: []const u8,
    result_memory: types.ToolResultMemory,
    committed_file_tool_name: []u8,
    status_started: bool,
    display_target: ?[]const u8,
    is_file_mutation: bool,
    turn_id: u64,
    advertised_dynamic_tool_names: []const []const u8,
    step_ctx: TraceContext,
) !void {
    if (!is_file_mutation) {
        return error.InvalidCommittedFileExecutionResult;
    }
    const handoff = execution.committed_file_handoff orelse unreachable;
    const committed_contract_degraded =
        execution.status != .success or
        !execution.tool_result_memory_prepared or
        execution.tool_result_memory == null or
        execution.diff_entry != null or
        execution.finish_turn;
    if (committed_contract_degraded) {
        debug_trace.eventf(
            "tool",
            "committed_result_contract_degraded",
            step_ctx,
            "call_id={s} name={s} status={s} memory={s} diff={s} finish_turn={s}",
            .{
                tool_call.id,
                tool_call.name,
                @tagName(execution.status),
                if (execution.tool_result_memory_prepared and
                    execution.tool_result_memory != null) "true" else "false",
                if (execution.diff_entry != null) "true" else "false",
                if (execution.finish_turn) "true" else "false",
            },
        );
        if (execution.diff_entry) |payload| {
            diff.freeDiffEntryPayload(std.heap.c_allocator, payload);
        }
    }

    var prepared_memory = result_memory;
    prepared_memory.committed_file_presentation = runtime_execution_memory.captureCommittedFilePresentation(
        history_allocator,
        presentation_allocator,
        handoff,
    ) catch |err| blk: {
        debug_trace.logf(
            "session",
            "committed file resume presentation unavailable call_id={s} err={s}",
            .{ tool_call.id, @errorName(err) },
        );
        break :blk null;
    };
    const result_status = runtime_execution_memory.persistedStatusForCurrentFxLocalResult(
        execution.status,
        model_output,
    );
    // A post-tool hook sees the committed file's result and may replace it. The file is
    // already written, so nothing before the append below may return an error.
    var content = model_output;
    var message_memory: ?types.ToolResultMemory = prepared_memory;
    var hook_replaced = false;
    if (batch.user_hooks) |user_hooks| {
        const applied = user_hooks.postToolResult(history_allocator, batch, tool_call, model_output, result_status == .success);
        if (applied.replaced) {
            hook_replaced = true;
            // The saved copy of the tool's output is dropped, so resume cannot send the original.
            debug_trace.logf("hooks", "post-tool hook replaced the output of {s}; its saved memory is dropped", .{tool_call.name});
            content = applied.output;
            message_memory = null;
        }
    }
    within_turn_suffix.appendAssumeCapacity(.{
        .role = .tool,
        .content = content,
        .tool_call_id = tool_call.id,
        .tool_name = tool_call.calledName(),
        .tool_result_status = result_status,
        .tool_result_memory = message_memory,
        .tool_result_created_at_ms = io_mod.milliTimestamp(),
    });
    if (batch.observer) |observer| observer.emit(.{ .tool_result = .{
        .call = tool_call,
        .output = content,
        .status = result_status,
        .hook_replaced = hook_replaced,
    } });
    debug_trace.eventf(
        "tool",
        "committed_result_appended",
        step_ctx,
        "call_id={s} name={s} model_output_bytes={d}",
        .{ tool_call.id, tool_call.name, model_output.len },
    );

    const publication = hooks.publish_committed_file_handoff(
        hooks.ctx,
        handoff,
    );
    debug_trace.eventf(
        "tool",
        "committed_secondary_publication",
        step_ctx,
        "call_id={s} name={s} diff={s} tracker={s}",
        .{
            tool_call.id,
            tool_call.name,
            @tagName(publication.diff),
            @tagName(publication.tracker),
        },
    );
    var reporting_degraded =
        publication.degraded() or committed_contract_degraded;
    runtime_tool_presentation.finishCommittedFileStatus(
        hooks,
        presentation_allocator,
        turn_id,
        execution_call,
        status_started,
        display_target,
        handoff.preview,
        handoff.tracker.raw_path,
        advertised_dynamic_tool_names,
    ) catch |err| {
        reporting_degraded = true;
        debug_trace.eventf(
            "tool",
            "committed_status_publication_failed",
            step_ctx,
            "call_id={s} name={s} err={s}",
            .{ tool_call.id, tool_call.name, @errorName(err) },
        );
    };
    if (execution.deferred_tool_completion) |deferred_completion| {
        if (hooks.publish_deferred_tool_completion) |publish_deferred| {
            const outcome = publish_deferred(
                hooks.ctx,
                deferred_completion,
            );
            if (outcome == .failed) reporting_degraded = true;
            debug_trace.eventf(
                "tool",
                "deferred_tool_completion_publication",
                step_ctx,
                "call_id={s} name={s} outcome={s}",
                .{ tool_call.id, tool_call.name, @tagName(outcome) },
            );
        } else {
            reporting_degraded = true;
            debug_trace.eventf(
                "tool",
                "deferred_tool_completion_publication",
                step_ctx,
                "call_id={s} name={s} outcome=missing_publisher",
                .{ tool_call.id, tool_call.name },
            );
        }
    }
    if (reporting_degraded) {
        hooks.pushWarningNotice("fx saved the file change, but could not report all of it.") catch |err| {
            debug_trace.eventf(
                "tool",
                "committed_reporting_warning_failed",
                step_ctx,
                "call_id={s} name={s} err={s}",
                .{ tool_call.id, tool_call.name, @errorName(err) },
            );
        };
    }

    debug_trace.eventf(
        "tool",
        "after_tool_execution",
        step_ctx,
        "call_id={s} name={s} result_kind=committed_file model_output_bytes={d}",
        .{ tool_call.id, tool_call.name, model_output.len },
    );
    debug_trace.eventf(
        "tool",
        "execution_result",
        step_ctx,
        "call_id={s} name={s} result_kind=committed_file model_output_bytes={d}",
        .{ tool_call.id, tool_call.name, model_output.len },
    );
    batch.step_total_count += 1;
    batch.step_changed_files = true;
    if (comptime @import("build_options").builtin_tools) if (execution.status == .success) {
        if (batch.identical_failure_escalation) |escalation| {
            escalation.resetShell();
            // The file edit is already committed; best-effort reset of its own counter.
            _ = escalation.observe(history_allocator, tool_call, false, null, "") catch |err| {
                debug_trace.eventf("tool", "escalation_reset_failed", step_ctx, "call_id={s} err={s}", .{ tool_call.id, @errorName(err) });
            };
        }
    };
    completed_tool_names.appendAssumeCapacity(committed_file_tool_name);
}

pub fn appendOrdinaryExecutedResult(
    tool_registry: tool_dispatch.Registry,
    arena: Allocator,
    within_turn_suffix: *std.ArrayList(ChatMessage),
    completed_tool_names: *std.ArrayList([]u8),
    batch: *StepBatchState,
    tool_call: ToolCall,
    model_output: []const u8,
    memory: types.ToolResultMemory,
    execution: ToolExecutionResult,
) !void {
    const activity = runtime_tool_presentation.activityKindForCall(tool_registry, tool_call);
    const is_write = activity == .write or activity == .edit;
    const failed = execution.status == .failure or tool_result_errors.isToolOutputError(model_output);
    if (is_write and !failed) {
        batch.step_changed_files = true;
        if (batch.identical_failure_escalation) |escalation| escalation.resetShell();
    }
    try appendToolResultContent(
        arena,
        within_turn_suffix,
        completed_tool_names,
        batch,
        tool_call,
        model_output,
        memory,
        .{
            .increment_error = failed,
            .record_completion = true,
            .status = runtime_execution_memory.persistedStatusForCurrentFxLocalResult(
                execution.status,
                model_output,
            ),
            .post_hook = true,
        },
    );
}

test "appendPermissionFeedback marks typed approval feedback" {
    const alloc = std.testing.allocator;
    var batch = StepBatchState{};
    defer {
        for (batch.pending_user_suffix.items) |message| {
            if (message.content) |text| alloc.free(@constCast(text));
        }
        batch.pending_user_suffix.deinit(alloc);
    }
    try appendPermissionFeedback(
        alloc,
        &batch,
        "call_permission",
        &.{ "", "read it after writing" },
    );

    try std.testing.expectEqual(@as(usize, 1), batch.pending_user_suffix.items.len);
    try std.testing.expect(batch.pending_user_suffix.items[0].permission_feedback);
    try std.testing.expectEqualStrings(
        "call_permission",
        batch.pending_user_suffix.items[0].tool_call_id.?,
    );
}

test "a tool's notice waits for every result of its step and follows the permission feedback" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var batch = StepBatchState{};
    var suffix: std.ArrayList(ChatMessage) = .empty;
    var completed_tool_names: std.ArrayList([]u8) = .empty;
    const calls = [_]ToolCall{
        .{ .id = "call_first", .name = "vision", .arguments_json = "{}" },
        .{ .id = "call_second", .name = "vision", .arguments_json = "{}" },
    };
    try appendAssistantToolCallStep(arena, &suffix, null, &calls, null);

    // The first call raises the notice and the second gets feedback; neither
    // reaches the turn until both results are in.
    const freed_with_its_result = try arena.dupe(u8, "notice from the first call");
    try appendToolResultContent(arena, &suffix, &completed_tool_names, &batch, calls[0], "first result", null, .{});
    try appendToolNotice(arena, &batch, freed_with_its_result);
    @memset(freed_with_its_result[0..], 'x');
    try appendToolNotice(arena, &batch, "");
    try appendToolResultContent(arena, &suffix, &completed_tool_names, &batch, calls[1], "second result", null, .{});
    try appendPermissionFeedback(arena, &batch, calls[1].id, &.{"feedback for the second call"});
    try std.testing.expectEqual(@as(usize, 3), suffix.items.len);

    try drainPendingUserSuffix(arena, &batch, &suffix);
    try std.testing.expectEqual(@as(usize, 5), suffix.items.len);
    try std.testing.expectEqualStrings("second result", suffix.items[2].content.?);
    try std.testing.expect(suffix.items[3].permission_feedback and !suffix.items[3].recovery_prompt);
    try std.testing.expectEqualStrings("feedback for the second call", suffix.items[3].content.?);
    // fx's own message, whose text the tool no longer owns.
    try std.testing.expectEqual(types.ChatRole.user, suffix.items[4].role);
    try std.testing.expect(suffix.items[4].recovery_prompt and !suffix.items[4].permission_feedback);
    try std.testing.expectEqualStrings("notice from the first call", suffix.items[4].content.?);

    // A step drains once.
    try drainPendingUserSuffix(arena, &batch, &suffix);
    try std.testing.expectEqual(@as(usize, 5), suffix.items.len);
}

test "drained batch feedback follows all tool results and keeps its source call" {
    const alloc = std.testing.allocator;
    var batch = StepBatchState{};
    var suffix: std.ArrayList(ChatMessage) = .empty;
    defer {
        for (suffix.items) |message| {
            if (message.role == .user) {
                if (message.content) |text| alloc.free(@constCast(text));
            }
        }
        suffix.deinit(alloc);
        batch.pending_user_suffix.deinit(alloc);
    }
    var completed_tool_names: std.ArrayList([]u8) = .empty;
    defer completed_tool_names.deinit(alloc);
    const calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{}" },
    };

    try appendAssistantToolCallStep(alloc, &suffix, null, &calls, null);
    try appendToolResultContent(
        alloc,
        &suffix,
        &completed_tool_names,
        &batch,
        calls[0],
        "first command completed",
        null,
        .{},
    );
    try appendPermissionFeedback(
        alloc,
        &batch,
        calls[0].id,
        &.{"first command feedback marker"},
    );
    try appendToolResultContent(
        alloc,
        &suffix,
        &completed_tool_names,
        &batch,
        calls[1],
        "second command completed",
        null,
        .{},
    );
    try drainPendingUserSuffix(alloc, &batch, &suffix);

    try std.testing.expectEqual(@as(usize, 4), suffix.items.len);
    try std.testing.expectEqual(.assistant, suffix.items[0].role);
    try std.testing.expectEqual(.tool, suffix.items[1].role);
    try std.testing.expectEqual(.tool, suffix.items[2].role);
    try std.testing.expectEqual(.user, suffix.items[3].role);
    try std.testing.expectEqualStrings("call_first", suffix.items[3].tool_call_id.?);
    try std.testing.expect(suffix.items[3].permission_feedback);
}

test "repeated identical failures escalate from the second failure on" {
    const backing = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(backing);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var suffix: std.ArrayList(ChatMessage) = .empty;
    var completed_tool_names: std.ArrayList([]u8) = .empty;
    const call: ToolCall = .{
        .id = "edit-1",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\",\"old_string\":\"  trajectory?: Trajectory;\\n}\",\"new_string\":\"}\"}",
    };
    const failure_output = "edit_file failed: old_string not found in file";

    var escalation: runtime_tool_admission.IdenticalFailureEscalationState = .{};

    var step: usize = 0;
    while (step < 3) : (step += 1) {
        var batch: StepBatchState = .{
            .identical_failure_escalation = &escalation,
        };
        try appendToolResultContent(
            alloc,
            &suffix,
            &completed_tool_names,
            &batch,
            call,
            failure_output,
            null,
            .{ .increment_error = true },
        );
    }

    try std.testing.expectEqual(@as(usize, 3), suffix.items.len);
    // The first failure is delivered plain; the second and third carry the
    // running count, and every delivery preserves the original failure text.
    try std.testing.expectEqualStrings(failure_output, suffix.items[0].content.?);
    try std.testing.expect(std.mem.find(u8, suffix.items[1].content.?, "already failed 2 times this turn") != null);
    try std.testing.expect(std.mem.find(u8, suffix.items[2].content.?, "already failed 3 times this turn") != null);
    for (suffix.items) |message| {
        try std.testing.expect(std.mem.find(u8, message.content.?, failure_output) != null);
    }
}

test "identical failures stay plain when no escalation tracker is attached" {
    const backing = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(backing);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var suffix: std.ArrayList(ChatMessage) = .empty;
    var completed_tool_names: std.ArrayList([]u8) = .empty;
    const call: ToolCall = .{
        .id = "edit-1",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"strategy.ts\"}",
    };

    var step: usize = 0;
    while (step < 2) : (step += 1) {
        var batch: StepBatchState = .{};
        try appendToolResultContent(
            alloc,
            &suffix,
            &completed_tool_names,
            &batch,
            call,
            "edit_file failed: old_string not found in file",
            null,
            .{ .increment_error = true },
        );
    }

    for (suffix.items) |message| {
        try std.testing.expectEqualStrings(
            "edit_file failed: old_string not found in file",
            message.content.?,
        );
    }
}

test "malformed argument rejections never escalate through the identical failure tracker" {
    const backing = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(backing);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    var suffix: std.ArrayList(ChatMessage) = .empty;
    var completed_tool_names: std.ArrayList([]u8) = .empty;
    const malformed: ToolCall = .{
        .id = "call-1",
        .name = "read_file",
        .arguments_json = "{}",
        .argument_integrity = .malformed_json,
    };
    const rejected_output = "Tool execution failed: malformed arguments";

    var escalation: runtime_tool_admission.IdenticalFailureEscalationState = .{};

    var step: usize = 0;
    while (step < 2) : (step += 1) {
        var batch: StepBatchState = .{
            .identical_failure_escalation = &escalation,
        };
        try appendToolResultContent(
            alloc,
            &suffix,
            &completed_tool_names,
            &batch,
            malformed,
            rejected_output,
            null,
            .{ .increment_error = true },
        );
    }

    for (suffix.items) |message| {
        try std.testing.expectEqualStrings(rejected_output, message.content.?);
    }
    try std.testing.expectEqual(@as(usize, 0), escalation.counts.items.len);
}

test "prepareParallelResult copies tool images once and keeps store scratch off the turn arena" {
    const TurnArena = @import("../../shared/testing_allocator.zig").TurnArena;
    const session_child_store = @import("../../session/session_child_store.zig");
    const tool_image_display = @import("../../images/tool_image_display.zig");
    const alloc = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    var capability = try session_child_store.SessionChildCapability.initLegacyRoute(alloc, root, .tool_results, .writable);
    defer capability.deinit();

    const png = try tool_image_display.testPng(alloc, 320, 180, 64 * 1024);
    defer alloc.free(png);
    const encoded = try alloc.alloc(u8, std.base64.standard.Encoder.calcSize(png.len));
    defer alloc.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, png);
    const mime = try alloc.dupe(u8, "image/png");
    defer alloc.free(mime);
    const images = [_]types.ToolImage{.{ .data = encoded, .mime_type = mime }};
    const call: ToolCall = .{ .id = "call_par_img", .name = "read_file", .arguments_json = "{\"path\":\"frame.png\"}" };
    const execution: ToolExecutionResult = .{
        .model_output = "<path>frame.png</path>",
        .tool_result_memory = .{ .tool_images = &images },
    };

    var cancel = std.atomic.Value(bool).init(false);
    var saved_turn = TurnArena.init();
    defer saved_turn.deinit();
    const saved = try prepareParallelResult(
        saved_turn.allocator(),
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
            .session_child_capability = &capability,
        },
        tool_result_limits.min_configured_tool_result_bytes,
        call,
        execution,
    );
    try std.testing.expect(saved.memory.tool_image_handle != null);
    try std.testing.expectEqual(@as(usize, 1), saved.memory.tool_images.len);
    try std.testing.expect(saved.memory.tool_images[0].data.ptr != encoded.ptr);
    try std.testing.expectEqualStrings(encoded, saved.memory.tool_images[0].data);
    // Only the single arena copy of the image lands on the turn arena; store
    // serialization scratch stays off the turn arena.
    try std.testing.expect(saved_turn.requested_bytes < encoded.len + 4096);

    // Without a session store, the inline image is still copied into the turn arena.
    var unsaved_turn = TurnArena.init();
    defer unsaved_turn.deinit();
    const unsaved = try prepareParallelResult(
        unsaved_turn.allocator(),
        .{
            .system_prompt = "",
            .gateway_retry_count = 0,
            .gateway_chat_url = "",
            .agent_step_limit = 1,
            .cancel_flag = &cancel,
        },
        tool_result_limits.min_configured_tool_result_bytes,
        call,
        execution,
    );
    try std.testing.expect(unsaved.memory.tool_image_handle == null);
    try std.testing.expectEqual(@as(usize, 1), unsaved.memory.tool_images.len);
    try std.testing.expect(unsaved.memory.tool_images[0].data.ptr != encoded.ptr);
}

test "identical failure escalation: complete vs partial memory updates and denial exclusion" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var suffix_msgs: std.ArrayList(ChatMessage) = .empty;
    var completed: std.ArrayList([]u8) = .empty;
    var escalation: runtime_tool_admission.IdenticalFailureEscalationState = .{};
    defer escalation.deinit(arena);
    var batch: StepBatchState = .{ .identical_failure_escalation = &escalation };

    const suffix = "\n\nThis exact call has already failed 2 times this turn with the same arguments. Do not retry it unchanged.";
    const call: ToolCall = .{ .id = "c1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" };
    const complete_mem: types.ToolResultMemory = .{
        .output_handle = "result-old.txt",
        .preview = "boom",
        .output_bytes = 4,
        .stored_output_bytes = 4,
        .truncated = false,
        .display_output = "plain boom",
    };
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, call, "boom", complete_mem, .{ .increment_error = true });
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, call, "boom", complete_mem, .{ .increment_error = true });
    const m2 = suffix_msgs.items[1].tool_result_memory.?;
    try std.testing.expect(m2.output_handle == null);
    try std.testing.expect(m2.preview == null);
    try std.testing.expectEqual(4 + suffix.len, m2.output_bytes);
    try std.testing.expectEqual(4 + suffix.len, m2.stored_output_bytes);
    try std.testing.expectEqualStrings("plain boom" ++ suffix, m2.display_output.?);

    const partial_call: ToolCall = .{ .id = "c2", .name = "edit_file", .arguments_json = "{\"path\":\"b\"}" };
    const partial_mem: types.ToolResultMemory = .{
        .output_handle = "result-raw.txt",
        .preview = "head",
        .output_bytes = 5000,
        .stored_output_bytes = 5000,
        .truncated = true,
    };
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, partial_call, "<wrap>", partial_mem, .{ .increment_error = true });
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, partial_call, "<wrap>", partial_mem, .{ .increment_error = true });
    const pm2 = suffix_msgs.items[3].tool_result_memory.?;
    try std.testing.expectEqualStrings("result-raw.txt", pm2.output_handle.?);
    try std.testing.expectEqual(@as(usize, 5000), pm2.stored_output_bytes);
    try std.testing.expectEqual(5000 + suffix.len, pm2.output_bytes);
    try std.testing.expectEqualStrings("head" ++ suffix, pm2.preview.?);

    // Boundary 3991..4096 preview clamps and records view_cap_bytes = inline_cap.
    batch.max_tool_result_bytes = 5000;
    const edge_call: ToolCall = .{ .id = "c3", .name = "edit_file", .arguments_json = "{\"path\":\"edge\"}" };
    const edge_preview = text_utils.repeat("e", 4000);
    const edge_mem: types.ToolResultMemory = .{
        .output_handle = "result-edge.txt",
        .preview = edge_preview,
        .output_bytes = 9000,
        .stored_output_bytes = 9000,
        .truncated = true,
    };
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, edge_call, "<wrap>", edge_mem, .{ .increment_error = true });
    try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, edge_call, "<wrap>", edge_mem, .{ .increment_error = true });
    const em2 = suffix_msgs.items[5].tool_result_memory.?;
    try std.testing.expectEqual(result_store.summary_preview_bytes, em2.preview.?.len);
    try std.testing.expect(std.mem.endsWith(u8, em2.preview.?, suffix));
    try std.testing.expectEqual(@as(?usize, 5000), em2.view_cap_bytes);

    // All 9 permission denial reasons are excluded from escalation and keep denial payload intact.
    for (std.meta.tags(types.ToolPermissionDenialReason)) |reason| {
        const json = switch (reason) {
            .review_caution, .review_evidence_incomplete, .review_unavailable => try tool_result_errors.toolReviewHeldJson(arena, "read_file", reason, null, null),
            else => try tool_result_errors.toolPermissionDeniedJson(arena, "read_file", reason),
        };
        try std.testing.expect(!isEscalationEligible(call, .none, false, json));
        try std.testing.expect(!isEscalationEligible(call, .denied, false, "truncated"));
        try std.testing.expectEqual(reason, tool_result_errors.toolPermissionDenialReason(json).?);
        try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, call, json, null, denied_accounting);
        try appendToolResultContent(arena, &suffix_msgs, &completed, &batch, call, json, null, denied_accounting);
        try std.testing.expectEqualStrings(json, suffix_msgs.items[suffix_msgs.items.len - 1].content.?);
    }
    try std.testing.expect(!isEscalationEligible(call, .none, true, "err"));
    try std.testing.expect(!isEscalationEligible(call, .none, false, types.context_deferred_tool_result_output));

    // appendOrdinaryExecutedResult resets shell only on successful write/edit, keeping unrelated non-shell intact.
    const reg = @import("../../../builtins/tools.zig").registry;
    const sh: ToolCall = .{ .id = "s1", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"false\"}" };
    const ed: ToolCall = .{ .id = "e1", .name = "edit_file", .arguments_json = "{\"path\":\"x\",\"old_string\":\"a\",\"new_string\":\"b\"}" };
    const rd: ToolCall = .{ .id = "r1", .name = "read_file", .arguments_json = "{\"path\":\"missing\"}" };
    try std.testing.expectEqual(@as(u32, 1), try escalation.observe(arena, sh, true, null, "fail"));
    try std.testing.expectEqual(@as(u32, 1), try escalation.observe(arena, rd, true, null, "missing"));
    try appendOrdinaryExecutedResult(reg, arena, &suffix_msgs, &completed, &batch, ed, "old_string not found", .{}, .{ .status = .failure, .model_output = "old_string not found" });
    try std.testing.expectEqual(@as(u32, 2), try escalation.observe(arena, sh, true, null, "fail"));
    try appendOrdinaryExecutedResult(reg, arena, &suffix_msgs, &completed, &batch, ed, "ok", .{}, .{ .status = .success, .model_output = "ok" });
    try std.testing.expectEqual(@as(u32, 1), try escalation.observe(arena, sh, true, null, "fail"));
    try std.testing.expectEqual(@as(u32, 2), try escalation.observe(arena, rd, true, null, "missing"));
}
