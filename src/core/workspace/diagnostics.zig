//! Local diagnostic collection used by `/trace`.
//!
//! This is intentionally separate from `debug_trace.zig`: trace is an opt-in,
//! low-level event log, while diagnostics are small in-memory summaries that
//! make the user-initiated trace report useful without requiring tracing.

const builtin = @import("builtin");
const std = @import("std");
const debug_trace = @import("../shared/debug_trace.zig");
const network_metrics = @import("network_metrics.zig");
const tool_call_metrics = @import("tool_call_metrics.zig");
const subagent_turn_metrics = @import("subagent_turn_metrics.zig");
const render_metrics = @import("render_metrics.zig");
const auto_review_metrics = @import("auto_review_metrics.zig");
const compactor = @import("../compactor/compactor.zig");
const model_catalog_metrics = @import("model_catalog_metrics.zig");
const output_limit_metrics = @import("output_limit_metrics.zig");
const stop_key_metrics = @import("stop_key_metrics.zig");
const inflight_metrics = @import("inflight_metrics.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const io_mod = @import("../shared/io.zig");
const os_errors = @import("../shared/os_errors.zig");
const net_steps = @import("../net_steps/net_steps.zig");

/// `/trace` in-memory summary rings. libfx core artifacts (`fx-core.wasm` and
/// `libfx.node`, where `build_options.libfx_kernel` is true) never expose
/// `/trace`, so compiling the rings out avoids write-only `.bss` growth in
/// initial linear memory.
const diagnostics_compiled_in = debug_trace.local_diagnostics_enabled;

pub const NetworkCall = network_metrics.NetworkCall;
pub const NetworkCallDelivery = network_metrics.Delivery;
pub const NetworkLifetimeStats = network_metrics.LifetimeStats;
pub const NetworkTurnRollup = network_metrics.TurnRollup;
pub const network_turn_rollup_capacity = network_metrics.turn_rollup_capacity;
pub const ToolCallMetric = tool_call_metrics.ToolCallMetric;
const ToolCallRecord = tool_call_metrics.ToolCallRecord;
pub const ToolCallOutcome = tool_call_metrics.ToolCallOutcome;
pub const ToolCallLifetimeStats = tool_call_metrics.LifetimeStats;
pub const network_ring_capacity = network_metrics.ring_capacity;
pub const tool_call_ring_capacity = tool_call_metrics.ring_capacity;
pub const FailedToolCall = tool_call_metrics.FailedToolCall;
pub const KeptText = tool_call_metrics.KeptText;
pub const KeptCallId = tool_call_metrics.KeptCallId;
pub const failed_tool_call_capacity = tool_call_metrics.failure_ring_capacity;
/// Whether a tool's calls keep no arguments or result in the trace.
pub const omitsToolPayloads = tool_call_metrics.omitsPayloads;
pub const RenderEvent = render_metrics.Event;
pub const render_ring_capacity = render_metrics.ring_capacity;
pub const SubagentTurn = subagent_turn_metrics.Turn;
const SubagentTurnStart = subagent_turn_metrics.Start;
pub const subagent_turn_capacity = subagent_turn_metrics.ring_capacity;
pub const CompactionEvent = compactor.TraceEvent;
pub const compaction_ring_capacity = compactor.trace_ring_capacity;
pub const ModelCatalogEvent = model_catalog_metrics.Event;
pub const SignInEvent = sign_in_trace.Event;
pub const sign_in_ring_capacity = sign_in_trace.ring_capacity;
pub const failed_sign_in_event_capacity = sign_in_trace.failure_ring_capacity;
pub const model_catalog_ring_capacity = model_catalog_metrics.ring_capacity;
pub const AutoReview = auto_review_metrics.Review;
const AutoReviewRecord = auto_review_metrics.Record;
pub const AutoReviewCounts = auto_review_metrics.Counts;
pub const AutoReviewOutcome = auto_review_metrics.Outcome;
pub const AutoReviewRisk = auto_review_metrics.Risk;
pub const AutoReviewOrigin = auto_review_metrics.Origin;
pub const AutoReviewAttempt = auto_review_metrics.Attempt;
pub const auto_review_recent_capacity = auto_review_metrics.recent_capacity;
pub const auto_review_held_capacity = auto_review_metrics.held_capacity;
pub const OutputLimitStop = output_limit_metrics.Stop;
const OutputLimitRecord = output_limit_metrics.Record;
pub const output_limit_stop_capacity = output_limit_metrics.ring_capacity;
pub const KeyStop = stop_key_metrics.Stop;
pub const StopKeyPress = stop_key_metrics.Press;
pub const key_stop_capacity = stop_key_metrics.ring_capacity;
pub const InFlightCall = inflight_metrics.Call;
pub const InFlightTicket = inflight_metrics.Ticket;
pub const in_flight_capacity = inflight_metrics.capacity;

/// Starts listing a model request or tool call in `/trace` while it runs.
/// Null when the table is full; end it with `endInFlight` either way.
pub fn beginInFlight(call: inflight_metrics.Begin) ?InFlightTicket {
    if (!diagnostics_compiled_in) return null;
    return inflight_metrics.begin(call);
}

/// Notes that a request in flight streamed something; `output` says it was
/// the reply's own output.
pub fn inFlightProgress(ticket: ?InFlightTicket, at_ms: i64, output: bool) void {
    if (!diagnostics_compiled_in) return;
    inflight_metrics.progress(ticket, at_ms, output);
}

pub fn endInFlight(ticket: ?InFlightTicket) void {
    if (!diagnostics_compiled_in) return;
    inflight_metrics.end(ticket);
}

/// Copies the calls in flight, oldest first.
pub fn snapshotInFlight(out: []InFlightCall) usize {
    if (!diagnostics_compiled_in) return 0;
    return inflight_metrics.snapshot(out);
}

/// Calls that ran while the in-flight table was full, since fx started.
pub fn inFlightUntrackedCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return inflight_metrics.untrackedCount();
}

