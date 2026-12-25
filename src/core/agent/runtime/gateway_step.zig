const std = @import("std");
const agent_stream_provider = @import("../stream_provider.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const image_route = @import("../../images/image_route.zig");
const types = @import("../../shared/types.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const gateway_error_format = @import("../../shared/gateway_error_format.zig");
const io_mod = @import("../../shared/io.zig");
const runtime_telemetry = @import("telemetry.zig");
const diagnostics = @import("../../workspace/diagnostics.zig");
const runtime_tool_contracts = @import("tool_contracts.zig");
const observation = @import("observation.zig");
const testing_allocator = @import("../../shared/testing_allocator.zig");
const secret = @import("../../auth/secret.zig");
const chat_completions_protocol = @import("../../../gateway/chat_completions_protocol.zig");

const Allocator = std.mem.Allocator;
const TraceContext = debug_trace.TraceContext;
const ToolExecutionResult = runtime_tool_contracts.ToolExecutionResult;

pub const DeliveryCertainty = agent_stream_provider.DeliveryCertainty;
pub const AttemptEvidence = agent_stream_provider.AttemptEvidence;

pub const StreamResult = agent_stream_provider.Result;

/// A provider admits a request exactly once, before it can be sent.
const InvocationAdmission = struct {
    attempt_evidence: *AttemptEvidence,
    trace_ctx: TraceContext,
    model: []const u8,
    caller_admission: agent_stream_provider.Admission,
    admitted: bool = false,
    observed: ?*observation.ModelCall = null,

    fn admit(raw: *anyopaque) !void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        if (self.admitted) return error.ProviderAdmissionRepeated;
        self.admitted = true;
        if (self.caller_admission.admit_fn != null) {
            try self.caller_admission.admit();
        }
        self.attempt_evidence.provider_admitted = true;
        if (self.observed) |observed| observed.emit(.{ .model_admitted = observed.id });
        debug_trace.eventf(
            "agent",
            "provider_admitted",
            self.trace_ctx,
            "model={s}",
            .{self.model},
        );
    }
};

/// Every model request of the agent runtime passes here: the turn's
/// requests, the same request sent again after a refreshed sign-in,
/// compaction, and the requests beside a turn, such as titles and cache
/// warming. Safety reviews send from tool admission, outside this path. Once
/// a close saved the turns, each of them holds where its connection opens
/// (`net_proxy.open`), with every other request fx sends.
pub fn streamModelCompletion(
    provider: agent_stream_provider.Provider,
    alloc: Allocator,
    request_value: agent_stream_provider.ModelRequest,
) !StreamResult {
    if (request_value.cancel_flag.load(.seq_cst)) {
        return agent_stream_provider.failResult(error.Cancelled);
    }
    const started_at_ms = io_mod.milliTimestamp();
    const started_awake = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    // The trace lists the request while it runs; its network record comes
    // when it settles.
    const in_flight = diagnostics.beginInFlight(.{
        .kind = .model_request,
        .chat = request_value.trace_ctx.chat,
        .subagent_id = request_value.trace_ctx.subagent_id,
        .turn_id = request_value.trace_ctx.turn_id,
        .step_id = request_value.trace_ctx.step_id,
        .try_number = request_value.trace_ctx.try_number,
        .name = request_value.model,
        .started_at_ms = started_at_ms,
        .deadline_at_ms = deadlineAtMs(request_value.deadline, started_at_ms),
    });
    defer diagnostics.endInFlight(in_flight);
    var observed = if (request_value.observer) |observer| observer.beginModelForTool(request_value.data(), request_value.purpose, request_value.parent_call_id) else null;
    var observed_events = ObservedEvents{ .upstream = request_value.events, .observed = if (observed) |*call| call else null, .in_flight = in_flight };
    var admission = InvocationAdmission{
        .attempt_evidence = request_value.attempt_evidence,
        .trace_ctx = request_value.trace_ctx,
        .model = request_value.model,
        .caller_admission = request_value.admission,
        .observed = if (observed) |*call| call else null,
    };
    var request = request_value;
    // Every call goes through the wrapper, so the trace knows when its first
    // output arrived. A bounded call's stream task ends before `stream`
    // returns, so the wrapper outlives every event.
    request.events = .{ .context = &observed_events, .emit_fn = ObservedEvents.emit };
    request.admission = .{ .context = &admission, .admit_fn = InvocationAdmission.admit };
    // Only the owned result escapes. HTTP and parser scratch is released after
    // every attempt, including transport failure and cancellation.
    var scratch = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer scratch.deinit();
    const request_alloc = scratch.allocator();
    var result: StreamResult = provider.stream(request_alloc, request) catch |err| blk: {
        const stopped_by_cut = err == error.Cancelled and
            request.stop_flag != null and
            request.stop_flag.?.load(.seq_cst) and
            !request.cancel_flag.load(.seq_cst);
        if (stopped_by_cut) {
            request.attempt_evidence.stopped_by_cut = true;
            request.attempt_evidence.stopped_before_finish = true;
            break :blk .{ .completed = .{
                .completion = .{ .finish_reason = .stop },
                .ownership = .borrowed,
            } };
        }
        if (observed) |call| call.emit(.{ .model_end = .{ .id = call.id, .error_name = @errorName(err), .cancelled = err == error.Cancelled or request.cancel_flag.load(.seq_cst) } });
        // A call cancelled or timed out after it streamed output keeps when
        // that output arrived.
        var facts: runtime_telemetry.GatewayCallFacts = .{
            .first_output_ms = firstOutputMs(started_at_ms, observed_events.first_output_at_ms),
        };
        applyAttemptMetric(&facts, .{
            .started_awake = started_awake,
            .evidence = request.attempt_evidence,
            .delivery = request.delivery,
        });
        runtime_telemetry.recordGatewayCallMetricWithDiagnostics(request.model, provider.trace_name, started_at_ms, 0, 0, null, null, request.trace_ctx, @errorName(err), "", .{}, facts);
        return err;
    };
    defer result.deinit(request_alloc);
    if (!admission.admitted) {
        if (observed) |call| call.emit(.{ .model_end = .{ .id = call.id, .error_name = "ProviderAdmissionMissing" } });
        return agent_stream_provider.failResult(error.ProviderAdmissionMissing);
    }
    if (result == .completed and
        request.stop_flag != null and
        request.stop_flag.?.load(.seq_cst) and
        !request.cancel_flag.load(.seq_cst))
    {
        try normalizeCutCompletion(request_alloc, &result, request.attempt_evidence);
    }
    if (observed) |call| call.emit(.{ .model_end = switch (result) {
        .completed => |value| .{ .id = call.id, .completion = value.completion, .cancelled = request.cancel_flag.load(.seq_cst) },
        .failed => |value| .{ .id = call.id, .error_name = @tagName(value.kind), .cancelled = request.cancel_flag.load(.seq_cst) },
    } });

    recordProviderResultMetric(request.model, provider.trace_name, started_at_ms, result, request.trace_ctx, request.credential.secret(), request.provider_options.reasoning, observed_events.first_output_at_ms, .{
        .started_awake = started_awake,
        .evidence = request.attempt_evidence,
        .delivery = request.delivery,
    });
    return switch (result) {
        .completed => |value| if (value.ownership == .borrowed) result else try result.dupe(alloc),
        .failed => |value| if (value.ownership == .borrowed) result else try result.dupe(alloc),
    };
}

noinline fn normalizeCutCompletion(
    request_alloc: Allocator,
    result: *StreamResult,
    evidence: *AttemptEvidence,
) Allocator.Error!void {
    evidence.stopped_by_cut = true;
    if (result.completed.completion.finish_reason == null) evidence.stopped_before_finish = true;
    if (result.completed.ownership == .borrowed and result.completed.completion.tool_calls.len > 0) {
        result.* = try result.dupe(request_alloc);
    }
    const comp = &result.completed.completion;
    comp.finish_reason = .stop;
    comp.finish_reason_raw = .{};
    comp.provider_failure_cause = null;
    if (result.completed.ownership == .owned) {
        if (comp.provider_failure_detail) |detail| secret.zeroAndFree(request_alloc, @constCast(detail));
    }
    comp.provider_failure_detail = null;
    if (comp.tool_calls.len > 0) {
        const filtered = try agent_stream_provider.filterKeptProviderToolCalls(request_alloc, comp.tool_calls, evidence.stopped_before_finish);
        if (filtered.dropped_local) evidence.dropped_local_tool_calls = true;
        comp.tool_calls = filtered.calls;
    }
}

const ObservedEvents = struct {
    upstream: agent_stream_provider.EventSink,
    observed: ?*observation.ModelCall,
    in_flight: ?diagnostics.InFlightTicket = null,
    /// When the call's first reasoning, text, or tool call arrived.
    first_output_at_ms: ?i64 = null,
    fn emit(raw: *anyopaque, event: agent_stream_provider.Event) void {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const now_ms = io_mod.milliTimestamp();
        const output = isOutput(event);
        if (output) {
            if (self.first_output_at_ms == null) self.first_output_at_ms = now_ms;
            if (self.observed) |call| call.output();
        }
        diagnostics.inFlightProgress(self.in_flight, now_ms, output);
        self.upstream.emit(event);
    }

    fn isOutput(event: agent_stream_provider.Event) bool {
        return switch (event) {
            .content_delta, .reasoning_delta => |chunk| chunk.len > 0,
            .tool_started, .provider_tool_result, .reasoning_started => true,
            .tool_input_delta, .tool_input_progress => false,
        };
    }
};

/// The trace facts of a settled call. The reply's generation ID and provider
/// are kept only as text a saved record accepts, and the effort label borrows
/// from `sent_effort`, which the caller keeps for the call.
fn gatewayCallFacts(completion: types.ModelCompletion, sent_effort: *const ?types.ReasoningEffort) runtime_telemetry.GatewayCallFacts {
    return .{
        .generation_id = checkedText(completion.generation_id),
        .served_by = checkedText(completion.resolved_provider),
        .effort = if (sent_effort.*) |*effort| effort.label() else "",
        .cache_read_tokens = clampTokenCount(completion.usage.cache_read_tokens),
        .cache_write_tokens = clampTokenCount(completion.usage.cache_write_tokens),
        .failure_cause = completion.provider_failure_cause,
    };
}

fn checkedText(text: ?[]const u8) []const u8 {
    const value = text orelse return "";
    return if (types.validModelCallText(value)) value else "";
}

const AttemptMetric = struct {
    started_awake: ?std.Io.Clock.Timestamp = null,
    evidence: ?*const AttemptEvidence = null,
    delivery: ?*const DeliveryCertainty = null,
};

fn applyAttemptMetric(facts: *runtime_telemetry.GatewayCallFacts, attempt: AttemptMetric) void {
    if (attempt.started_awake) |started_awake| {
        const elapsed_ms = started_awake.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
        facts.awake_ms = @as(u32, @intCast(std.math.clamp(elapsed_ms, 0, std.math.maxInt(u32))));
    }
    if (attempt.evidence) |evidence| {
        facts.host = evidence.host();
        facts.dns_error = evidence.dnsError();
        facts.so_error = evidence.soError();
        facts.x_vercel_id = evidence.xVercelId();
        facts.request_bytes = evidence.request_bytes;
    }
    if (attempt.delivery) |delivery| {
        facts.delivery = switch (delivery.load()) {
            .definitely_unsent => .definitely_unsent,
            .possibly_sent => .possibly_sent,
        };
    }
}

fn recordProviderResultMetric(
    model: []const u8,
    provider_name: []const u8,
    started_at_ms: i64,
    result: agent_stream_provider.Result,
    trace_ctx: TraceContext,
    credential: ?[]const u8,
    sent_effort: ?types.ReasoningEffort,
    first_output_at_ms: ?i64,
    attempt: AttemptMetric,
) void {
    const completion: types.ModelCompletion = switch (result) {
        .completed => |value| value.completion,
        .failed => .{},
    };
    const failure = switch (result) {
        .completed => null,
        .failed => |value| value,
    };
    var response_bytes: u64 = 0;
    if (completion.content) |content| response_bytes += content.len;
    if (completion.provider_state_json) |state| response_bytes += state.len;
    for (completion.tool_calls) |call| {
        response_bytes += call.id.len + call.name.len + call.arguments_json.len;
        if (call.provider_result) |pr| response_bytes += pr.len;
    }
    if (failure) |value| {
        if (value.detail) |detail| response_bytes += detail.len;
    }
    const truncated_bytes: u32 = @intCast(@min(response_bytes, std.math.maxInt(u32)));
    const input_tokens = clampTokenCount(completion.usage.input_tokens);
    const output_tokens = clampTokenCount(completion.usage.output_tokens);
    const terminal_stop_reason = if (completion.finish_reason) |reason| reason.label() else "";
    const error_message = providerFailureWords(std.heap.c_allocator, result, credential) catch |err| message: {
        debug_trace.logf("agent", "trace error message dropped err={s} dropped=provider_failure_words", .{@errorName(err)});
        break :message null;
    };
    defer if (error_message) |message| std.heap.c_allocator.free(message);

    runtime_telemetry.recordGatewayCallMetricWithDiagnostics(
        model,
        provider_name,
        started_at_ms,
        if (failure) |value| if (value.http_status) |status| @backingInt(status) else failureMetricCode(value.kind) else 200,
        truncated_bytes,
        input_tokens,
        output_tokens,
        trace_ctx,
        "",
        terminal_stop_reason,
        .{
            .schema = if (failure) |value| value.diagnostics.schema orelse "" else "",
            .request_shape = if (failure) |value| value.diagnostics.request_shape orelse "" else "",
            .provider_stop_reason = completion.finish_reason_raw.slice(),
            .error_message = error_message orelse "",
        },
        facts: {
            var facts = gatewayCallFacts(completion, &sent_effort);
            facts.first_output_ms = firstOutputMs(started_at_ms, first_output_at_ms);
            applyAttemptMetric(&facts, attempt);
            // The rule the turn takes a reply by, so a reply that did not
            // answer, such as one cut off before its finish, is no success.
            if (failure == null) facts.disposition = types.classifyProviderCompletion(completion);
            break :facts facts;
        },
    );
}

/// The wall-clock time a request with `deadline` gives up, from the time it
/// started; 0 for a request with no deadline of its own.
fn deadlineAtMs(deadline: ?std.Io.Clock.Timestamp, started_at_ms: i64) i64 {
    const at = deadline orelse return 0;
    const io = io_mod.getIo();
    const left_ms = at.raw.toMilliseconds() - std.Io.Clock.now(at.clock, io).toMilliseconds();
    return started_at_ms + @max(left_ms, 0);
}

/// Milliseconds from a call's start to its first output, or null when none
/// arrived.
fn firstOutputMs(started_at_ms: i64, first_output_at_ms: ?i64) ?u32 {
    const at_ms = first_output_at_ms orelse return null;
    return @intCast(std.math.clamp(at_ms - started_at_ms, 0, std.math.maxInt(u32)));
}

test "only reasoning, text, or a tool start counts as a call's first output" {
    const tool: agent_stream_provider.Event = .{ .tool_started = .{ .id = "call_1", .name = "read" } };
    try std.testing.expect(ObservedEvents.isOutput(tool));
    // A reasoning start with no text is output too, as the stream's own first-output time says.
    try std.testing.expect(ObservedEvents.isOutput(.reasoning_started));
    try std.testing.expect(ObservedEvents.isOutput(.{ .content_delta = "a" }));
    try std.testing.expect(ObservedEvents.isOutput(.{ .reasoning_delta = "a" }));
    try std.testing.expect(!ObservedEvents.isOutput(.{ .content_delta = "" }));
    try std.testing.expect(!ObservedEvents.isOutput(.{ .reasoning_delta = "" }));
    try std.testing.expect(!ObservedEvents.isOutput(.{ .tool_input_delta = "{" }));
    try std.testing.expect(!ObservedEvents.isOutput(.{ .tool_input_progress = .{ .id = "call_1", .arguments = "{" } }));
}

test "the first output time keeps the first output and passes every event on" {
    const Upstream = struct {
        count: usize = 0,
        fn emit(raw: *anyopaque, _: agent_stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.count += 1;
        }
    };
    var upstream: Upstream = .{};
    var events: ObservedEvents = .{ .upstream = .{ .context = &upstream, .emit_fn = Upstream.emit }, .observed = null };
    ObservedEvents.emit(&events, .{ .content_delta = "" });
    ObservedEvents.emit(&events, .{ .tool_input_delta = "{" });
    try std.testing.expectEqual(@as(?i64, null), events.first_output_at_ms);
    ObservedEvents.emit(&events, .{ .reasoning_delta = "think" });
    try std.testing.expect(events.first_output_at_ms != null);
    // A known value shows whether a later output writes the time again; the
    // clock alone can read the same millisecond twice.
    events.first_output_at_ms = 1;
    ObservedEvents.emit(&events, .{ .content_delta = "text" });
    ObservedEvents.emit(&events, .{ .tool_started = .{ .id = "call_1", .name = "read" } });
    try std.testing.expectEqual(@as(?i64, 1), events.first_output_at_ms);
    try std.testing.expectEqual(@as(usize, 5), upstream.count);
}

test "a model call's output starts at its first output, once" {
    const Capture = struct {
        output_starts: usize = 0,
        fn emit(raw: *anyopaque, _: usize, event: observation.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .model_output_start) self.output_starts += 1;
        }
    };
    const Upstream = struct {
        fn emit(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };
    var capture: Capture = .{};
    var observer: observation.Observer = .{ .sink = .{ .context = &capture, .emit_fn = Capture.emit } };
    const data: agent_stream_provider.RequestData = .{ .model = "fixture", .messages = &.{}, .tool_choice = .none, .provider_options = .{} };
    var call = observer.beginModel(data, .agent);
    var upstream: u8 = 0;
    var events: ObservedEvents = .{ .upstream = .{ .context = &upstream, .emit_fn = Upstream.emit }, .observed = &call };
    ObservedEvents.emit(&events, .{ .content_delta = "" });
    ObservedEvents.emit(&events, .{ .reasoning_delta = "" });
    ObservedEvents.emit(&events, .{ .tool_input_delta = "{" });
    ObservedEvents.emit(&events, .{ .tool_input_progress = .{ .id = "call_1", .arguments = "{" } });
    try std.testing.expectEqual(@as(usize, 0), capture.output_starts);
    ObservedEvents.emit(&events, .{ .content_delta = "text" });
    try std.testing.expectEqual(@as(usize, 1), capture.output_starts);
    ObservedEvents.emit(&events, .{ .content_delta = "more" });
    try std.testing.expectEqual(@as(usize, 1), capture.output_starts);
}

test "the time to first output is clamped to the trace's range" {
    try std.testing.expectEqual(@as(?u32, null), firstOutputMs(1_000, null));
    try std.testing.expectEqual(@as(?u32, 250), firstOutputMs(1_000, 1_250));
    // A clock that stepped back gives zero, not a wrapped count.
    try std.testing.expectEqual(@as(?u32, 0), firstOutputMs(1_000, 900));
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), firstOutputMs(0, std.math.maxInt(i64)));
}

