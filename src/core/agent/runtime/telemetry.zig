const std = @import("std");
const model_capabilities = @import("../../config/model_capabilities.zig");
const types = @import("../../shared/types.zig");
const token_estimate = @import("../../shared/token_estimate.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const diagnostics = @import("../../workspace/diagnostics.zig");
const io_mod = @import("../../shared/io.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");

const runtime_tool_contracts = @import("tool_contracts.zig");
const network_metrics = @import("../../workspace/network_metrics.zig");
const configured_provider = @import("../../config/configured_provider.zig");

comptime {
    // A custom connection's id is never cut in the trace.
    std.debug.assert(network_metrics.max_provider_len >= configured_provider.max_id_bytes);
}

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const ReasoningEffort = types.ReasoningEffort;
const ToolCall = types.ToolCall;
const TraceContext = debug_trace.TraceContext;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub const TokenProgressUpdate = enum {
    unchanged,
    changed,
    invalid,
};

const ActiveTokenRequest = struct {
    content_estimator: token_estimate.StreamingEstimator = .{},
    reasoning_estimator: token_estimate.StreamingEstimator = .{},
    tool_input_estimator: token_estimate.StreamingEstimator = .{},

    fn outputEstimate(self: ActiveTokenRequest) u64 {
        return self.content_estimator.estimate() +|
            self.reasoning_estimator.estimate() +|
            self.tool_input_estimator.estimate();
    }
};

const GatewayFailureDiagnostics = struct {
    schema: []const u8 = "",
    request_shape: []const u8 = "",
    /// The provider's own reason behind `terminal_stop_reason`.
    provider_stop_reason: []const u8 = "",
    /// What the gateway said about a failed call, masked for display.
    error_message: []const u8 = "",
};

/// What a settled gateway call says about itself: the generation ID and the
/// provider that served it, and the reasoning effort the request sent. An empty
/// field is left out of the trace.
pub const GatewayCallFacts = struct {
    generation_id: []const u8 = "",
    served_by: []const u8 = "",
    effort: []const u8 = "",
    cache_read_tokens: ?u32 = null,
    cache_write_tokens: ?u32 = null,
    first_output_ms: ?u32 = null,
    /// How the reply classifies (`types.classifyProviderCompletion`), or null
    /// for a call that returned no reply.
    disposition: ?types.ProviderCompletionDisposition = null,
    /// How the gateway classed the provider's error (`NetworkCall.failure_cause`).
    failure_cause: ?types.ProviderFailureCause = null,
    host: []const u8 = "",
    dns_error: []const u8 = "",
    so_error: []const u8 = "",
    x_vercel_id: []const u8 = "",
    request_bytes: u32 = 0,
    awake_ms: ?u32 = null,
    delivery: ?diagnostics.NetworkCallDelivery = null,
};

pub fn recordGatewayCallMetricWithDiagnostics(
    model: []const u8,
    provider: []const u8,
    started_at_ms: i64,
    status: u16,
    response_bytes: u32,
    input_tokens: ?u32,
    output_tokens: ?u32,
    ctx: TraceContext,
    error_name: []const u8,
    terminal_stop_reason: []const u8,
    failure_diagnostics: GatewayFailureDiagnostics,
    facts: GatewayCallFacts,
) void {
    const now_ms = io_mod.milliTimestamp();
    const elapsed = if (now_ms > started_at_ms) now_ms - started_at_ms else 0;
    var call: diagnostics.NetworkCall = .{
        .started_at_ms = started_at_ms,
        .duration_ms = @intCast(@min(@as(i64, elapsed), std.math.maxInt(u32))),
        .awake_ms = facts.awake_ms,
        .status = status,
        .request_bytes = facts.request_bytes,
        .response_bytes = response_bytes,
        .input_tokens = input_tokens,
        .output_tokens = output_tokens,
        .turn_id = ctx.turn_id,
        .step_id = ctx.step_id,
        .subagent_id = ctx.subagent_id,
        .chat = ctx.chat,
        .try_number = ctx.try_number,
        .disposition = facts.disposition,
        .failure_cause = facts.failure_cause,
        .delivery = facts.delivery,
        .backoff_step = ctx.backoff_step,
        .offline_step = ctx.offline_step,
    };
    call.setModel(model);
    if (provider.len > 0) call.setProvider(provider);
    if (error_name.len > 0) call.setError(error_name);
    if (terminal_stop_reason.len > 0) call.setTerminalStopReason(terminal_stop_reason);
    if (failure_diagnostics.provider_stop_reason.len > 0) call.setProviderStopReason(failure_diagnostics.provider_stop_reason);
    if (failure_diagnostics.schema.len > 0) call.setGatewaySchemaDiagnostic(failure_diagnostics.schema);
    if (failure_diagnostics.request_shape.len > 0) call.setGatewayRequestShape(failure_diagnostics.request_shape);
    if (failure_diagnostics.error_message.len > 0) call.setGatewayErrorMessage(failure_diagnostics.error_message);
    if (facts.generation_id.len > 0) call.setGenerationId(facts.generation_id);
    if (facts.served_by.len > 0) call.setServedBy(facts.served_by);
    if (facts.effort.len > 0) call.setEffort(facts.effort);
    if (facts.host.len > 0) call.setHost(facts.host);
    if (facts.dns_error.len > 0) call.setDnsError(facts.dns_error);
    if (facts.so_error.len > 0) call.setSoError(facts.so_error);
    if (facts.x_vercel_id.len > 0) call.setXVercelId(facts.x_vercel_id);
    call.cache_read_tokens = facts.cache_read_tokens;
    call.cache_write_tokens = facts.cache_write_tokens;
    call.first_output_ms = facts.first_output_ms;
    diagnostics.recordNetworkCall(call);
}

pub const TurnSummaryAccumulator = struct {
    turn_started_at_ms: i64,
    thinking_duration_ms: u64 = 0,
    /// Time the turn spent compacting its context. The turn's duration leaves
    /// it out, as the live turn clock does.
    compaction_duration_ms: u64 = 0,
    settled_token_progress: types.TurnTokenProgress = .{},
    active_token_request: ?ActiveTokenRequest = null,

    pub fn init(turn_started_at_ms: i64, submitted_prompt: []const u8) TurnSummaryAccumulator {
        var estimator = token_estimate.StreamingEstimator{};
        estimator.consume(submitted_prompt);
        return .{
            .turn_started_at_ms = turn_started_at_ms,
            .settled_token_progress = .{
                .input_tokens = estimator.estimate(),
                .input_exact = submitted_prompt.len == 0,
            },
        };
    }

    pub fn addThinkingWait(self: *TurnSummaryAccumulator, started_at_ms: i64, ended_at_ms: i64) void {
        if (ended_at_ms <= started_at_ms) return;
        self.thinking_duration_ms += @intCast(ended_at_ms - started_at_ms);
    }

    pub fn addCompaction(self: *TurnSummaryAccumulator, started_at_ms: i64, ended_at_ms: i64) void {
        if (ended_at_ms <= started_at_ms) return;
        self.compaction_duration_ms += @intCast(ended_at_ms - started_at_ms);
    }

    pub fn prepareTokenRequest(self: *TurnSummaryAccumulator) void {
        std.debug.assert(self.active_token_request == null);
        self.active_token_request = .{};
    }

    pub fn consumeReasoning(self: *TurnSummaryAccumulator, text: []const u8) TokenProgressUpdate {
        const active = &(self.active_token_request orelse return .invalid);
        const before = active.reasoning_estimator.estimate();
        active.reasoning_estimator.consume(text);
        return if (active.reasoning_estimator.estimate() == before) .unchanged else .changed;
    }

    pub fn consumeContent(self: *TurnSummaryAccumulator, text: []const u8) TokenProgressUpdate {
        const active = &(self.active_token_request orelse return .invalid);
        const before = active.content_estimator.estimate();
        active.content_estimator.consume(text);
        return if (active.content_estimator.estimate() == before) .unchanged else .changed;
    }

    /// Streamed tool arguments are output tokens the model is producing right
    /// now, so they count toward the live estimate the same way response text
    /// does. Without this a turn that spends its output budget composing one
    /// large tool call reports a frozen count until the provider settles usage.
    pub fn consumeToolInput(self: *TurnSummaryAccumulator, text: []const u8) TokenProgressUpdate {
        const active = &(self.active_token_request orelse return .invalid);
        const before = active.tool_input_estimator.estimate();
        active.tool_input_estimator.consume(text);
        return if (active.tool_input_estimator.estimate() == before) .unchanged else .changed;
    }

    pub fn reconcileTokenRequest(self: *TurnSummaryAccumulator, usage: types.Usage, delivery_ambiguous: bool) TokenProgressUpdate {
        const before = self.tokenProgress();
        const active = self.active_token_request orelse return .invalid;

        const output_tokens = usage.output_tokens orelse active.outputEstimate();
        self.settleOutputTokens(
            output_tokens,
            !delivery_ambiguous and usage.output_tokens != null,
        );
        self.active_token_request = null;
        return if (std.meta.eql(before, self.tokenProgress())) .unchanged else .changed;
    }

    pub fn finishTokenRequestWithoutUsage(self: *TurnSummaryAccumulator, possibly_sent: bool) TokenProgressUpdate {
        const before = self.tokenProgress();
        const active = self.active_token_request orelse return .unchanged;
        self.active_token_request = null;
        const output_tokens = active.outputEstimate();
        if (possibly_sent or output_tokens > 0) self.settleOutputTokens(output_tokens, false);
        return if (std.meta.eql(before, self.tokenProgress())) .unchanged else .changed;
    }

    pub fn tokenProgress(self: *const TurnSummaryAccumulator) types.TurnTokenProgress {
        var progress = self.settled_token_progress;
        if (self.active_token_request) |active| {
            progress.output_tokens +|= active.outputEstimate();
            progress.output_exact = false;
        }
        return progress;
    }

    fn settleOutputTokens(self: *TurnSummaryAccumulator, output_tokens: u64, output_exact: bool) void {
        self.settled_token_progress.output_tokens +|= output_tokens;
        self.settled_token_progress.output_exact = self.settled_token_progress.output_exact and output_exact;
    }

    pub fn finish(self: *const TurnSummaryAccumulator) types.TurnSummary {
        return self.finishAt(io_mod.milliTimestamp());
    }

    fn finishAt(self: *const TurnSummaryAccumulator, now_ms: i64) types.TurnSummary {
        const elapsed: u64 = if (now_ms > self.turn_started_at_ms) @intCast(now_ms - self.turn_started_at_ms) else 0;
        return .{
            .started_at_ms = self.turn_started_at_ms,
            .completed_at_ms = now_ms,
            .thinking_duration_ms = self.thinking_duration_ms,
            .turn_duration_ms = elapsed -| self.compaction_duration_ms,
            .token_progress = self.tokenProgress(),
        };
    }
};

const StepLimitTrace = struct {
    ctx: TraceContext,
    step_index: usize,
    step_limit: usize,
    gateway_message_count: usize,
    completed_tool_names: []const []u8,
    last_tool_call_name: []const u8,
    last_tool_call_id: []const u8,
};

pub fn traceStepLimitReached(trace: StepLimitTrace) void {
    if (!debug_trace.isScopeEnabled("agent")) return;

    const completed_names_owned = formatCompletedToolNamesCompact(std.heap.c_allocator, trace.completed_tool_names) catch null;
    defer if (completed_names_owned) |names| std.heap.c_allocator.free(names);
    const completed_tool_names = completed_names_owned orelse "unavailable";

    debug_trace.logf(
        "agent",
        "step limit reached turn_id={d} step_id={d} step_index={d} step_limit={d} gateway_messages={d} completed_tool_count={d} completed_tool_names={s} last_tool_call_name={s} last_tool_call_id={s} outcome_kind=step_limit",
        .{
            trace.ctx.turn_id,
            trace.ctx.step_id,
            trace.step_index,
            trace.step_limit,
            trace.gateway_message_count,
            trace.completed_tool_names.len,
            completed_tool_names,
            trace.last_tool_call_name,
            trace.last_tool_call_id,
        },
    );
    debug_trace.eventf(
        "agent",
        "step_limit_reached",
        trace.ctx,
        "step_index={d} step_limit={d} gateway_messages={d} completed_tool_count={d} completed_tool_names={s} last_tool_call_name={s} last_tool_call_id={s} outcome_kind=step_limit",
        .{
            trace.step_index,
            trace.step_limit,
            trace.gateway_message_count,
            trace.completed_tool_names.len,
            completed_tool_names,
            trace.last_tool_call_name,
            trace.last_tool_call_id,
        },
    );
}

pub fn formatCompletedToolNamesCompact(alloc: Allocator, names: []const []u8) Allocator.Error![]u8 {
    if (names.len == 0) return alloc.dupe(u8, "none");

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeCompletedToolNames(&out.writer, names) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeCompletedToolNames(writer: *std.Io.Writer, names: []const []u8) std.Io.Writer.Error!void {
    for (names, 0..) |name, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll(name);
    }
}

pub fn formatHistoryTurnKinds(alloc: Allocator, history: []const HistoryTurn) Allocator.Error![]const u8 {
    if (history.len == 0) return alloc.dupe(u8, "none");

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeHistoryTurnKinds(&out.writer, history) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeHistoryTurnKinds(writer: *std.Io.Writer, history: []const HistoryTurn) std.Io.Writer.Error!void {
    for (history, 0..) |turn, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll(historyTurnKindName(turn));
    }
}

fn historyTurnKindName(turn: HistoryTurn) []const u8 {
    return switch (turn) {
        .compacted_summary => "compacted_summary",
        .assistant => "assistant",
        .interrupted => "interrupted",
    };
}

pub fn formatMessageRoles(alloc: Allocator, messages: []const ChatMessage) Allocator.Error![]const u8 {
    if (messages.len == 0) return alloc.dupe(u8, "none");

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeMessageRoles(&out.writer, messages) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeMessageRoles(writer: *std.Io.Writer, messages: []const ChatMessage) std.Io.Writer.Error!void {
    for (messages, 0..) |chat_message, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll(@tagName(chat_message.role));
    }
}

pub fn traceReturnedToolCalls(arena: Allocator, ctx: TraceContext, tool_calls: []const ToolCall) !void {
    if (!debug_trace.isScopeEnabled("tool")) return;
    for (tool_calls) |call| {
        const preview_text = debug_trace.keylessJsonPreview(arena, call.arguments_json) catch "<preview-error>";
        debug_trace.eventf(
            "tool",
            "returned_tool_call",
            ctx,
            "call_id={s} tool_name={s} args_bytes={d} args_preview={s}",
            .{ call.id, call.name, call.arguments_json.len, preview_text },
        );
    }
}

pub fn traceCancelObserved(ctx: TraceContext, active_tool_known: bool) void {
    debug_trace.eventf("interrupt", "cancel_observed", ctx, "active_tool_known={s}", .{if (active_tool_known) "true" else "false"});
}

pub fn traceGatewayProviderOptions(ctx: TraceContext, model: []const u8, fast_mode: bool, effort: ReasoningEffort, provider_opts: model_capabilities.ResolvedProviderOptions) void {
    const reasoning_outcome = if (provider_opts.reasoning != null)
        "selected"
    else if (effort.isDefault())
        "default"
    else
        "unsupported_or_missing";
    const fast_outcome = if (provider_opts.fast)
        "selected"
    else if (!fast_mode)
        "default"
    else
        "unsupported_or_missing";
    debug_trace.eventf(
        "gateway",
        "provider_options",
        ctx,
        "model={s} fast_mode={s} effort={s} reasoning={s} fast={s}",
        .{
            model,
            if (fast_mode) "true" else "false",
            effort.label(),
            reasoning_outcome,
            fast_outcome,
        },
    );
}

pub fn toolExecutionResultKind(result: ToolExecutionResult) []const u8 {
    if (result.status == .failure) return "error";
    if (result.diff_entry != null) return "diff";
    return "model_output";
}

test "gateway call metrics retain provider terminal stop reason" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    recordGatewayCallMetricWithDiagnostics("test/model", "", 0, 200, 12, 3, 4, .{ .turn_id = 1, .step_id = 1 }, "", "stop", .{}, .{});
    recordGatewayCallMetricWithDiagnostics("test/model", "", 0, 200, 12, 3, 4, .{ .turn_id = 1, .step_id = 2 }, "", "length", .{}, .{});
    recordGatewayCallMetricWithDiagnostics("test/model", "", 0, 200, 12, 3, 4, .{ .turn_id = 1, .step_id = 3 }, "", "missing_provider_finish", .{}, .{});

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    const count = diagnostics.snapshotNetworkCalls(&calls);
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqualStrings("stop", calls[0].terminalStopReason());
    try std.testing.expectEqualStrings("length", calls[1].terminalStopReason());
    try std.testing.expectEqualStrings("missing_provider_finish", calls[2].terminalStopReason());
}