/// Records a reply cut off at its output limit, and what fx did next, so
/// `/trace` lists it as a problem without FX_TRACE.
pub fn recordOutputLimitStop(stop: OutputLimitRecord) void {
    if (!diagnostics_compiled_in) return;
    output_limit_metrics.record(stop);
}

/// Copies the newest kept output-limit stops, oldest first.
pub fn snapshotOutputLimitStops(out: []OutputLimitStop) usize {
    if (!diagnostics_compiled_in) return 0;
    return output_limit_metrics.snapshot(out);
}

/// Records a stop key the person pressed in the composer and what it
/// stopped, so `/trace` can name the key that stopped a turn.
pub fn recordKeyStop(stop: KeyStop) void {
    if (!diagnostics_compiled_in) return;
    stop_key_metrics.record(stop);
}

/// Copies the newest kept stop keys, oldest first.
pub fn snapshotKeyStops(out: []KeyStop) usize {
    if (!diagnostics_compiled_in) return 0;
    return stop_key_metrics.snapshot(out);
}

pub fn snapshotCompactionEvents(out: []CompactionEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return compactor.snapshotTrace(out);
}

pub const failed_compaction_event_capacity = compactor.trace_failure_capacity;

/// Copies the kept failed compaction events, oldest first. Later events never
/// remove them; only newer failures and a session reset do.
pub fn snapshotFailedCompactionEvents(out: []CompactionEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return compactor.snapshotTraceFailures(out);
}

/// Failed compaction events this session, including any no longer kept.
pub fn compactionFailureCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return compactor.traceFailureCount();
}

const max_render_detail_bytes = @typeInfo(@FieldType(render_metrics.Event, "detail_buf")).array.len;

noinline fn recordRenderRaw(kind: render_metrics.Kind, detail: []const u8) void {
    render_metrics.record(kind, "{s}", .{detail});
}

pub fn recordRenderEvent(kind: render_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    if (!diagnostics_compiled_in) return;
    var buf: [max_render_detail_bytes + 1]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    writer.print(fmt, args) catch {};
    recordRenderRaw(kind, writer.buffered());
}

pub fn snapshotRenderEvents(out: []RenderEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return render_metrics.snapshot(out);
}

pub fn recordNetworkCall(call: NetworkCall) void {
    if (!diagnostics_compiled_in) return;
    network_metrics.record(call);
}

/// See `network_metrics.markReplacedBySteering`.
pub fn markNetworkCallReplacedBySteering(turn_id: u64, step_id: u64, subagent_id: u64) void {
    if (!diagnostics_compiled_in) return;
    network_metrics.markReplacedBySteering(turn_id, step_id, subagent_id);
}

pub fn snapshotNetworkCalls(out: []NetworkCall) usize {
    if (!diagnostics_compiled_in) return 0;
    return network_metrics.snapshot(out);
}

pub const failed_network_call_capacity = network_metrics.failure_ring_capacity;

/// Copies the kept failed network calls, oldest first. Later successful calls
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedNetworkCalls(out: []NetworkCall) usize {
    if (!diagnostics_compiled_in) return 0;
    return network_metrics.snapshotFailures(out);
}

pub fn networkLifetimeStats() NetworkLifetimeStats {
    if (!diagnostics_compiled_in) return .{};
    return network_metrics.lifetimeStats();
}

pub const OsError = os_errors.Note;
pub const os_error_capacity = os_errors.capacity;
/// False where no OS error is ever kept, such as the wasm builds.
pub const os_errors_kept = os_errors.supported;