test "cache counts reach the trace as reported: zero stays zero, unreported stays out, and huge ones clamp" {
    const no_effort: ?types.ReasoningEffort = null;
    const unreported = gatewayCallFacts(.{}, &no_effort);
    try std.testing.expectEqual(@as(?u32, null), unreported.cache_read_tokens);
    try std.testing.expectEqual(@as(?u32, null), unreported.cache_write_tokens);
    const zero = gatewayCallFacts(.{ .usage = .{ .cache_read_tokens = 0, .cache_write_tokens = 0 } }, &no_effort);
    try std.testing.expectEqual(@as(?u32, 0), zero.cache_read_tokens);
    try std.testing.expectEqual(@as(?u32, 0), zero.cache_write_tokens);
    const huge = gatewayCallFacts(.{ .usage = .{ .cache_read_tokens = 1 << 40, .cache_write_tokens = 7 } }, &no_effort);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), huge.cache_read_tokens);
    try std.testing.expectEqual(@as(?u32, 7), huge.cache_write_tokens);
}

test "token counts reach the trace as reported: zero stays zero, unreported stays out, and huge ones clamp" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const unreported: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .content = "a" } } };
    const zero: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .content = "b",
        .usage = .{ .input_tokens = 0, .output_tokens = 0 },
    } } };
    const huge: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .content = "c",
        .usage = .{ .input_tokens = 1 << 40, .output_tokens = 7 },
    } } };
    const failed: agent_stream_provider.Result = .{ .failed = .{ .kind = .server_error, .http_status = .internal_server_error } };
    for ([_]agent_stream_provider.Result{ unreported, zero, huge, failed }) |result| {
        recordProviderResultMetric("test/model", "", 0, result, .{}, null, null, null, .{});
    }

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 4), diagnostics.snapshotNetworkCalls(&calls));
    try std.testing.expectEqual(@as(?u32, null), calls[0].input_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[0].output_tokens);
    try std.testing.expectEqual(@as(?u32, 0), calls[1].input_tokens);
    try std.testing.expectEqual(@as(?u32, 0), calls[1].output_tokens);
    try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), calls[2].input_tokens);
    try std.testing.expectEqual(@as(?u32, 7), calls[2].output_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[3].input_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[3].output_tokens);
}

