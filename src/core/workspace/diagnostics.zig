//! Local diagnostic collection used by `/trace`.
//!
//! This is intentionally separate from `debug_trace.zig`: trace is an opt-in,
//! low-level event log, while diagnostics are small in-memory summaries that
//! make the user-initiated trace report useful without requiring tracing.

const network_metrics = @import("network_metrics.zig");
const tool_call_metrics = @import("tool_call_metrics.zig");
const subagent_turn_metrics = @import("subagent_turn_metrics.zig");
const render_metrics = @import("render_metrics.zig");
const auto_review_metrics = @import("auto_review_metrics.zig");
const compactor = @import("../../libfx/compactor/compactor.zig");
const model_catalog_metrics = @import("model_catalog_metrics.zig");
const output_limit_metrics = @import("output_limit_metrics.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const io_mod = @import("shared").io;
const os_errors = @import("shared").os_errors;
const trace_sink = @import("../../libfx/lib.zig").trace_sink;

pub const NetworkCall = network_metrics.NetworkCall;
pub const NetworkCallKind = network_metrics.NetworkCallKind;
pub const NetworkLifetimeStats = network_metrics.LifetimeStats;
pub const NetworkTurnRollup = network_metrics.TurnRollup;
pub const network_turn_rollup_capacity = network_metrics.turn_rollup_capacity;
pub const ToolCallMetric = tool_call_metrics.ToolCallMetric;
pub const ToolCallRecord = tool_call_metrics.ToolCallRecord;
pub const ToolCallOutcome = tool_call_metrics.ToolCallOutcome;
pub const ToolCallLifetimeStats = tool_call_metrics.LifetimeStats;
pub const network_ring_capacity = network_metrics.ring_capacity;
pub const tool_call_ring_capacity = tool_call_metrics.ring_capacity;
pub const FailedToolCall = tool_call_metrics.FailedToolCall;
pub const KeptText = tool_call_metrics.KeptText;
pub const failed_tool_call_capacity = tool_call_metrics.failure_ring_capacity;
pub const RenderEvent = render_metrics.Event;
pub const render_ring_capacity = render_metrics.ring_capacity;
pub const SubagentTurn = subagent_turn_metrics.Turn;
pub const SubagentTurnStart = subagent_turn_metrics.Start;
pub const subagent_turn_capacity = subagent_turn_metrics.ring_capacity;
pub const CompactionEvent = compactor.TraceEvent;
pub const compaction_ring_capacity = compactor.trace_ring_capacity;
pub const ModelCatalogEvent = model_catalog_metrics.Event;
pub const SignInEvent = sign_in_trace.Event;
pub const sign_in_ring_capacity = sign_in_trace.ring_capacity;
pub const failed_sign_in_event_capacity = sign_in_trace.failure_ring_capacity;
pub const model_catalog_ring_capacity = model_catalog_metrics.ring_capacity;
pub const AutoReview = auto_review_metrics.Review;
pub const AutoReviewRecord = auto_review_metrics.Record;
pub const AutoReviewCounts = auto_review_metrics.Counts;
pub const AutoReviewOutcome = auto_review_metrics.Outcome;
pub const AutoReviewRisk = auto_review_metrics.Risk;
pub const AutoReviewOrigin = auto_review_metrics.Origin;
pub const AutoReviewAttempt = auto_review_metrics.Attempt;
pub const AutoReviewAttemptResult = auto_review_metrics.AttemptResult;
pub const auto_review_recent_capacity = auto_review_metrics.recent_capacity;
pub const auto_review_held_capacity = auto_review_metrics.held_capacity;
pub const OutputLimitStop = output_limit_metrics.Stop;
pub const OutputLimitRecord = output_limit_metrics.Record;
pub const OutputLimitAction = output_limit_metrics.Action;
pub const output_limit_stop_capacity = output_limit_metrics.ring_capacity;

/// Records a reply cut off at its output limit, and what fx did next, so
/// `/trace` lists it as a problem without FX_TRACE.
pub fn recordOutputLimitStop(stop: OutputLimitRecord) void {
    output_limit_metrics.record(stop);
}

/// Copies the newest kept output-limit stops, oldest first.
pub fn snapshotOutputLimitStops(out: []OutputLimitStop) usize {
    return output_limit_metrics.snapshot(out);
}

pub fn snapshotCompactionEvents(out: []CompactionEvent) usize {
    return compactor.snapshotTrace(out);
}

pub const failed_compaction_event_capacity = compactor.trace_failure_capacity;

/// Copies the kept failed compaction events, oldest first. Later events never
/// remove them; only newer failures and a session reset do.
pub fn snapshotFailedCompactionEvents(out: []CompactionEvent) usize {
    return compactor.snapshotTraceFailures(out);
}

/// Failed compaction events this session, including any no longer kept.
pub fn compactionFailureCount() u64 {
    return compactor.traceFailureCount();
}

pub fn recordRenderEvent(kind: render_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    render_metrics.record(kind, fmt, args);
}

pub fn snapshotRenderEvents(out: []RenderEvent) usize {
    return render_metrics.snapshot(out);
}

pub fn recordNetworkCall(call: NetworkCall) void {
    network_metrics.record(call);
}

pub fn snapshotNetworkCalls(out: []NetworkCall) usize {
    return network_metrics.snapshot(out);
}

pub const failed_network_call_capacity = network_metrics.failure_ring_capacity;

/// Copies the kept failed network calls, oldest first. Later successful calls
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedNetworkCalls(out: []NetworkCall) usize {
    return network_metrics.snapshotFailures(out);
}

pub fn networkLifetimeStats() NetworkLifetimeStats {
    return network_metrics.lifetimeStats();
}

pub const OsError = os_errors.Note;
pub const os_error_capacity = os_errors.capacity;
/// False where no OS error is ever kept, such as the wasm builds.
pub const os_errors_kept = os_errors.supported;

/// Copies the kept OS errors behind network `error.Unexpected` results,
/// oldest first.
pub fn snapshotOsErrors(out: []OsError) usize {
    return os_errors.snapshot(io_mod.getIo(), out);
}

/// OS errors noted this session, including any no longer kept.
pub fn osErrorCount() u64 {
    return os_errors.count(io_mod.getIo());
}

pub fn snapshotNetworkTurnRollups(out: []NetworkTurnRollup) usize {
    return network_metrics.snapshotTurnRollups(out);
}

/// Records an auto-mode safety review, or a hold reused from one, so
/// `/trace` can say what the reviewer decided without FX_TRACE.
pub fn recordAutoReview(review: AutoReviewRecord) void {
    auto_review_metrics.record(review);
}

/// Copies the newest reviews, oldest first.
pub fn snapshotAutoReviews(out: []AutoReview) usize {
    return auto_review_metrics.snapshotRecent(out);
}

/// Copies the newest reviews that did not clear, oldest first. Cleared
/// reviews never push them out.
pub fn snapshotHeldAutoReviews(out: []AutoReview) usize {
    return auto_review_metrics.snapshotHeld(out);
}

pub fn autoReviewCounts() AutoReviewCounts {
    return auto_review_metrics.totals();
}

pub fn recordToolCall(call: ToolCallMetric) void {
    tool_call_metrics.record(call);
}

/// Records a model-catalog load, capability lookup, or image gate outcome so
/// the /trace report can explain capability rejections without FX_TRACE.
pub fn recordModelCatalogEvent(failed: bool, kind: model_catalog_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    model_catalog_metrics.record(kind, failed, fmt, args);
}

pub fn snapshotModelCatalogEvents(out: []ModelCatalogEvent) usize {
    return model_catalog_metrics.snapshot(out);
}

pub const failed_model_catalog_event_capacity = model_catalog_metrics.failure_ring_capacity;

/// Copies the kept failed model catalog events, oldest first. Later events
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedModelCatalogEvents(out: []ModelCatalogEvent) usize {
    return model_catalog_metrics.snapshotFailures(out);
}

/// Failed model catalog events this session, including any no longer kept.
pub fn modelCatalogFailureCount() u64 {
    return model_catalog_metrics.failureCount();
}

/// Copies the newest sign-in events, oldest first: `auth.lock` waits, login
/// refreshes, issuer requests, and prompts that stopped for a credential.
pub fn snapshotSignInEvents(out: []SignInEvent) usize {
    return sign_in_trace.snapshot(out);
}

/// Copies the kept failed sign-in events, oldest first. Later events never
/// remove them; only newer failures and a session reset do.
pub fn snapshotFailedSignInEvents(out: []SignInEvent) usize {
    return sign_in_trace.snapshotFailures(out);
}

/// Sign-in events this session, including any no longer kept.
pub fn signInEventCount() u64 {
    return sign_in_trace.total();
}

/// Failed sign-in events this session, including any no longer kept.
pub fn signInFailureCount() u64 {
    return sign_in_trace.failureCount();
}

pub fn recordToolCallResult(input: ToolCallRecord) void {
    tool_call_metrics.recordResult(input);
}

pub fn snapshotToolCalls(out: []ToolCallMetric) usize {
    return tool_call_metrics.snapshot(out);
}

/// Copies the kept failed tool calls, oldest first. Later successful calls
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedToolCalls(out: []FailedToolCall) usize {
    return tool_call_metrics.snapshotFailures(out);
}

pub fn toolCallLifetimeStats() ToolCallLifetimeStats {
    return tool_call_metrics.lifetimeStats();
}

/// Records a subagent turn as it starts, so `/trace` can say which subagent
/// a `subagent_id` belongs to.
pub fn recordSubagentTurnStart(start: SubagentTurnStart) void {
    subagent_turn_metrics.recordStart(start);
}

/// Records how subagent turn `subagent_id` ended.
pub fn recordSubagentTurnEnd(subagent_id: u64, outcome: []const u8) void {
    subagent_turn_metrics.recordEnd(subagent_id, outcome, io_mod.milliTimestamp());
}

/// Copies the kept subagent turns, oldest first.
pub fn snapshotSubagentTurns(out: []SubagentTurn) usize {
    return subagent_turn_metrics.snapshot(out);
}

/// Subagent turns started this session, including ones no longer kept.
pub fn subagentTurnTotal() u64 {
    return subagent_turn_metrics.totalTurns();
}

pub fn resetSession() void {
    network_metrics.reset();
    tool_call_metrics.reset();
    subagent_turn_metrics.reset();
    render_metrics.reset();
    compactor.resetTrace();
    model_catalog_metrics.reset();
    sign_in_trace.reset();
    auto_review_metrics.reset();
    os_errors.reset(io_mod.getIo());
    output_limit_metrics.reset();
}

pub fn resetForTest() void {
    resetSession();
}

fn recordFormattedModelCatalogEvent(failed: bool, kind: model_catalog_metrics.Kind, detail: []const u8, cut: bool) void {
    model_catalog_metrics.recordFormatted(kind, failed, detail, cut);
}

/// The engine's `/trace` records land in these rings. fx's host installs it
/// once, before any model call (`trace_sink.install` in src/main.zig).
pub const sink = trace_sink.Sink{
    .network_call = recordNetworkCall,
    .subagent_turn_start = recordSubagentTurnStart,
    .subagent_turn_end = recordSubagentTurnEnd,
    .model_catalog_event = recordFormattedModelCatalogEvent,
    .output_limit_stop = recordOutputLimitStop,
    .auto_review = recordAutoReview,
};

test "the trace sink stores the engine's reused review hold as /trace shows it" {
    const std = @import("std");
    resetSession();
    defer resetSession();
    sink.auto_review(.{
        .outcome = .caution,
        .risk = .high,
        .origin = .subagent,
        .reused = true,
        .call_id = "blocked-2",
        .tool_name = "run_command",
        .action = "{\"command\":\"touch blocked\"}",
        .rationale = "The requested action needs a safer alternative.",
        .at_ms = 7,
    });
    var held: [auto_review_held_capacity]AutoReview = undefined;
    const n = snapshotHeldAutoReviews(&held);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqualStrings("blocked-2", held[0].callId());
    try std.testing.expect(held[0].reused);
    try std.testing.expectEqual(AutoReviewOutcome.caution, held[0].outcome);
    try std.testing.expectEqual(AutoReviewRisk.high, held[0].risk);
    try std.testing.expectEqual(AutoReviewOrigin.subagent, held[0].origin);
    try std.testing.expectEqualStrings("run_command", held[0].toolName());
    try std.testing.expectEqualStrings("{\"command\":\"touch blocked\"}", held[0].action());
    try std.testing.expectEqualStrings("The requested action needs a safer alternative.", held[0].rationale());
    try std.testing.expectEqual(AutoReviewCounts{ .reused = 1 }, autoReviewCounts());
}