/// Copies the kept OS errors behind network `error.Unexpected` results,
/// oldest first.
pub fn snapshotOsErrors(out: []OsError) usize {
    if (!diagnostics_compiled_in) return 0;
    return os_errors.snapshot(io_mod.getIo(), out);
}

/// OS errors noted this session, including any no longer kept.
pub fn osErrorCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return os_errors.count(io_mod.getIo());
}

pub const NetStep = net_steps.Step;
pub const net_step_capacity = net_steps.capacity;
/// False where no step is ever kept, such as the wasm builds.
pub const net_steps_kept = net_steps.supported;

/// Copies the kept connection open steps, oldest first.
pub fn snapshotNetSteps(out: []NetStep) usize {
    return net_steps.snapshot(io_mod.getIo(), out);
}

/// Connection open steps begun this session, including any no longer kept.
pub fn netStepCount() u64 {
    return net_steps.count(io_mod.getIo());
}

pub fn snapshotNetworkTurnRollups(out: []NetworkTurnRollup) usize {
    if (!diagnostics_compiled_in) return 0;
    return network_metrics.snapshotTurnRollups(out);
}

/// Records an auto-mode safety review, or a hold reused from one, so
/// `/trace` can say what the reviewer decided without FX_TRACE.
pub fn recordAutoReview(review: AutoReviewRecord) void {
    if (!diagnostics_compiled_in) return;
    auto_review_metrics.record(review);
}

/// Copies the newest reviews, oldest first.
pub fn snapshotAutoReviews(out: []AutoReview) usize {
    if (!diagnostics_compiled_in) return 0;
    return auto_review_metrics.snapshotRecent(out);
}

/// Copies the newest reviews that did not clear, oldest first. Cleared
/// reviews never push them out.
pub fn snapshotHeldAutoReviews(out: []AutoReview) usize {
    if (!diagnostics_compiled_in) return 0;
    return auto_review_metrics.snapshotHeld(out);
}

pub fn autoReviewCounts() AutoReviewCounts {
    if (!diagnostics_compiled_in) return .{};
    return auto_review_metrics.totals();
}

/// Records a model-catalog load, capability lookup, or image gate outcome so
/// the /trace report can explain capability rejections without FX_TRACE.
pub fn recordModelCatalogEvent(failed: bool, kind: model_catalog_metrics.Kind, comptime fmt: []const u8, args: anytype) void {
    if (!diagnostics_compiled_in) return;
    model_catalog_metrics.record(kind, failed, fmt, args);
}

pub fn snapshotModelCatalogEvents(out: []ModelCatalogEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return model_catalog_metrics.snapshot(out);
}

pub const failed_model_catalog_event_capacity = model_catalog_metrics.failure_ring_capacity;

/// Copies the kept failed model catalog events, oldest first. Later events
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedModelCatalogEvents(out: []ModelCatalogEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return model_catalog_metrics.snapshotFailures(out);
}

/// Failed model catalog events this session, including any no longer kept.
pub fn modelCatalogFailureCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return model_catalog_metrics.failureCount();
}

/// Copies the newest sign-in events, oldest first: `auth.lock` waits, login
/// refreshes, issuer requests, and prompts that stopped for a credential.
pub fn snapshotSignInEvents(out: []SignInEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return sign_in_trace.snapshot(out);
}

/// Copies the kept failed sign-in events, oldest first. Later events never
/// remove them; only newer failures and a session reset do.
pub fn snapshotFailedSignInEvents(out: []SignInEvent) usize {
    if (!diagnostics_compiled_in) return 0;
    return sign_in_trace.snapshotFailures(out);
}

/// Sign-in events this session, including any no longer kept.
pub fn signInEventCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return sign_in_trace.total();
}

/// Failed sign-in events this session, including any no longer kept.
pub fn signInFailureCount() u64 {
    if (!diagnostics_compiled_in) return 0;
    return sign_in_trace.failureCount();
}

pub fn recordToolCallResult(input: ToolCallRecord) void {
    if (!diagnostics_compiled_in) return;
    tool_call_metrics.recordResult(input);
}

pub fn snapshotToolCalls(out: []ToolCallMetric) usize {
    if (!diagnostics_compiled_in) return 0;
    return tool_call_metrics.snapshot(out);
}

/// Copies the kept failed tool calls, oldest first. Later successful calls
/// never remove them; only newer failures and a session reset do.
pub fn snapshotFailedToolCalls(out: []FailedToolCall) usize {
    if (!diagnostics_compiled_in) return 0;
    return tool_call_metrics.snapshotFailures(out);
}

pub fn toolCallLifetimeStats() ToolCallLifetimeStats {
    if (!diagnostics_compiled_in) return .{};
    return tool_call_metrics.lifetimeStats();
}