test "gateway call metrics retain attempt evidence and recovery steps" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    recordGatewayCallMetricWithDiagnostics(
        "test/model",
        "gateway",
        0,
        503,
        0,
        null,
        null,
        .{ .turn_id = 1, .step_id = 2, .try_number = 3, .backoff_step = 2, .offline_step = 1 },
        "ConnectionRefused",
        "",
        .{},
        .{
            .host = "ai-gateway.vercel.sh",
            .dns_error = "EAI_AGAIN",
            .so_error = "ECONNREFUSED",
            .x_vercel_id = "sfo1::abc-123",
            .request_bytes = 512,
            .awake_ms = 0,
            .delivery = .definitely_unsent,
        },
    );

    var calls: [1]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotNetworkCalls(&calls));
    try std.testing.expectEqualStrings("ai-gateway.vercel.sh", calls[0].host());
    try std.testing.expectEqualStrings("EAI_AGAIN", calls[0].dnsError());
    try std.testing.expectEqualStrings("ECONNREFUSED", calls[0].soError());
    try std.testing.expectEqualStrings("sfo1::abc-123", calls[0].xVercelId());
    try std.testing.expectEqual(@as(u32, 512), calls[0].request_bytes);
    try std.testing.expectEqual(@as(?u32, 0), calls[0].awake_ms);
    try std.testing.expectEqual(@as(?diagnostics.NetworkCallDelivery, .definitely_unsent), calls[0].delivery);
    try std.testing.expectEqual(@as(?u8, 2), calls[0].backoff_step);
    try std.testing.expectEqual(@as(?u8, 1), calls[0].offline_step);
}

