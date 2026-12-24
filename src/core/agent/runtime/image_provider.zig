const std = @import("std");
const observation = @import("observation.zig");
const agent_stream_provider = @import("../stream_provider.zig");
const image_attachments = @import("../../images/image_attachments.zig");
const types = @import("../../shared/types.zig");
const model_capabilities = @import("../../config/model_capabilities.zig");
const debug_trace = @import("../../shared/debug_trace.zig");
const io_mod = @import("../../shared/io.zig");
const experiment_build = @import("../../config/experiment_build.zig");
const model_call_record = @import("model_call_record.zig");
const text_completion = @import("text_completion.zig");
const runtime_gateway_step = @import("gateway_step.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;

/// The model that reads images for the vision tool unless the caller names
/// another.
pub const default_model = "google/gemini-2.5-flash";

pub const Request = struct {
    model: []const u8 = default_model,
    observer: ?*observation.Observer = null,
    parent_call_id: ?[]const u8 = null,
    stream_provider: agent_stream_provider.Provider,
    api_key: []const u8,
    credential_source: ?types.CredentialSource = null,
    gateway_team: ?[]const u8,
    session_id: ?[]const u8 = null,
    agent_trace: ?agent_stream_provider.AgentTrace = null,
    retry_count: usize,
    cancel_flag: *std.atomic.Value(bool),
    trace_ctx: debug_trace.TraceContext,
    capture_limit_bytes: usize,
    response_format: agent_stream_provider.StructuredResponseFormat,
    /// The session's AI Gateway routing; the request sends what a side
    /// request sends.
    gateway_routing: model_capabilities.GatewayRouting = .{},
    model_calls: ?model_call_record.Sink,
    usage_sink: ?text_completion.UsageSink,
};

pub const Result = struct {
    text: []u8,
    observed_bytes: usize,
    usage: types.ToolUsage,

    pub fn deinit(self: *Result, alloc: Allocator) void {
        alloc.free(self.text);
        self.* = undefined;
    }
};

pub fn inspect(
    alloc: Allocator,
    system_prompt: []const u8,
    user_prompt: []const u8,
    images: []const image_attachments.VerifiedSnapshot,
    request: Request,
) !Result {
    const instructions = [_]ChatMessage{.{ .role = .system, .content = system_prompt }};
    const messages = [_]ChatMessage{.{ .role = .user, .content = user_prompt }};
    var capture = StreamCapture{
        .alloc = alloc,
        .max_bytes = request.capture_limit_bytes,
    };
    defer capture.deinit();
    var delivery = runtime_gateway_step.DeliveryCertainty.init();
    var attempt_evidence: agent_stream_provider.AttemptEvidence = .{};
    const started_ms = io_mod.milliTimestamp();
    var streamed = runtime_gateway_step.streamModelCompletion(
        request.stream_provider,
        alloc,
        .{
            .observer = request.observer,
            .parent_call_id = request.parent_call_id,
            .purpose = .vision,
            .credential = if (request.credential_source == .host_managed)
                .host_managed
            else
                .{ .direct = .{
                    .secret_bytes = request.api_key,
                    .source = request.credential_source orelse .ai_gateway_api_key,
                    .tenant_context = request.gateway_team,
                } },
            .session_id = request.session_id,
            .agent_trace = request.agent_trace,
            .model = request.model,
            .retry_count = request.retry_count,
            .instructions = &instructions,
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = request.gateway_routing.apply(.{}, .side),
            .budget = .{ .cancel_flag = request.cancel_flag },
            .verified_images = images,
            .response_format = request.response_format,
            .trace_ctx = request.trace_ctx,
            .content_capture_limit = request.capture_limit_bytes,
            .delivery = &delivery,
            .attempt_evidence = &attempt_evidence,
            .events = .{ .context = &capture, .emit_fn = onEvent },
            .cancel_flag = request.cancel_flag,
        },
    ) catch |err| {
        const cancelled = err == error.Cancelled or request.cancel_flag.load(.seq_cst);
        if (comptime experiment_build.included) {
            if (cancelled) if (attempt_evidence.stopped_receipt) |stopped| {
                if (request.usage_sink) |sink| sink.recordStopped(&stopped);
            };
        }
        if (request.model_calls) |sink| sink.record(model_call_record.ofError(
            sink.provider,
            request.model,
            .vision,
            started_ms,
            io_mod.milliTimestamp(),
            cancelled,
            err,
        ));
        return err;
    };
    defer streamed.deinit(alloc);

    const stop_requested = request.cancel_flag.load(.seq_cst);
    if (request.model_calls) |sink| {
        var detail_arena = std.heap.ArenaAllocator.init(alloc);
        defer detail_arena.deinit();
        var record = model_call_record.ofSinkResult(sink, request.model, .vision, started_ms, io_mod.milliTimestamp(), &streamed, stop_requested);
        if (record.outcome == .failed) {
            const cred: ?[]const u8 = if (request.credential_source == .host_managed) null else request.api_key;
            // OOM drops only failure_detail; keep the settled call record.
            if (runtime_gateway_step.providerFailureWords(detail_arena.allocator(), streamed, cred) catch null) |words| {
                record.failure_detail = model_call_record.failureDetail(detail_arena.allocator(), words) catch null;
            }
        }
        sink.record(record);
    }
    if (request.usage_sink) |sink| switch (streamed) {
        .completed => |completed| {
            const receipt = completed.completion.receipt();
            if (!stop_requested) {
                sink.record(&receipt);
            } else if (comptime experiment_build.included) {
                const stopped = attempt_evidence.stopped_receipt orelse receipt;
                sink.recordStopped(&stopped);
            }
        },
        .failed => {},
    };

    if (stop_requested) return error.Cancelled;
    if (std.meta.activeTag(streamed) == .failed) return error.ImageProviderUnavailable;
    if (capture.failed) return error.OutOfMemory;
    const completion = streamed.completed.completion;

    const tool_usage = types.ToolUsage{
        .input_tokens = completion.usage.input_tokens orelse 0,
        .output_tokens = completion.usage.output_tokens orelse 0,
    };
    if (capture.saw_content) {
        return .{
            .text = try capture.takeText(),
            .observed_bytes = capture.observed_bytes,
            .usage = tool_usage,
        };
    }
    if (completion.content) |content| {
        const retained_len = @min(content.len, request.capture_limit_bytes);
        return .{
            .text = try alloc.dupe(u8, content[0..retained_len]),
            .observed_bytes = content.len,
            .usage = tool_usage,
        };
    }
    return error.InvalidProviderResponse;
}

const StreamCapture = struct {
    alloc: Allocator,
    text: std.ArrayList(u8) = .empty,
    failed: bool = false,
    max_bytes: usize,
    observed_bytes: usize = 0,
    saw_content: bool = false,

    fn deinit(self: *StreamCapture) void {
        self.text.deinit(self.alloc);
        self.text = .empty;
    }

    fn takeText(self: *StreamCapture) ![]u8 {
        return self.text.toOwnedSlice(self.alloc);
    }
};

fn onContentChunk(raw: *anyopaque, chunk: []const u8) void {
    const capture: *StreamCapture = @ptrCast(@alignCast(raw));
    capture.saw_content = capture.saw_content or chunk.len > 0;
    capture.observed_bytes +|= chunk.len;
    const remaining = capture.max_bytes -| capture.text.items.len;
    capture.text.appendSlice(capture.alloc, chunk[0..@min(chunk.len, remaining)]) catch {
        capture.failed = true;
    };
}

fn onEvent(raw: *anyopaque, event: agent_stream_provider.Event) void {
    switch (event) {
        .content_delta => |chunk| onContentChunk(raw, chunk),
        else => {},
    }
}

test "shared image provider capture counts all streamed bytes while retaining its bound" {
    var capture = StreamCapture{
        .alloc = std.testing.allocator,
        .max_bytes = 4,
    };
    defer capture.deinit();

    onContentChunk(@ptrCast(&capture), "abc");
    onContentChunk(@ptrCast(&capture), "二xyz");

    try std.testing.expectEqual(@as(usize, "abc二xyz".len), capture.observed_bytes);
    try std.testing.expectEqualStrings("abc\xe4", capture.text.items);
}

test "image_provider.inspect records model_call and usage_sink on success, failure, error, cancel, and empty reply" {
    const alloc = std.testing.allocator;
    const session_usage = @import("../../session_usage/session_usage.zig");
    const experiments = @import("../../config/experiments.zig");
    const model_call_record_mod = @import("model_call_record.zig");
    const text_completion_mod = @import("text_completion.zig");
    const Mode = enum { ok, failed, err_transport, err_cancel, empty };
    const Fake = struct {
        mode: Mode,
        stopped_receipt: session_usage.Receipt,
        fn stream(raw: ?*anyopaque, _: Allocator, req: agent_stream_provider.ModelRequest) anyerror!agent_stream_provider.Result {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            try req.admission.admit();
            return switch (self.mode) {
                .ok => .{ .completed = .{ .ownership = .borrowed, .completion = .{ .finish_reason = .stop, .content = "{}", .generation_id = "gen_ok", .usage = .{ .input_tokens = 9, .output_tokens = 3 } } } },
                .failed => .{ .failed = .{ .ownership = .borrowed, .kind = .provider_error, .http_status = .internal_server_error, .detail = @constCast("bad key sk-secret-1234567890") } },
                .err_transport => error.ConnectionResetByPeer,
                .err_cancel => {
                    req.attempt_evidence.stopped_receipt = self.stopped_receipt;
                    req.budget.?.cancel_flag.?.store(true, .seq_cst);
                    return error.Cancelled;
                },
                .empty => .{ .completed = .{ .ownership = .borrowed, .completion = .{ .finish_reason = .stop, .usage = .{ .input_tokens = 4 } } } },
            };
        }
    };
    const Sinks = struct {
        calls: usize = 0,
        last_outcome: ?types.ModelCallOutcome = null,
        last_purpose: ?types.ModelCallPurpose = null,
        last_detail: ?[]u8 = null,
        usage_count: usize = 0,
        stopped_count: usize = 0,
        fn onCall(raw: *anyopaque, rec: types.ModelCallRecord) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.calls += 1;
            self.last_outcome = rec.outcome;
            self.last_purpose = rec.purpose;
            if (self.last_detail) |d| alloc.free(d);
            self.last_detail = if (rec.failure_detail) |d| alloc.dupe(u8, d) catch null else null;
        }
        fn onUsage(raw: *anyopaque, _: *const session_usage.Receipt) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).usage_count += 1;
        }
        fn onStopped(raw: *anyopaque, _: *const session_usage.Receipt) void {
            @as(*@This(), @ptrCast(@alignCast(raw))).stopped_count += 1;
        }
    };
    const prev_provider_usage = experiments.on(.provider_usage);
    experiments.forceForTest(.provider_usage, true);
    defer experiments.forceForTest(.provider_usage, prev_provider_usage);
    var fake: Fake = .{ .mode = .ok, .stopped_receipt = .init(.{ .input_tokens = 7 }, .{ .reported = .{ .unit = .usd, .value = try session_usage.parseDecimal("0.002") } }, "gen_stop") };
    var provider = agent_stream_provider.unavailable_provider;
    provider.context = &fake;
    provider.stream_fn = Fake.stream;
    const cases = [_]struct { mode: Mode, outcome: types.ModelCallOutcome, usage: usize, stopped: usize }{
        .{ .mode = .ok, .outcome = .completed, .usage = 1, .stopped = 0 },
        .{ .mode = .failed, .outcome = .failed, .usage = 0, .stopped = 0 },
        .{ .mode = .err_transport, .outcome = .failed, .usage = 0, .stopped = 0 },
        .{ .mode = .err_cancel, .outcome = .cancelled, .usage = 0, .stopped = 1 },
        .{ .mode = .empty, .outcome = .completed, .usage = 1, .stopped = 0 },
    };
    for (cases) |tc| {
        fake.mode = tc.mode;
        var sinks: Sinks = .{};
        defer if (sinks.last_detail) |d| alloc.free(d);
        var cancel = std.atomic.Value(bool).init(false);
        const call_sink: model_call_record_mod.Sink = .{ .context = &sinks, .record_fn = Sinks.onCall, .provider = "gateway" };
        const usage_sink: text_completion_mod.UsageSink = .{ .context = &sinks, .record_fn = Sinks.onUsage, .record_stopped_fn = Sinks.onStopped };
        const res = inspect(alloc, "sys", "usr", &.{}, .{
            .stream_provider = provider,
            .api_key = "sk-secret-1234567890",
            .gateway_team = null,
            .retry_count = 0,
            .cancel_flag = &cancel,
            .trace_ctx = .{ .turn_id = 3, .step_id = 2 },
            .capture_limit_bytes = 64,
            .response_format = .{ .name = "v", .description = "v", .schema = .null },
            .model_calls = call_sink,
            .usage_sink = usage_sink,
        });
        if (tc.mode == .ok) {
            var ok = try res;
            ok.deinit(alloc);
        } else {
            try std.testing.expectError(switch (tc.mode) {
                .failed => error.ImageProviderUnavailable,
                .err_transport => error.ConnectionResetByPeer,
                .err_cancel => error.Cancelled,
                .empty => error.InvalidProviderResponse,
                .ok => unreachable,
            }, res);
        }
        try std.testing.expectEqual(@as(usize, 1), sinks.calls);
        try std.testing.expectEqual(@as(?types.ModelCallPurpose, .vision), sinks.last_purpose);
        try std.testing.expectEqual(@as(?types.ModelCallOutcome, tc.outcome), sinks.last_outcome);
        try std.testing.expectEqual(tc.usage, sinks.usage_count);
        try std.testing.expectEqual(tc.stopped, sinks.stopped_count);
        if (tc.mode == .failed) {
            try std.testing.expect(sinks.last_detail != null);
            try std.testing.expect(std.mem.find(u8, sinks.last_detail.?, "sk-secret-1234567890") == null);
        }
    }
}