/// Records a subagent turn as it starts, so `/trace` can say which subagent
/// a `subagent_id` belongs to.
pub fn recordSubagentTurnStart(start: SubagentTurnStart) void {
    if (!diagnostics_compiled_in) return;
    subagent_turn_metrics.recordStart(start);
}

/// Records how subagent turn `subagent_id` ended.
pub fn recordSubagentTurnEnd(subagent_id: u64, outcome: []const u8) void {
    if (!diagnostics_compiled_in) return;
    subagent_turn_metrics.recordEnd(subagent_id, outcome, io_mod.milliTimestamp());
}

/// Copies the kept subagent turns, oldest first.
pub fn snapshotSubagentTurns(out: []SubagentTurn) usize {
    if (!diagnostics_compiled_in) return 0;
    return subagent_turn_metrics.snapshot(out);
}

/// Subagent turns started this session, including ones no longer kept.
pub fn subagentTurnTotal() u64 {
    if (!diagnostics_compiled_in) return 0;
    return subagent_turn_metrics.totalTurns();
}

/// The next chat number; numbers are never reused, so a record of a closed
/// chat never counts as a later chat's. Threaded builds reach it only
/// atomically; a single-threaded build may lack 64-bit atomics.
var next_chat: u64 = 1;

fn takeChatNumber() u64 {
    if (comptime builtin.single_threaded) {
        defer next_chat += 1;
        return next_chat;
    }
    return @atomicRmw(u64, &next_chat, .Add, 1, .monotonic);
}

/// Opens a chat: one instance's conversation, with its subagents, until it
/// switches to another session or closes. Returns the chat's number, which
/// the chat's records carry so that its `/trace` lists and counts only its
/// own work. Process-wide records, such as sign-ins and the model catalog,
/// belong to no chat.
pub fn openChat() u64 {
    if (!diagnostics_compiled_in) return 0;
    const chat = takeChatNumber();
    network_metrics.openChat(chat);
    tool_call_metrics.openChat(chat);
    subagent_turn_metrics.openChat(chat);
    auto_review_metrics.openChat(chat);
    compactor.openTraceChat(chat);
    return chat;
}

/// Closes `chat`: its totals go, and its records stay until newer ones
/// replace them. Another chat's records and totals are left as they are.
pub fn closeChat(chat: u64) void {
    if (!diagnostics_compiled_in) return;
    network_metrics.closeChat(chat);
    tool_call_metrics.closeChat(chat);
    subagent_turn_metrics.closeChat(chat);
    auto_review_metrics.closeChat(chat);
    compactor.closeTraceChat(chat);
}

/// `chat`'s network totals since it opened, or null when it keeps none.
pub fn chatNetworkLifetimeStats(chat: u64) ?NetworkLifetimeStats {
    if (!diagnostics_compiled_in) return null;
    return network_metrics.chatLifetimeStats(chat);
}

/// `chat`'s tool call totals since it opened, or null when it keeps none.
pub fn chatToolCallLifetimeStats(chat: u64) ?ToolCallLifetimeStats {
    if (!diagnostics_compiled_in) return null;
    return tool_call_metrics.chatLifetimeStats(chat);
}

/// Subagent turns `chat` started since it opened, or null when it keeps none.
pub fn chatSubagentTurnTotal(chat: u64) ?u64 {
    if (!diagnostics_compiled_in) return null;
    return subagent_turn_metrics.chatTotalTurns(chat);
}

/// `chat`'s review counts since it opened, or null when it keeps none.
pub fn chatAutoReviewCounts(chat: u64) ?AutoReviewCounts {
    if (!diagnostics_compiled_in) return null;
    return auto_review_metrics.chatTotals(chat);
}

/// `chat`'s failed compaction events since it opened, or null when it keeps none.
pub fn chatCompactionFailureCount(chat: u64) ?u64 {
    if (!diagnostics_compiled_in) return null;
    return compactor.traceChatFailureCount(chat);
}

pub fn resetForTest() void {
    if (comptime !builtin.is_test) @compileError("resetForTest is test-only");
    if (!diagnostics_compiled_in) return;
    network_metrics.resetForTest();
    tool_call_metrics.resetForTest();
    subagent_turn_metrics.resetForTest();
    render_metrics.resetForTest();
    compactor.resetTraceForTest();
    model_catalog_metrics.resetForTest();
    sign_in_trace.resetForTest();
    auto_review_metrics.resetForTest();
    os_errors.reset(io_mod.getIo());
    net_steps.resetForTest(io_mod.getIo());
    output_limit_metrics.resetForTest();
    stop_key_metrics.resetForTest();
    inflight_metrics.resetForTest();
}