test "turn duration leaves out compaction and keeps the wall-clock start and end" {
    var accumulator = TurnSummaryAccumulator.init(1_000, "");
    accumulator.addCompaction(4_000, 10_000);
    accumulator.addCompaction(12_000, 12_500);
    // A compaction that did not take time adds nothing.
    accumulator.addCompaction(13_000, 13_000);
    accumulator.addCompaction(14_000, 13_000);
    const summary = accumulator.finishAt(16_000);
    try std.testing.expectEqual(@as(i64, 1_000), summary.started_at_ms);
    try std.testing.expectEqual(@as(i64, 16_000), summary.completed_at_ms);
    try std.testing.expectEqual(@as(u64, 15_000 - 6_500), summary.turn_duration_ms);

    // The duration never goes below zero.
    var short = TurnSummaryAccumulator.init(1_000, "");
    short.addCompaction(0, 5_000);
    try std.testing.expectEqual(@as(u64, 0), short.finishAt(2_000).turn_duration_ms);
    try std.testing.expectEqual(@as(u64, 0), short.finishAt(500).turn_duration_ms);
}

test "turn token progress counts only the submitted prompt once" {
    var accumulator = TurnSummaryAccumulator.init(0, "open it for me");
    accumulator.prepareTokenRequest();
    _ = accumulator.reconcileTokenRequest(.{
        .input_tokens = 16_000,
        .output_tokens = 5,
    }, true);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 4,
        .output_tokens = 5,
        .input_exact = false,
        .output_exact = false,
    }, accumulator.tokenProgress());
}