test "a reply's generation ID and served-by reach the trace only as valid text" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const long_provider: [300]u8 = @splat('p');
    const forged: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .generation_id = "gen_\x1b[2J",
        .resolved_provider = &long_provider,
    } } };
    const valid: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .generation_id = "gen_01JC7P5XQ2M8VZ000000000001",
        .resolved_provider = "bedrock",
    } } };
    recordProviderResultMetric("test/model", "", 0, forged, .{}, null, null, null, .{});
    recordProviderResultMetric("test/model", "", 0, valid, .{}, null, null, null, .{});

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    const count = diagnostics.snapshotNetworkCalls(&calls);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("", calls[0].generationId());
    try std.testing.expectEqualStrings("", calls[0].servedBy());
    try std.testing.expectEqualStrings("gen_01JC7P5XQ2M8VZ000000000001", calls[1].generationId());
    try std.testing.expectEqualStrings("bedrock", calls[1].servedBy());
}

test "a provider error event's words and its cause reach the trace, with this call's key masked" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const key = "fixture-secret-key";
    const refused: agent_stream_provider.Result = .{ .completed = .{ .completion = .{
        .finish_reason = .provider_error,
        .provider_failure_cause = .non_retryable,
        .provider_failure_detail = "cyber_policy: This content was flagged for possible cybersecurity risk. Key " ++ key ++ " was sent.",
    } } };
    recordProviderResultMetric("test/model", "", 0, refused, .{ .turn_id = 1, .step_id = 1, .try_number = 1 }, key, null, null, .{});

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), diagnostics.snapshotNetworkCalls(&calls));
    const words = calls[0].gatewayErrorMessage();
    try std.testing.expect(std.mem.startsWith(u8, words, "cyber_policy: This content was flagged for possible cybersecurity risk."));
    try std.testing.expect(std.mem.find(u8, words, key) == null);
    try std.testing.expectEqual(@as(?types.ProviderFailureCause, .non_retryable), calls[0].failure_cause);
}