test "turn token progress advances while the model composes a tool call" {
    var accumulator = TurnSummaryAccumulator.init(0, "");
    accumulator.prepareTokenRequest();
    _ = accumulator.consumeContent("writing the file now ");
    const before_tool_input = accumulator.tokenProgress().output_tokens;

    try std.testing.expectEqual(TokenProgressUpdate.changed, accumulator.consumeToolInput(
        "{\"path\":\"docs/big.md\",\"content\":\"line one line two line three\"",
    ));
    try std.testing.expect(accumulator.tokenProgress().output_tokens > before_tool_input);

    _ = accumulator.reconcileTokenRequest(.{ .output_tokens = 4_096 }, false);
    try std.testing.expectEqual(@as(u64, 4_096), accumulator.tokenProgress().output_tokens);
    try std.testing.expect(accumulator.tokenProgress().output_exact);
}

test "turn token progress honors aggregate completion ambiguity" {
    var accumulator = TurnSummaryAccumulator.init(0, "abcdefgh");
    accumulator.prepareTokenRequest();
    _ = accumulator.reconcileTokenRequest(.{
        .input_tokens = 100,
        .output_tokens = 20,
    }, true);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 2,
        .output_tokens = 20,
        .input_exact = false,
        .output_exact = false,
    }, accumulator.tokenProgress());
}

test "turn token progress uses exact provider output on unambiguous completion" {
    var accumulator = TurnSummaryAccumulator.init(0, "abcdefgh");
    accumulator.prepareTokenRequest();
    _ = accumulator.reconcileTokenRequest(.{
        .input_tokens = 100,
        .output_tokens = 20,
    }, false);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 2,
        .output_tokens = 20,
        .input_exact = false,
    }, accumulator.tokenProgress());
}

test "turn token progress accumulates output steps while counting submitted input once" {
    var accumulator = TurnSummaryAccumulator.init(0, "submitted prompt");

    accumulator.prepareTokenRequest();
    _ = accumulator.reconcileTokenRequest(.{
        .input_tokens = 10,
        .output_tokens = 5,
    }, false);

    accumulator.prepareTokenRequest();
    _ = accumulator.reconcileTokenRequest(.{
        .input_tokens = 20,
        .output_tokens = 7,
    }, false);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 5,
        .output_tokens = 12,
        .input_exact = false,
    }, accumulator.tokenProgress());
    try std.testing.expectEqual(accumulator.tokenProgress(), accumulator.finish().token_progress);
}

test "turn token progress keeps missing usage and terminal delivery approximate" {
    var accumulator = TurnSummaryAccumulator.init(0, "abcdefgh");
    accumulator.prepareTokenRequest();
    _ = accumulator.consumeReasoning("reasoning");
    _ = accumulator.consumeContent("answer");
    _ = accumulator.reconcileTokenRequest(.{ .input_tokens = 40 }, false);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 2,
        .output_tokens = 5,
        .input_exact = false,
        .output_exact = false,
    }, accumulator.tokenProgress());

    accumulator.prepareTokenRequest();
    _ = accumulator.finishTokenRequestWithoutUsage(true);

    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 2,
        .output_tokens = 5,
        .input_exact = false,
        .output_exact = false,
    }, accumulator.tokenProgress());
}