test "a reply that came back with status 200 but did not answer is a failed call in the trace, with its try" {
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();
    const ctx: TraceContext = .{ .turn_id = 4, .step_id = 9, .try_number = 1 };
    // Cut off before its finish, ended by a provider error frame, a finish
    // that does not match its calls, and two answers.
    const cut: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .content = "partial" } } };
    const error_frame: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .provider_error } } };
    const mismatched: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .finish_reason = .tool_calls } } };
    const answered: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .content = "done", .finish_reason = .stop } } };
    const at_limit: agent_stream_provider.Result = .{ .completed = .{ .completion = .{ .content = "long", .finish_reason = .length } } };
    for ([_]agent_stream_provider.Result{ cut, error_frame, mismatched, answered, at_limit }) |result| {
        recordProviderResultMetric("test/model", "", 0, result, ctx, null, null, null, .{});
    }

    var calls: [diagnostics.network_ring_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 5), diagnostics.snapshotNetworkCalls(&calls));
    const expected = [_]?types.ProviderCompletionDisposition{ .interrupted, .provider_failure, .invalid_completion, null, null };
    for (calls[0..5], expected) |*call, unanswered| {
        try std.testing.expectEqual(@as(u16, 200), call.status);
        try std.testing.expectEqual(unanswered, call.unanswered());
        try std.testing.expectEqual(unanswered != null, call.isError());
        try std.testing.expectEqual(@as(u16, 1), call.try_number);
    }
    const totals = diagnostics.networkLifetimeStats();
    try std.testing.expectEqual(@as(u64, 3), totals.error_calls);
    try std.testing.expectEqual(@as(u64, 2), totals.ok_calls);
    var kept: [diagnostics.failed_network_call_capacity]diagnostics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 3), diagnostics.snapshotFailedNetworkCalls(&kept));
}

test "gateway request scratch is released across success failure cancellation and retries" {
    const Fake = struct {
        mode: usize = 0,
        observed_starts: usize = 0,
        observed_ends: usize = 0,

        fn observe(raw: *anyopaque, _: usize, event: observation.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .model_start => self.observed_starts += 1,
                .model_end => self.observed_ends += 1,
                else => {},
            }
        }

        fn stream(raw: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            const payload = try alloc.alloc(u8, 64 * 1024);
            defer alloc.free(payload);
            @memset(payload, 'x');
            const content = try alloc.dupe(u8, "owned response");
            if (self.mode == 1 or self.mode == 2) {
                defer alloc.free(content);
                return if (self.mode == 1) error.ConnectionResetByPeer else error.Cancelled;
            }
            if (self.mode == 3) return .{ .failed = .{ .kind = .server_error, .detail = content, .ownership = .owned } };
            return .{ .completed = .{ .completion = .{ .content = content }, .ownership = .owned } };
        }

        fn emit(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };
    var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer turn.deinit();
    var fake: Fake = .{};
    var observer = observation.Observer{ .sink = .{ .context = &fake, .emit_fn = Fake.observe } };
    var cancel: std.atomic.Value(bool) = .init(false);
    for (0..1000) |attempt| {
        fake.mode = attempt % 4;
        var delivery = DeliveryCertainty.init();
        var evidence: AttemptEvidence = .{};
        const result = streamModelCompletion(.{ .context = &fake, .stream_fn = Fake.stream }, turn.allocator(), .{
            .observer = &observer,
            .credential = .{ .direct = .{ .secret_bytes = "fixture-key", .source = .ai_gateway_api_key } },
            .model = "fixture-model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &fake, .emit_fn = Fake.emit },
            .cancel_flag = &cancel,
            .provider_attempt_owner = .agent,
        });
        if (fake.mode == 1) {
            try std.testing.expectError(error.ConnectionResetByPeer, result);
        } else if (fake.mode == 2) {
            try std.testing.expectError(error.Cancelled, result);
        } else {
            var owned = try result;
            defer owned.deinit(turn.allocator());
            const content = switch (owned) {
                .completed => |completed| completed.completion.content.?,
                .failed => |failure| failure.detail.?,
            };
            try std.testing.expectEqualStrings("owned response", content);
        }
        try std.testing.expect(turn.queryCapacity() < 128 * 1024);
    }
    try std.testing.expectEqual(@as(usize, 1000), fake.observed_starts);
    try std.testing.expectEqual(fake.observed_starts, fake.observed_ends);
}

test "the trace's error message masks the credential a provider quotes back" {
    const network_metrics = @import("../../workspace/network_metrics.zig");
    const Fake = struct {
        fn stream(_: ?*anyopaque, alloc: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            try request.admission.admit();
            const detail = try alloc.dupe(u8, "{\"error\":{\"message\":\"key fixture-secret-key is not valid\"}}");
            return .{ .failed = .{ .kind = .unauthorized, .http_status = .unauthorized, .detail = detail, .ownership = .owned } };
        }

        fn emit(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };
    network_metrics.resetForTest();
    defer network_metrics.resetForTest();
    var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer turn.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    var delivery = DeliveryCertainty.init();
    var evidence: AttemptEvidence = .{};
    var context: u8 = 0;
    var result = try streamModelCompletion(.{ .context = &context, .stream_fn = Fake.stream }, turn.allocator(), .{
        .credential = .{ .direct = .{ .secret_bytes = "fixture-secret-key", .source = .chatgpt_subscription } },
        .model = "fixture-model",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &context, .emit_fn = Fake.emit },
        .cancel_flag = &cancel,
        .provider_attempt_owner = .agent,
    });
    defer result.deinit(turn.allocator());
    var calls: [1]network_metrics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 1), network_metrics.snapshot(&calls));
    const message = calls[0].gatewayErrorMessage();
    try std.testing.expect(std.mem.find(u8, message, "is not valid") != null);
    try std.testing.expect(std.mem.find(u8, message, "fixture-secret-key") == null);
}