test "turn token progress discards a definitely unsent request" {
    var accumulator = TurnSummaryAccumulator.init(0, "abcdefgh");
    accumulator.prepareTokenRequest();
    try std.testing.expect(!accumulator.tokenProgress().output_exact);

    try std.testing.expectEqual(
        TokenProgressUpdate.changed,
        accumulator.finishTokenRequestWithoutUsage(false),
    );
    try std.testing.expectEqual(types.TurnTokenProgress{
        .input_tokens = 2,
        .input_exact = false,
    }, accumulator.tokenProgress());
}

test "formatCompletedToolNamesCompact returns OutOfMemory on allocation failure" {
    const names = [_][]u8{ @constCast("read_file"), @constCast("shell") };
    const Sweep = struct {
        fn run(alloc: Allocator, items: []const []u8) !void {
            const text = formatCompletedToolNamesCompact(alloc, items) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(text);
            try std.testing.expectEqualStrings("read_file,shell", text);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{names[0..]});
}

test "formatHistoryTurnKinds returns OutOfMemory on allocation failure" {
    const turns = [_]HistoryTurn{
        .{ .compacted_summary = .{ .summary = @constCast("earlier work"), .removed_turn_count = 1, .compaction_count = 1 } },
        .{ .compacted_summary = .{ .summary = @constCast("later work"), .removed_turn_count = 2, .compaction_count = 2 } },
    };
    const Sweep = struct {
        fn run(alloc: Allocator, items: []const HistoryTurn) !void {
            const text = formatHistoryTurnKinds(alloc, items) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(@constCast(text));
            try std.testing.expectEqualStrings("compacted_summary,compacted_summary", text);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{turns[0..]});
}

test "formatMessageRoles returns OutOfMemory on allocation failure" {
    const messages = [_]ChatMessage{ .{ .role = .user }, .{ .role = .assistant } };
    const Sweep = struct {
        fn run(alloc: Allocator, items: []const ChatMessage) !void {
            const text = formatMessageRoles(alloc, items) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(@constCast(text));
            try std.testing.expectEqualStrings("user,assistant", text);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{messages[0..]});
}