test "the trace names the provider of a finished and a failed call" {
    const network_metrics = @import("../../workspace/network_metrics.zig");
    const Fake = struct {
        fail: bool = false,

        fn stream(raw: ?*anyopaque, _: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            if (self.fail) return error.ConnectionResetByPeer;
            return .{ .completed = .{ .completion = .{ .content = "ok" } } };
        }

        fn emit(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };
    network_metrics.resetForTest();
    defer network_metrics.resetForTest();
    var turn = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer turn.deinit();
    var cancel: std.atomic.Value(bool) = .init(false);
    var fake: Fake = .{};
    const provider: agent_stream_provider.Provider = .{ .context = &fake, .stream_fn = Fake.stream, .trace_name = "google" };
    for ([_]bool{ false, true }) |fail| {
        fake.fail = fail;
        var delivery = DeliveryCertainty.init();
        var evidence: AttemptEvidence = .{};
        const request: agent_stream_provider.ModelRequest = .{
            .credential = .{ .direct = .{ .secret_bytes = "fixture-key", .source = .gemini_api_key } },
            .model = "gemini-4-hydrogen",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &fake, .emit_fn = Fake.emit },
            .cancel_flag = &cancel,
            .provider_attempt_owner = .agent,
        };
        if (streamModelCompletion(provider, turn.allocator(), request)) |result| {
            var owned = result;
            owned.deinit(turn.allocator());
        } else |err| try std.testing.expectEqual(error.ConnectionResetByPeer, err);
    }
    var calls: [2]network_metrics.NetworkCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), network_metrics.snapshot(&calls));
    for (calls) |call| {
        try std.testing.expectEqualStrings("google", call.providerName());
        try std.testing.expectEqual(network_metrics.NetworkCallKind.gateway, call.kind);
    }
    try std.testing.expect(calls[1].isError());
    // A call that ended in an error got no reply, so it reported no usage.
    try std.testing.expectEqual(@as(?u32, null), calls[1].input_tokens);
    try std.testing.expectEqual(@as(?u32, null), calls[1].output_tokens);
}

/// What the provider said about a call that failed, masked as
/// `traceErrorMessage` masks it: an HTTP error's body, or the error event
/// that ended a stream with status 200. Null when the provider said nothing.
/// The trace and the saved call record both read it. The caller owns the
/// result.
pub fn providerFailureWords(alloc: Allocator, result: agent_stream_provider.Result, credential: ?[]const u8) !?[]u8 {
    switch (result) {
        .failed => |failure| {
            const status = failure.http_status orelse return null;
            const detail = failure.detail orelse return null;
            return try traceErrorMessage(alloc, status, detail, credential);
        },
        .completed => |completed| {
            const detail = completed.completion.provider_failure_detail orelse return null;
            return try maskedErrorDetail(alloc, detail, credential);
        },
    }
}

/// The provider's words for `/trace`, clipped the way fx shows them, with
/// the credential this call sent masked, when it sent one, and every token
/// of a known shape. Not every provider masks its error body, a provider can
/// quote a key back, and trace output gets pasted into chats, so this masks
/// it for every provider, in the whole body, with its JSON escapes decoded,
/// before the clip. The caller owns the result.
fn traceErrorMessage(alloc: Allocator, status: std.http.Status, detail: []const u8, credential: ?[]const u8) ![]u8 {
    const masked = try maskedErrorDetail(alloc, detail, credential);
    defer secret.zeroAndFree(alloc, masked);
    return gateway_error_format.formatHttpRecoveryDiagnostic(alloc, status, masked);
}

/// `detail` with `credential` and every token of a known shape masked. The
/// caller owns the result.
fn maskedErrorDetail(alloc: Allocator, detail: []const u8, credential: ?[]const u8) ![]u8 {
    var key_slot: [1][]const u8 = undefined;
    return chat_completions_protocol.redact_error_detail(alloc, detail, chat_completions_protocol.secretList(&key_slot, credential));
}

test "the trace's error message masks the key before clipping and after decoding" {
    const alloc = std.testing.allocator;
    const key = "fixture-secret-key";
    // A JSON escape hides the key from a search until the message is decoded.
    const escaped = try traceErrorMessage(alloc, .unauthorized, "{\"error\":{\"message\":\"key fixture\\u002dsecret\\u002dkey refused\"}}", key);
    defer alloc.free(escaped);
    try std.testing.expect(std.mem.find(u8, escaped, "refused") != null);
    try std.testing.expect(std.mem.find(u8, escaped, key) == null);
    // A long body clipped inside the key leaves a piece that no search
    // after clipping finds.
    var long: [700]u8 = @splat('x');
    @memcpy(long[578..][0..key.len], key);
    const clipped = try traceErrorMessage(alloc, .unauthorized, &long, key);
    defer alloc.free(clipped);
    try std.testing.expect(clipped.len < long.len);
    try std.testing.expect(std.mem.find(u8, clipped, "fixture") == null);
}

test "the trace's error message with no credential still masks a token of a known shape, decoded and before the clip" {
    const alloc = std.testing.allocator;
    // A body with no `error.message` is shown whole, escapes and all, so only
    // a mask after decoding finds these.
    const escaped = try traceErrorMessage(alloc, .unauthorized, "{\"detail\":\"token \\u0076ck_TraceLeak0123456789 and 1\\/\\/0gTraceRefresh0123456789abcdefg refused\"}", null);
    defer alloc.free(escaped);
    try std.testing.expect(std.mem.find(u8, escaped, "TraceLeak") == null);
    try std.testing.expect(std.mem.find(u8, escaped, "TraceRefresh") == null);
    try std.testing.expect(std.mem.find(u8, escaped, "token [redacted] and [redacted] refused") != null);
    // A token across the clip shows none of its bytes.
    var long: [700]u8 = @splat('x');
    const token = "vck_TraceClipLeak0123456789";
    long[580] = ' ';
    @memcpy(long[581..][0..token.len], token);
    long[581 + token.len] = ' ';
    const clipped = try traceErrorMessage(alloc, .unauthorized, &long, null);
    defer alloc.free(clipped);
    try std.testing.expect(std.mem.find(u8, clipped, "vck_") == null);
}

test "the trace's error message masks a JSON-escaped key before the clip of the decoded message splits it" {
    const alloc = std.testing.allocator;
    const key = "fixture-secret-key";
    const escaped_key = "fixture\\u002dsecret\\u002dkey";
    // The clip keeps 600 bytes of the decoded message, so some of these
    // starts split the key, and the clip keeps only its first bytes.
    for (560..600) |start| {
        errdefer std.debug.print("failed case: key at byte {d} of the message\n", .{start});
        const filler = try alloc.alloc(u8, start);
        defer alloc.free(filler);
        @memset(filler, 'x');
        const body = try alloc.print("{{\"error\":{{\"message\":\"{s}{s} refused\"}}}}", .{ filler, escaped_key });
        defer alloc.free(body);
        const message = try traceErrorMessage(alloc, .unauthorized, body, key);
        defer alloc.free(message);
        for (0..key.len - 3) |piece| try std.testing.expect(std.mem.find(u8, message, key[piece..][0..4]) == null);
    }
}

test "the trace's error message wipes the decoded key it masks" {
    var scan: testing_allocator.ReleaseScan = .{ .needle = "fixture-secret-key" };
    const message = try traceErrorMessage(scan.allocator(), .unauthorized, "{\"error\":{\"message\":\"key fixture\\u002dsecret\\u002dkey refused\"}}", "fixture-secret-key");
    scan.allocator().free(message);
    try scan.expectWiped();
}

fn failureMetricCode(kind: agent_stream_provider.FailureKind) u16 {
    return switch (kind) {
        .invalid_request => 400,
        .unauthorized => 401,
        .forbidden => 403,
        .request_too_large => 413,
        .rate_limited, .quota_exhausted => 429,
        .server_error => 500,
        .bad_gateway => 502,
        .unavailable => 503,
        .gateway_timeout => 504,
        .provider_error => 520,
    };
}

/// A reported token count clamped to the trace's range; null stays null, so an
/// unreported count is not read as zero.
fn clampTokenCount(value: ?u64) ?u32 {
    const t = value orelse return null;
    return @intCast(@min(t, std.math.maxInt(u32)));
}

pub const VisionToolMode = agent_stream_provider.VisionMode;

const ToolImageProjection = struct {
    messages: []const types.ChatMessage,
    /// True when at least one stored tool image was withheld from the request.
    stripped: bool,
};

/// Projects stored tool images into the request as `disposition` says, which
/// the image route core decided (`src/core/images/image_route.zig`). Withheld
/// images stay in the session image store, and each tool message that held
/// one says why and what the model can do instead, so the next step is never
/// a dead end.
pub fn projectToolImageMessages(
    alloc: Allocator,
    messages: []const types.ChatMessage,
    disposition: image_route.ToolImages,
    text_limit: usize,
) !ToolImageProjection {
    const notice: []const u8 = switch (disposition) {
        .none, .attached => return .{ .messages = messages, .stripped = false },
        .withheld_fallback => "[Tool images were retained but not sent: this model receives image input through the vision tool, not inline. Call vision with the image file's local path to inspect it.]\n",
        .withheld_dead_end => "[Tool images were retained but not sent: this model does not accept inline images and no vision fallback is available. Ask the user to attach the image directly or switch to a vision-capable model.]\n",
        .withheld_unknown => "[Tool images were retained but not sent: fx could not confirm image input support for this model (the model is not listed in the model catalog, or the catalog is unavailable). This can recover later in the session, so a retry may succeed; otherwise ask the user to attach the image directly.]\n",
    };
    var projected: ?[]types.ChatMessage = null;
    for (messages, 0..) |message, index| {
        var memory = message.tool_result_memory orelse continue;
        if (memory.tool_images.len == 0 and memory.tool_image_handle == null) continue;
        const out = projected orelse try alloc.dupe(types.ChatMessage, messages);
        projected = out;
        memory.tool_images = &.{};
        const content = message.content orelse "";
        const keep = @import("../../config/context_limits.zig").utf8PrefixLength(content, text_limit -| notice.len);
        memory.truncated = memory.truncated or keep < content.len;
        out[index].tool_result_memory = memory;
        out[index].content = try std.mem.concat(alloc, u8, &.{ notice[0..@min(notice.len, text_limit)], content[0..keep] });
    }
    return .{ .messages = projected orelse messages, .stripped = projected != null };
}

fn freeProjection(alloc: Allocator, projection: ToolImageProjection) void {
    if (!projection.stripped) return;
    for (projection.messages) |message| alloc.free(message.content.?);
    alloc.free(projection.messages);
}

const shot_messages = [_]types.ChatMessage{.{
    .role = .tool,
    .content = "shot",
    .tool_result_memory = .{ .tool_image_handle = @constCast("image-result-x") },
}};

test "projectToolImageMessages passes images through when they are attached" {
    const projected = try projectToolImageMessages(std.testing.allocator, &shot_messages, .attached, 1024);
    try std.testing.expect(!projected.stripped);
    try std.testing.expect(projected.messages.ptr == (&shot_messages).ptr);
}

test "projectToolImageMessages explains the vision fallback for non native models" {
    const alloc = std.testing.allocator;
    const projected = try projectToolImageMessages(alloc, &shot_messages, .withheld_fallback, 1024);
    defer freeProjection(alloc, projected);
    try std.testing.expect(projected.stripped);
    const memory = projected.messages[0].tool_result_memory.?;
    try std.testing.expectEqual(@as(usize, 0), memory.tool_images.len);
    try std.testing.expect(std.mem.startsWith(u8, projected.messages[0].content.?, "[Tool images were retained but not sent: this model receives image input through the vision tool"));
    try std.testing.expect(std.mem.find(u8, projected.messages[0].content.?, "shot") != null);
}

test "projectToolImageMessages tells the truth when the catalog is unavailable" {
    const alloc = std.testing.allocator;
    const projected = try projectToolImageMessages(alloc, &shot_messages, .withheld_unknown, 1024);
    defer freeProjection(alloc, projected);
    try std.testing.expect(projected.stripped);
    const content = projected.messages[0].content.?;
    try std.testing.expect(std.mem.find(u8, content, "could not confirm image input support") != null);
    try std.testing.expect(std.mem.find(u8, content, "does not support image input") == null);
}

test "projectToolImageMessages names the dead end when no fallback exists" {
    const alloc = std.testing.allocator;
    const projected = try projectToolImageMessages(alloc, &shot_messages, .withheld_dead_end, 1024);
    defer freeProjection(alloc, projected);
    try std.testing.expect(projected.stripped);
    try std.testing.expect(std.mem.find(u8, projected.messages[0].content.?, "no vision fallback is available") != null);
}

test "projectToolImageMessages leaves image free history untouched" {
    const messages = [_]types.ChatMessage{.{
        .role = .tool,
        .content = "plain",
    }};
    for ([_]image_route.ToolImages{ .none, .withheld_unknown }) |disposition| {
        const projected = try projectToolImageMessages(std.testing.allocator, &messages, disposition, 1024);
        try std.testing.expect(!projected.stripped);
        try std.testing.expect(projected.messages.ptr == (&messages).ptr);
    }
}

pub fn snapshotDynamicTools(alloc: Allocator, deps: *const @import("deps.zig").AgentRuntimeDeps, selected: *std.ArrayList(agent_stream_provider.DynamicFunctionTool)) ![]const agent_stream_provider.DynamicFunctionTool {
    var offered: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    errdefer offered.deinit(alloc);
    const count = selected.items.len;
    for (0..count) |index| {
        const tool = selected.items[index];
        if (tool.mcp_binding) |binding| {
            const snapshot = deps.snapshot_mcp_definition orelse continue;
            switch (try snapshot(deps.ctx, alloc, tool.name, binding)) {
                .current => {},
                .unavailable => continue,
                .updated => |definition| {
                    if (!std.mem.eql(u8, definition.name, tool.name) or definition.mcp_binding == null) return error.InvalidToolSchema;
                    try recordSelectedDynamicTool(alloc, selected, definition);
                    try offered.append(alloc, selected.items[index]);
                    continue;
                },
            }
        }
        try offered.append(alloc, tool);
    }
    return offered.toOwnedSlice(alloc);
}

pub fn recordSelectedDynamicTools(alloc: Allocator, tools: *std.ArrayList(agent_stream_provider.DynamicFunctionTool), execution: ToolExecutionResult) !void {
    for (execution.retired_dynamic_tool_names) |name| {
        for (tools.items, 0..) |tool, index| {
            if (std.mem.eql(u8, name, tool.name)) {
                _ = tools.orderedRemove(index);
                break;
            }
        }
    }
    for (execution.selected_dynamic_tools) |selected| try recordSelectedDynamicTool(alloc, tools, selected);
}

/// Adds or replaces one selected MCP definition. The parsed schema is
/// allocated in `alloc`, which must outlive every step that advertises it.
pub fn recordSelectedDynamicTool(alloc: Allocator, tools: *std.ArrayList(agent_stream_provider.DynamicFunctionTool), selected: @import("../../tooling/tool_mcp_runtime.zig").SelectedTool) !void {
    const name = selected.name;
    const schema_json = selected.schema_json;
    const schema = try std.json.parseFromSliceLeaky(
        std.json.Value,
        alloc,
        schema_json,
        .{},
    );
    if (schema != .object) return error.InvalidToolSchema;
    const schema_name = schema.object.get("name") orelse return error.InvalidToolSchema;
    const description = schema.object.get("description") orelse return error.InvalidToolSchema;
    const input_schema = schema.object.get("inputSchema") orelse return error.InvalidToolSchema;
    if (schema_name != .string or description != .string or input_schema != .object or
        !std.mem.eql(u8, schema_name.string, name))
    {
        return error.InvalidToolSchema;
    }
    for (tools.items) |*existing| {
        if (std.mem.eql(u8, existing.name, name)) {
            existing.description = description.string;
            existing.input_schema = input_schema;
            existing.mcp_binding = selected.mcp_binding;
            return;
        }
    }
    try tools.append(alloc, .{ .name = name, .description = description.string, .input_schema = input_schema, .mcp_binding = selected.mcp_binding });
}

pub fn gatewayHttpErrorDetail(
    alloc: Allocator,
    status: std.http.Status,
    detail: []const u8,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) Allocator.Error![]const u8 {
    if (@backingInt(status) != 413) return detail;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    writeGatewayHttpErrorDetail(&out.writer, detail, model, capabilities) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

fn writeGatewayHttpErrorDetail(
    writer: *std.Io.Writer,
    detail: []const u8,
    model: []const u8,
    capabilities: model_capabilities.Capabilities,
) std.Io.Writer.Error!void {
    if (detail.len > 0) try writer.print("{s}\n\n", .{detail});
    try writer.print("prompt_too_long=true\nmodel={s}\n", .{model});
    if (capabilities.context_window) |context_window| {
        try writer.print("context_window_tokens={d}\n", .{context_window});
    }
    if (capabilities.max_output_tokens) |max_output_tokens| {
        try writer.print("max_output_tokens={d}\n", .{max_output_tokens});
    }
    try writer.writeAll("Provider rejected the prompt as too large. Latest local tool evidence remains in session history/result handles; no local tool actions were replayed.");
}

test "gateway 413 detail reports selected model and only known limits" {
    const alloc = std.testing.allocator;
    const known = try gatewayHttpErrorDetail(
        alloc,
        .payload_too_large,
        "provider detail",
        "provider/large-model",
        .{ .context_window = 1_000_000, .max_output_tokens = 128_000 },
    );
    defer alloc.free(@constCast(known));

    try std.testing.expect(std.mem.find(u8, known, "provider detail") != null);
    try std.testing.expect(std.mem.find(u8, known, "model=provider/large-model") != null);
    try std.testing.expect(std.mem.find(u8, known, "context_window_tokens=1000000") != null);
    try std.testing.expect(std.mem.find(u8, known, "max_output_tokens=128000") != null);
    try std.testing.expect(std.mem.find(u8, known, "input_tokens=") == null);

    const unknown = try gatewayHttpErrorDetail(
        alloc,
        .payload_too_large,
        "",
        "provider/private-model",
        .{},
    );
    defer alloc.free(@constCast(unknown));
    try std.testing.expect(std.mem.find(u8, unknown, "model=provider/private-model") != null);
    try std.testing.expect(std.mem.find(u8, unknown, "context_window_tokens=") == null);
    try std.testing.expect(std.mem.find(u8, unknown, "max_output_tokens=") == null);
}

test "an unavailable provider fails before admission" {
    const Callbacks = struct {
        fn event(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };

    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var delivery = DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    var callback_ctx: u8 = 0;
    const result = streamModelCompletion(
        agent_stream_provider.unavailable_provider,
        alloc,
        .{
            .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &callback_ctx, .emit_fn = Callbacks.event },
            .cancel_flag = &cancel_flag,
        },
    );
    if (result) |_| return error.TestExpectedGatewayFailure else |_| {}
    try std.testing.expect(!attempt_evidence.provider_admitted);
}

test "caller admission publishes before provider attempt is admitted" {
    const CallerAdmission = struct {
        calls: usize = 0,
        attempt_evidence: *AttemptEvidence,

        fn admit(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            try std.testing.expect(!self.attempt_evidence.provider_admitted);
            self.calls += 1;
        }
    };
    const Provider = struct {
        opens: usize = 0,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.opens += 1;
            return .{ .completed = .{ .completion = .{ .finish_reason = .stop } } };
        }
    };
    const Callbacks = struct {
        fn event(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };

    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var delivery = DeliveryCertainty.init();
    var attempt_evidence: AttemptEvidence = .{};
    var caller_admission = CallerAdmission{ .attempt_evidence = &attempt_evidence };
    var provider: Provider = .{};
    var callback_ctx: u8 = 0;

    var result = try streamModelCompletion(
        .{ .context = &provider, .stream_fn = Provider.stream },
        alloc,
        .{
            .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
            .model = "test/model",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &callback_ctx, .emit_fn = Callbacks.event },
            .admission = .{ .context = &caller_admission, .admit_fn = CallerAdmission.admit },
            .cancel_flag = &cancel_flag,
        },
    );
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), caller_admission.calls);
    try std.testing.expectEqual(@as(usize, 1), provider.opens);
    try std.testing.expect(attempt_evidence.provider_admitted);
}

test "caller admission failure prevents request open" {
    const CallerAdmission = struct {
        calls: usize = 0,

        fn admit(raw: *anyopaque) !void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            return error.InFlightPublicationFailed;
        }
    };
    const Provider = struct {
        opens: usize = 0,

        fn stream(
            raw: ?*anyopaque,
            _: Allocator,
            request: agent_stream_provider.ModelRequest,
        ) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.opens += 1;
            return .{ .completed = .{ .completion = .{ .finish_reason = .stop } } };
        }
    };
    const Callbacks = struct {
        fn event(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };

    const alloc = std.testing.allocator;
    var cancel_flag = std.atomic.Value(bool).init(false);
    var delivery = DeliveryCertainty.init();
    var attempt_evidence: AttemptEvidence = .{};
    var caller_admission: CallerAdmission = .{};
    var provider: Provider = .{};
    var callback_ctx: u8 = 0;

    try std.testing.expectError(
        error.InFlightPublicationFailed,
        streamModelCompletion(
            .{ .context = &provider, .stream_fn = Provider.stream },
            alloc,
            .{
                .credential = .{ .direct = .{ .secret_bytes = "test-key" } },
                .model = "test/model",
                .retry_count = 1,
                .messages = &.{},
                .tool_choice = .auto,
                .provider_options = .{},
                .trace_ctx = .{},
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &attempt_evidence,
                .events = .{ .context = &callback_ctx, .emit_fn = Callbacks.event },
                .admission = .{ .context = &caller_admission, .admit_fn = CallerAdmission.admit },
                .cancel_flag = &cancel_flag,
            },
        ),
    );

    try std.testing.expectEqual(@as(usize, 1), caller_admission.calls);
    try std.testing.expectEqual(@as(usize, 0), provider.opens);
    try std.testing.expect(!attempt_evidence.provider_admitted);
}

test "selected MCP schemas replace old definitions without duplicate names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var tools: std.ArrayList(agent_stream_provider.DynamicFunctionTool) = .empty;
    try recordSelectedDynamicTools(alloc, &tools, .{
        .model_output = "selected",
        .selected_dynamic_tools = &.{
            .{ .name = "mcp_fixture_lookup", .schema_json =
            \\{"name":"mcp_fixture_lookup","description":"Lookup","inputSchema":{"type":"object","properties":{"old_value":{"type":"string"}}}}
            },
            .{ .name = "mcp_fixture_other", .schema_json =
            \\{"name":"mcp_fixture_other","description":"Other","inputSchema":{"type":"object"}}
            },
        },
    });
    try recordSelectedDynamicTools(alloc, &tools, .{
        .model_output = "selected",
        .selected_dynamic_tools = &.{.{ .name = "mcp_fixture_lookup", .schema_json =
        \\{"name":"mcp_fixture_lookup","description":"Updated lookup","inputSchema":{"type":"object","properties":{"new_value":{"type":"string"}}}}
        }},
    });
    try std.testing.expectEqual(@as(usize, 2), tools.items.len);
    try std.testing.expectEqualStrings("Updated lookup", tools.items[0].description);
    const properties = tools.items[0].input_schema.object.get("properties").?.object;
    try std.testing.expect(properties.contains("new_value"));
    try std.testing.expect(!properties.contains("old_value"));
}

test "gatewayHttpErrorDetail allocation sweep returns OutOfMemory and never WriteFailed" {
    const Sweep = struct {
        fn run(alloc: Allocator) !void {
            const detail = gatewayHttpErrorDetail(
                alloc,
                .payload_too_large,
                "provider detail",
                "provider/large-model",
                .{ .context_window = 1_000_000, .max_output_tokens = 128_000 },
            ) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                return err;
            };
            defer alloc.free(@constCast(detail));
            try std.testing.expect(std.mem.find(u8, detail, "prompt_too_long=true") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{});
}

test "forged frame cutoff: stopped_by_cut normalizes to completed without error or cancel" {
    const alloc = std.testing.allocator;
    const Fake = struct {
        mode: enum { cancelled_err, completed_null_with_local, both_flags } = .cancelled_err,
        stop_flag: *std.atomic.Value(bool),
        cancel_flag: *std.atomic.Value(bool),
        end_cancelled: ?bool = null,
        end_error: ?[]const u8 = null,
        fn observe(raw: *anyopaque, _: usize, event: observation.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (event == .model_end) {
                self.end_cancelled = event.model_end.cancelled;
                self.end_error = event.model_end.error_name;
            }
        }
        fn stream(raw: ?*anyopaque, req_alloc: Allocator, request: agent_stream_provider.ModelRequest) !StreamResult {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try request.admission.admit();
            self.stop_flag.store(true, .seq_cst);
            switch (self.mode) {
                .cancelled_err => return error.Cancelled,
                .both_flags => {
                    self.cancel_flag.store(true, .seq_cst);
                    return error.Cancelled;
                },
                .completed_null_with_local => {
                    const calls = try req_alloc.alloc(types.ToolCall, 1);
                    calls[0] = .{
                        .id = try req_alloc.dupe(u8, "c1"),
                        .name = try req_alloc.dupe(u8, "read_file"),
                        .arguments_json = try req_alloc.dupe(u8, "{}"),
                    };
                    return .{ .completed = .{
                        .completion = .{
                            .finish_reason = null,
                            .finish_reason_raw = types.ProviderFinishRaw.init("content_filter"),
                            .provider_failure_cause = .non_retryable,
                            .provider_failure_detail = try req_alloc.dupe(u8, "residual error"),
                            .tool_calls = calls,
                        },
                        .ownership = .owned,
                    } };
                },
            }
        }
        fn emit(_: *anyopaque, _: agent_stream_provider.Event) void {}
    };
    var stop_flag = std.atomic.Value(bool).init(false);
    var cancel_flag = std.atomic.Value(bool).init(false);
    var fake: Fake = .{ .stop_flag = &stop_flag, .cancel_flag = &cancel_flag };
    var observer = observation.Observer{ .sink = .{ .context = &fake, .emit_fn = Fake.observe } };
    const req = struct {
        fn make(f: *Fake, obs: *observation.Observer, delivery: *DeliveryCertainty, evidence: *AttemptEvidence) agent_stream_provider.ModelRequest {
            return .{
                .observer = obs,
                .credential = .{ .direct = .{ .secret_bytes = "k", .source = .ai_gateway_api_key } },
                .model = "fixture-model",
                .retry_count = 0,
                .messages = &.{},
                .tool_choice = .auto,
                .provider_options = .{},
                .trace_ctx = .{},
                .content_capture_limit = null,
                .delivery = delivery,
                .attempt_evidence = evidence,
                .events = .{ .context = f, .emit_fn = Fake.emit },
                .cancel_flag = f.cancel_flag,
                .stop_flag = f.stop_flag,
            };
        }
    }.make;

    // 1. Mid-stream error.Cancelled with stop_flag only -> .completed (.stop), cancelled=false, error_name=null.
    var delivery = DeliveryCertainty.init();
    var evidence: AttemptEvidence = .{};
    var r1 = try streamModelCompletion(.{ .context = &fake, .stream_fn = Fake.stream }, alloc, req(&fake, &observer, &delivery, &evidence));
    defer r1.deinit(alloc);
    try std.testing.expect(r1 == .completed);
    try std.testing.expectEqual(@as(?types.ProviderFinishReason, .stop), r1.completed.completion.finish_reason);
    try std.testing.expectEqual(@as(?bool, false), fake.end_cancelled);
    try std.testing.expectEqual(@as(?[]const u8, null), fake.end_error);
    try std.testing.expect(evidence.stopped_by_cut);
    try std.testing.expect(evidence.stopped_before_finish);

    // 2. .completed with finish_reason=null and local tool call -> local tool stripped, dropped_local_tool_calls=true.
    stop_flag.store(false, .seq_cst);
    fake.mode = .completed_null_with_local;
    fake.end_cancelled = null;
    fake.end_error = null;
    delivery = DeliveryCertainty.init();
    evidence = .{};
    var r2 = try streamModelCompletion(.{ .context = &fake, .stream_fn = Fake.stream }, alloc, req(&fake, &observer, &delivery, &evidence));
    defer r2.deinit(alloc);
    try std.testing.expect(r2 == .completed);
    try std.testing.expectEqual(@as(?types.ProviderFinishReason, .stop), r2.completed.completion.finish_reason);
    try std.testing.expectEqualStrings("", r2.completed.completion.finish_reason_raw.slice());
    try std.testing.expectEqual(@as(?types.ProviderFailureCause, null), r2.completed.completion.provider_failure_cause);
    try std.testing.expectEqual(@as(?[]const u8, null), r2.completed.completion.provider_failure_detail);
    try std.testing.expectEqual(@as(usize, 0), r2.completed.completion.tool_calls.len);
    try std.testing.expect(evidence.dropped_local_tool_calls);
    try std.testing.expectEqual(types.ProviderCompletionDisposition.completed, types.classifyProviderCompletion(r2.completed.completion));

    // 3. Both stop_flag and cancel_flag set -> user cancel wins (error.Cancelled).
    stop_flag.store(false, .seq_cst);
    fake.mode = .both_flags;
    delivery = DeliveryCertainty.init();
    evidence = .{};
    try std.testing.expectError(error.Cancelled, streamModelCompletion(.{ .context = &fake, .stream_fn = Fake.stream }, alloc, req(&fake, &observer, &delivery, &evidence)));
    try std.testing.expect(!evidence.stopped_by_cut);
    try std.testing.expectEqual(@as(?bool, true), fake.end_cancelled);
}
