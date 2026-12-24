const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const grok_session = @import("../core/auth/grok_session.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const testing_listener = @import("../core/shared/testing_listener.zig");
const types = @import("../core/shared/types.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const gateway_client = @import("client.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const responses_protocol = @import("responses_protocol.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse_stream = @import("sse.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

const Allocator = std.mem.Allocator;
const endpoint = "https://cli-chat-proxy.grok.com/v1/responses";
// The proxy gates this as Grok wire compatibility; fx identifies itself separately below.
const versions = @import("../core/gateway/provider_versions.zig");
const e2e_endpoint_env = "FX_TEST_XAI_GROK_RESPONSES_URL";
const max_error_body_bytes: usize = 256 * 1024;
const max_sse_line_bytes: usize = 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
    .build_request_fn = buildRequestForProvider,
    .project_replay_fn = responses_protocol.selectReplayParts,
    // Grok's own replies bind nothing, but a session can keep Claude's or
    // GPT's from before a switch, and fx's own summary here keeps none of them.
    .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
    .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
};

test "Grok replies bind no reasoning, but the kept replies of Claude 4.6 and GPT-6 on do" {
    // A session can hold replies other routes wrote before a switch to Grok.
    for ([_][]const u8{ "grok-4.20", "grok-4.5", "xai/grok-4", "gemini-4-hydrogen", "claude-sonnet-4-5-20250929", "gpt-5.4-mini" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(!agent_stream_provider.bindsReasoning(model));
    }
    for ([_][]const u8{ "anthropic/claude-opus-4.6", "claude-opus-4-6", "claude-sonnet-4.6", "openai/gpt-6.1-sol", "gpt-6.1-sol" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(agent_stream_provider.bindsReasoning(model));
    }
    try std.testing.expect(agent_stream_provider.providerCompaction("anthropic/claude-opus-4.6") == null);
}

/// Rejects a model id that could not travel in a request header.
pub fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > durable_model.max_bytes) return error.InvalidXaiGrokModel;
    for (model) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidXaiGrokModel;
    }
}

test "validateModel accepts a model id up to the durable model bound and refuses a longer one" {
    const accepted: [1024]u8 = @splat('m');
    try validateModel(&accepted);
    const refused: [1025]u8 = @splat('m');
    try std.testing.expectError(error.InvalidXaiGrokModel, validateModel(&refused));
}

pub fn buildRequest(
    alloc: Allocator,
    request: stream_provider.RequestData,
) ![]u8 {
    try request.validatePrompt();
    try validateModel(request.model);
    const budget: image_attachments.CaptureBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        .{};
    try budget.check();
    const projected = try types.projectProviderReplay(alloc, request.messages, .{ .provider = .grok, .model = request.model });
    defer if (projected) |messages| alloc.free(messages);
    if (projected != null) debug_trace.logf("gateway", "provider_replay_omitted provider=grok reason=source_mismatch", .{});

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer instructions.deinit();
    for (request.instructions) |instruction| {
        const text = instruction.content.?;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }
    if (instructions.written().len == 0) try instructions.writer.writeAll("You are a helpful assistant.");

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try text_utils.writeJsonCompact(request.model, writer);
    try writer.writeAll(",\"store\":false,\"stream\":true,\"instructions\":");
    try text_utils.writeJsonCompact(instructions.written(), writer);
    try writer.writeAll(",\"input\":[");
    try writeResponsesInput(writer, std.heap.c_allocator, projected orelse request.messages, request.verified_images, budget);
    try writer.writeByte(']');

    const tool_count = try responses_protocol.writeTools(writer, alloc, request.tools);
    if (tool_count > 0) {
        try writer.writeAll(",\"tool_choice\":");
        try text_utils.writeJsonCompact(request.tool_choice.label(), writer);
        try writer.writeAll(",\"parallel_tool_calls\":true");
    }
    try writer.writeAll(",\"include\":[\"reasoning.encrypted_content\"]");
    try writer.writeAll(",\"text\":{\"verbosity\":\"low\"");
    if (request.response_format) |format| {
        if (format.schema != .object) return error.InvalidStructuredResponseSchema;
        try writer.writeAll(",\"format\":{\"type\":\"json_schema\",\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        try writer.writeAll(",\"description\":");
        try text_utils.writeJsonCompact(format.description, writer);
        try writer.writeAll(",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeAll(",\"strict\":true}");
    }
    try writer.writeByte('}');

    if (request.provider_options.reasoning) |effort| {
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try text_utils.writeJsonCompact(effort.label(), writer);
        try writer.writeAll(",\"summary\":\"auto\"}");
    }
    // xAI exposes Fast mode as its priority service tier; the subscription
    // proxy accepts the parameter endpoint-wide, independent of the model.
    if (request.provider_options.fast) try writer.writeAll(",\"service_tier\":\"priority\"");
    if (request.max_output_tokens) |limit| try writer.print(",\"max_output_tokens\":{d}", .{limit});
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

fn buildRequestForProvider(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.RequestData,
) anyerror![]u8 {
    return buildRequest(alloc, request);
}

fn writeResponsesInput(
    writer: *std.Io.Writer,
    alloc: Allocator,
    messages: []const types.ChatMessage,
    images: ?[]const image_attachments.VerifiedSnapshot,
    budget: image_attachments.CaptureBudget,
) !void {
    return responses_protocol.writeInput(writer, alloc, messages, images, .{
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    }, budget) catch |err| switch (err) {
        error.ProviderStateTooLarge => error.XaiGrokProviderStateTooLarge,
        error.InvalidProviderState => error.InvalidXaiGrokProviderState,
        error.ToolCallLimitExceeded => error.XaiGrokToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.XaiGrokToolArgumentsTooLarge,
        else => err,
    };
}

fn streamCompletion(
    _: ?*anyopaque,
    alloc: Allocator,
    request: stream_provider.ModelRequest,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    if (!acceptsCredential(request.credential)) {
        return stream_provider.failResult(error.GrokSubscriptionCredentialRequired);
    }
    if (request.credential.credentialSource() != .host_managed) {
        const account_id = request.credential.accountId() orelse
            return stream_provider.failResult(error.GrokSubscriptionAccountRequired);
        if (!grok_session.validAccountId(account_id)) {
            return stream_provider.failResult(error.InvalidGrokSubscriptionAccount);
        }
    }
    try validateModel(request.model);
    const payload = request.prepared_request_body orelse
        try buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    var result = streamPrepared(alloc, request, payload) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        if (requestDeadlineExpired(request)) return stream_provider.failResult(error.Timeout);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
    if (requestDeadlineExpired(request)) {
        result.deinit(alloc);
        return stream_provider.failResult(error.Timeout);
    }
    return result;
}

fn requestDeadlineExpired(request: stream_provider.ModelRequest) bool {
    const deadline = request.deadline orelse return false;
    const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), deadline.clock);
    return !std.Io.Clock.Timestamp.compare(now, .lt, deadline);
}

/// True for the credentials a Grok request may use: a Grok subscription, or a
/// host that authorizes the request itself.
fn acceptsCredential(lease: stream_provider.CredentialLease) bool {
    const source = lease.credentialSource() orelse return false;
    return source == .grok_subscription or source == .host_managed;
}

/// The Responses endpoint, or a loopback test endpoint from the environment.
/// Borrowed; static or environment-owned.
pub fn responsesEndpoint() error{InvalidE2EXaiGrokEndpoint}![]const u8 {
    const override = io_mod.getenv(e2e_endpoint_env) orelse return endpoint;
    if (!gateway_client.isLoopbackHttpUrl(override)) return error.InvalidE2EXaiGrokEndpoint;
    return override;
}

pub const max_extra_headers = 8;

const HeaderOptions = struct {
    /// Sends the subscription proxy's token-auth headers.
    subscription: bool,
    client_version: ?[]const u8 = null,
    /// Omitted when the host adds the account along with its credentials.
    account_id: ?[]const u8 = null,
    model: []const u8,
    session_id: ?[]const u8 = null,
};

/// Writes the Grok headers other than authorization and content type into
/// `buf` and returns the used prefix. Values are borrowed from `options`.
pub fn extraHeaders(buf: *[max_extra_headers]std.http.Header, options: HeaderOptions) []std.http.Header {
    var count: usize = 0;
    buf[count] = .{ .name = "accept", .value = "text/event-stream" };
    count += 1;
    if (options.subscription) {
        buf[count] = .{ .name = "X-XAI-Token-Auth", .value = "xai-grok-cli" };
        count += 1;
        buf[count] = .{ .name = "x-authenticateresponse", .value = "authenticate-response" };
        count += 1;
    }
    if (options.client_version) |version| {
        buf[count] = .{ .name = "x-grok-client-version", .value = version };
        count += 1;
    }
    buf[count] = .{ .name = "x-grok-client-identifier", .value = "fx" };
    count += 1;
    buf[count] = .{ .name = "x-grok-model-override", .value = options.model };
    count += 1;
    if (options.account_id) |account_id| {
        buf[count] = .{ .name = "x-grok-user-id", .value = account_id };
        count += 1;
    }
    if (options.session_id) |session_id| if (session_id.len > 0) {
        buf[count] = .{ .name = "x-grok-conv-id", .value = session_id };
        count += 1;
    };
    return buf[0..count];
}

const RequestAuthHeaders = struct {
    authorization: ?[]u8 = null,
    account_id: ?[]const u8 = null,
    include_subscription_headers: bool = false,

    fn deinit(self: *RequestAuthHeaders, alloc: Allocator) void {
        if (self.authorization) |value| secret.zeroAndFree(alloc, value);
        self.* = .{};
    }
};

fn requestAuthHeaders(alloc: Allocator, auth: stream_provider.CredentialLease) !RequestAuthHeaders {
    return switch (auth) {
        .host_managed => .{},
        .direct => |direct| .{
            .authorization = try secret.allocPrint(alloc, "Bearer {s}", .{direct.secret_bytes}),
            .account_id = direct.account_id,
            .include_subscription_headers = true,
        },
    };
}

pub fn streamPrepared(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,
) !stream_provider.Result {
    if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
    var auth_headers = try requestAuthHeaders(alloc, request.credential);
    defer auth_headers.deinit(alloc);
    const request_endpoint = responsesEndpoint() catch |err| return stream_provider.failResult(err);
    const uri = try std.Uri.parse(request_endpoint);

    var extra_headers_buf: [max_extra_headers]std.http.Header = undefined;
    const extra_headers = extraHeaders(&extra_headers_buf, .{
        .subscription = auth_headers.include_subscription_headers,
        .client_version = if (auth_headers.include_subscription_headers) versions.grok_client_version else null,
        .account_id = auth_headers.account_id,
        .model = request.model,
        .session_id = request.session_id,
    });

    const connect_clock: std.Io.Clock = if (request.deadline) |deadline| deadline.clock else .awake;
    var connect_deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = connect_clock,
        .raw = .fromMilliseconds(connect_timeout_ms),
    });
    if (request.deadline) |deadline| {
        if (std.Io.Clock.Timestamp.compare(deadline, .lt, connect_deadline)) {
            connect_deadline = deadline;
        }
    }
    try request.admission.admit();
    var opened = try gateway_client.openBoundedPost(request.cancel_flag, connect_deadline, .{
        .uri = uri,
        .authorization = auth_headers.authorization,
        .extra_headers = extra_headers,
    });
    defer opened.deinit();
    const http_request = &opened.request;
    const stall_timeout_ms = gateway_client.ConnectionWatch.bodyStallTimeoutMs(request.deadline);
    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = stall_timeout_ms,
        .no_data_timeout_ms = gateway_client.ConnectionWatch.bodyNoDataTimeoutMs(request.deadline, stall_timeout_ms, request.cap_ping_only),
    });
    defer watch.stop();
    if (http_request.connection) |connection|
        try watch.start(request.cancel_flag, request.deadline, connection.stream_writer.stream);
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    http_request.transfer_encoding = .{ .content_length = payload.len };
    var send_buffer: [8192]u8 = undefined;
    if (!request.delivery.beginDelivery()) return error.Cancelled;
    gateway_client.sendRequestBody(http_request, payload, &send_buffer) catch |err|
        return gateway_client.resolveTransportFailure(&watch, http_request, null, err, "request_send_error", request.trace_ctx);
    if (request.cancel_flag.load(.seq_cst)) return error.Cancelled;

    if (watch.armHead()) |err| return err;
    var response = http_request.receiveHead(&.{}) catch |err|
        return gateway_client.resolveTransportFailure(&watch, http_request, null, err, "receive_head_error", request.trace_ctx);
    request.delivery.confirmDelivery();
    if (watch.commitHead()) |err| return err;
    if (response.head.status != .ok) {
        // Read before the body, whose reads reuse the buffer the head's
        // header bytes live in.
        const retry_after = gateway_client.retryAfterSeconds(response.head);
        var transfer: [16 * 1024]u8 = undefined;
        defer std.crypto.secureZero(u8, &transfer);
        const reader = response.reader(&transfer);
        const bounded_body = secret.allocRemaining(alloc, reader, .limited(max_error_body_bytes + 1)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "xAI Grok error response exceeded the local limit"),
            else => return err,
        };
        const body = if (bounded_body.len > max_error_body_bytes) body: {
            secret.zeroAndFree(alloc, bounded_body);
            break :body try alloc.dupe(u8, "xAI Grok error response exceeded the local limit");
        } else bounded_body;
        const kind = gateway_client.httpFailureKind(alloc, .fromHttpStatus(response.head.status), body);
        return .{
            .failed = .{
                .kind = kind,
                .http_status = response.head.status,
                // The body can quote the token this request sent, and the detail
                // reaches the transcript and the trace.
                .detail = try chat_completions_protocol.redactOwnedErrorBody(alloc, body, request.credential.secret()),
                .retry_after_seconds = retry_after,
                .ownership = .owned,
            },
        };
    }

    // Its frames, an error event's too, can quote the token.
    var transfer_buffer: [transfer_buffer_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &transfer_buffer);
    var result = completeFromStream(alloc, request, response.reader(&transfer_buffer), watch.progress()) catch |err|
        return gateway_client.resolveTransportFailure(&watch, http_request, &response, err, "sse_consume_error", request.trace_ctx);
    if (watch.finish()) |err| {
        result.deinit(alloc);
        return err;
    }
    return result;
}

/// Parses one successful Grok event stream into a completion with its
/// subscription usage. The result owns the completion.
pub fn completeFromStream(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    reader: *std.Io.Reader,
    progress: ?sse_stream.Progress,
) !stream_provider.Result {
    var events = request.events;
    var key_slot: [1][]const u8 = undefined;
    var completion = try consumeSseCallbacks(
        alloc,
        reader,
        .{
            .context = &events,
            .on_content = stream_provider.EventSink.onContentChunk,
            .on_tool_start = stream_provider.EventSink.onToolStart,
            .on_reasoning = stream_provider.EventSink.onReasoningChunk,
            .on_reasoning_start = stream_provider.EventSink.onReasoningStart,
            .on_tool_input = stream_provider.EventSink.onToolInputChunk,
            .on_tool_input_progress = stream_provider.EventSink.onToolInputProgress,
        },
        request.cancel_flag,
        request.content_capture_limit,
        progress,
        .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages },
        chat_completions_protocol.secretList(&key_slot, request.credential.secret()),
    );
    errdefer {
        var owned = stream_provider.Result{ .completed = .{
            .completion = completion,
            .ownership = .owned,
        } };
        owned.deinit(alloc);
    }
    // An error event can quote the token this request sent, as an error body can.
    try chat_completions_protocol.redactCompletionFailureDetail(alloc, &completion, request.credential.secret());
    return .{ .completed = .{
        .completion = completion,
        .ownership = .owned,
    } };
}

fn consumeSse(
    alloc: Allocator,
    reader: *std.Io.Reader,
    callback_ctx: *anyopaque,
    on_content_chunk: stream_provider.StreamCallback,
    on_tool_start: ?stream_provider.ToolStartCallback,
    on_reasoning_chunk: ?stream_provider.StreamCallback,
    on_reasoning_start: ?stream_provider.ReasoningStartCallback,
    on_tool_input_chunk: ?stream_provider.StreamCallback,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    progress: ?sse_stream.Progress,
    conversation: tool_call_ids.Conversation,
    /// The token the request sent, which the failure detail masks.
    secrets: []const []const u8,
) !types.ModelCompletion {
    return consumeSseCallbacks(
        alloc,
        reader,
        .{
            .context = callback_ctx,
            .on_content = on_content_chunk,
            .on_tool_start = on_tool_start,
            .on_reasoning = on_reasoning_chunk,
            .on_reasoning_start = on_reasoning_start,
            .on_tool_input = on_tool_input_chunk,
        },
        cancel_flag,
        content_capture_limit,
        progress,
        conversation,
        secrets,
    );
}

fn consumeSseCallbacks(
    alloc: Allocator,
    reader: *std.Io.Reader,
    callbacks: responses_protocol.StreamCallbacks,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    progress: ?sse_stream.Progress,
    conversation: tool_call_ids.Conversation,
    /// The token the request sent, which the failure detail masks.
    secrets: []const []const u8,
) !types.ModelCompletion {
    var reducer = try responses_protocol.Reducer.init(alloc, conversation);
    defer reducer.deinit(alloc);
    reducer.secrets = secrets;
    var sse: sse_stream.Reader = .{ .max_event_bytes = max_sse_line_bytes, .max_total_bytes = max_sse_aggregate_bytes, .progress = progress };
    defer sse.deinit(alloc);
    const stream_limits = responses_protocol.StreamLimits{
        .aggregate_bytes = max_sse_aggregate_bytes,
        .count_json_bytes = false,
        .events = max_sse_events,
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    };
    while (sse.next(alloc, reader, cancel_flag) catch |err| return mapReducerError(err)) |json_text| {
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        const before = reducer.content_marks;
        const done = reducer.applyJson(
            alloc,
            json_text,
            callbacks,
            cancel_flag,
            content_capture_limit,
            stream_limits,
        ) catch |err| return mapReducerError(err);
        if (reducer.content_marks != before) if (progress) |p| p.mark_fn(p.context, .content);
        if (done) break;
    }
    return reducer.finish(alloc, cancel_flag, stream_limits) catch |err|
        return mapReducerError(err);
}

fn mapReducerError(err: anyerror) anyerror {
    return switch (err) {
        error.EventTooLarge => error.XaiGrokSseEventTooLarge,
        error.StreamTooLarge => error.XaiGrokResourceLimitExceeded,
        error.InvalidEvent => error.InvalidXaiGrokSseEvent,
        error.MalformedEvent => error.MalformedXaiGrokSseEvent,
        error.StreamIncomplete => error.XaiGrokStreamIncomplete,
        error.ToolCallLimitExceeded => error.XaiGrokToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.XaiGrokToolArgumentsTooLarge,
        error.ResourceLimitExceeded => error.XaiGrokResourceLimitExceeded,
        else => err,
    };
}

test "xAI Grok request uses Responses input and converts AI SDK tool schemas" {
    const read_file_schema = model_tool_schema.FunctionSchema{
        .name = "read_file",
        .description = "Read",
        .input_schema = .{},
    };
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "Read it." },
        .{
            .role = .assistant,
            .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"README.md\"}" }},
            .provider_replay = .{ .source = .{ .provider = .grok, .model = "grok-4.20" }, .parts_json = "[{\"id\":\"rs_1\",\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}]" },
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "contents" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "grok-4.20",
        .instructions = &instructions,
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true },
        .max_output_tokens = 4096,
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"grok-4.20\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"instructions\":\"Be concise.\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"encrypted_content\":\"opaque\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"parameters\":{\"type\":\"object\",\"properties\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":{\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\":\"priority\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_output_tokens\":4096") != null);
}

test "xAI Grok fast requests use the priority service tier" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "grok-4.20",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .fast = true },
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\":\"priority\"") != null);
}

test "xAI Grok standard requests omit the priority service tier" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "grok-4.20",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool_choice\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"parallel_tool_calls\"") == null);
}

test "xAI Grok serializes each verified image directly once" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Describe it." }};
    const images = [_]image_attachments.VerifiedSnapshot{.{
        .bytes = @constCast(&[_]u8{ 1, 2, 3, 4 }),
        .media_type = "image/png",
    }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "grok-4.20",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .verified_images = &images,
    });
    defer std.testing.allocator.free(body);

    const marker = "\"type\":\"input_image\"";
    const first = std.mem.find(u8, body, marker) orelse return error.TestExpectedImage;
    try std.testing.expect(std.mem.findPos(u8, body, first + marker.len, marker) == null);
    try std.testing.expect(std.mem.find(u8, body, "data:image/png;base64,AQIDBA==") != null);
}

test "xAI Grok rejects wrong-origin and invalid-account credentials before network I/O" {
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    try std.testing.expectError(
        error.GrokSubscriptionCredentialRequired,
        agent_stream_provider.stream(std.testing.allocator, testModelRequest(
            "gateway-key",
            .ai_gateway_api_key,
            null,
            &delivery,
            &evidence,
            &cancelled,
            &callback_context,
        )),
    );
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, delivery.load());
    try std.testing.expectError(
        error.GrokSubscriptionAccountRequired,
        agent_stream_provider.stream(std.testing.allocator, testModelRequest(
            "grok-token",
            .grok_subscription,
            null,
            &delivery,
            &evidence,
            &cancelled,
            &callback_context,
        )),
    );
    try std.testing.expectError(
        error.InvalidGrokSubscriptionAccount,
        agent_stream_provider.stream(std.testing.allocator, testModelRequest(
            "grok-token",
            .grok_subscription,
            "acct\r\ninjected",
            &delivery,
            &evidence,
            &cancelled,
            &callback_context,
        )),
    );
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, delivery.load());
}

fn testModelRequest(
    secret_value: []const u8,
    source: types.CredentialSource,
    account_id: ?[]const u8,
    delivery: *stream_provider.DeliveryCertainty,
    evidence: *stream_provider.AttemptEvidence,
    cancelled: *std.atomic.Value(bool),
    callback_context: *u8,
) stream_provider.ModelRequest {
    return .{
        .credential = .{ .direct = .{
            .secret_bytes = secret_value,
            .source = source,
            .account_id = account_id,
        } },
        .model = "grok-4.20",
        .retry_count = 1,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = delivery,
        .attempt_evidence = evidence,
        .events = .{ .context = callback_context, .emit_fn = ignoreTestEvent },
        .admission = .{ .context = callback_context, .admit_fn = admitTestRequest },
        .cancel_flag = cancelled,
    };
}

test "xAI Grok SSE maps text reasoning tools and usage" {
    const sse_text =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\"}}\n\n" ++
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":0,\"delta\":\"thinking\"}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":2,\"item\":{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"delta\":\"{\\\"path\\\":\\\"README.md\\\"}\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n";
    var reader: std.Io.Reader = .fixed(sse_text);
    var cancelled = std.atomic.Value(bool).init(false);
    const Capture = struct {
        content: std.ArrayList(u8) = .empty,
        reasoning: std.ArrayList(u8) = .empty,
        saw_read_file: bool = false,
        /// A chunk that could not be kept; the test reports it.
        append_error: ?std.mem.Allocator.Error = null,

        fn contentChunk(raw: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.content.appendSlice(std.testing.allocator, chunk) catch |err| {
                self.append_error = err;
            };
        }
        fn reasoningChunk(raw: *anyopaque, chunk: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.reasoning.appendSlice(std.testing.allocator, chunk) catch |err| {
                self.append_error = err;
            };
        }
        fn toolStart(raw: *anyopaque, _: []const u8, name: []const u8, _: ?[]const u8, _: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.saw_read_file = std.mem.eql(u8, name, "read_file");
        }
    };
    var capture: Capture = .{};
    defer capture.content.deinit(std.testing.allocator);
    defer capture.reasoning.deinit(std.testing.allocator);
    const completion = try consumeSse(
        std.testing.allocator,
        &reader,
        &capture,
        Capture.contentChunk,
        Capture.toolStart,
        Capture.reasoningChunk,
        null,
        null,
        &cancelled,
        null,
        null,
        .{},
        &.{},
    );
    defer {
        if (completion.content) |value| std.testing.allocator.free(@constCast(value));
        types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
        if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
    }
    if (capture.append_error) |err| return err;
    try std.testing.expectEqualStrings("hello", capture.content.items);
    try std.testing.expectEqualStrings("thinking", capture.reasoning.items);
    try std.testing.expect(capture.saw_read_file);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call_1", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(@as(?u64, 10), completion.usage.input_tokens);
    try std.testing.expect(completion.provider_state_json != null);
    try std.testing.expect(std.mem.find(u8, completion.provider_state_json.?, "\"encrypted_content\":\"opaque\"") != null);
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
}

const TestResponseMode = enum {
    slow_head,
    stalled_sse,
    error_body_exact,
    error_body_excess,
};

const TestResponseFixture = struct {
    io_backend: std.Io.Threaded = .init_single_threaded,
    server: std.Io.net.Server,
    mode: TestResponseMode,
    thread: ?std.Thread = null,
    server_open: bool = true,
    stopping: std.atomic.Value(bool) = .init(false),
    stop_event: std.Io.Event = .unset,
    reached_stage: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,

    fn init(mode: TestResponseMode) !@This() {
        var fixture: @This() = .{
            .server = undefined,
            .mode = mode,
        };
        var address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        fixture.server = try address.listen(fixture.io(), .{ .reuse_address = true });
        return fixture;
    }

    fn start(self: *@This()) !void {
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    fn deinit(self: *@This()) void {
        if (!self.server_open) return;
        self.stopping.store(true, .seq_cst);
        self.stop_event.set(io_mod.getIo());
        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }
        self.server.deinit(self.io());
        self.server_open = false;
    }

    fn io(self: *@This()) std.Io {
        return self.io_backend.io();
    }

    fn port(self: *@This()) u16 {
        return self.server.socket.address.getPort();
    }

    fn run(self: *@This()) void {
        self.runFallible() catch |err| {
            if (self.stopping.load(.seq_cst) and
                (err == error.BrokenPipe or err == error.ConnectionResetByPeer))
            {
                return;
            }
            self.failure = err;
        };
    }

    fn runFallible(self: *@This()) !void {
        const zio = self.io();
        var stream = (try testing_listener.acceptUnlessStopping(&self.server, zio, &self.stopping)) orelse return;
        defer stream.close(zio);
        try readTestRequest(zio, stream);
        switch (self.mode) {
            .slow_head => {},
            .stalled_sse => try writeTestBytes(
                zio,
                stream,
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: text/event-stream\r\n" ++
                    "Connection: close\r\n\r\n" ++
                    "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n",
            ),
            .error_body_exact => {
                try writeTestErrorResponse(zio, stream, max_error_body_bytes);
                self.reached_stage.store(true, .seq_cst);
                return;
            },
            .error_body_excess => {
                try writeTestErrorResponse(zio, stream, max_error_body_bytes + 1);
                self.reached_stage.store(true, .seq_cst);
                return;
            },
        }
        self.reached_stage.store(true, .seq_cst);
        self.stop_event.waitUncancelable(io_mod.getIo());
    }
};

test "xAI Grok reasoning start: an encrypted reasoning item with no summary says so before the answer" {
    const Kinds = struct {
        names: std.ArrayList(u8) = .empty,
        failed: bool = false,
        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.names.print(std.testing.allocator, "{s};", .{@tagName(event)}) catch {
                self.failed = true;
            };
        }
    };
    const sse_text =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[]}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hello\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n";
    var reader: std.Io.Reader = .fixed(sse_text);
    var kinds: Kinds = .{};
    defer kinds.names.deinit(std.testing.allocator);
    var cancel = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var result = try completeFromStream(std.testing.allocator, .{
        .credential = .{ .direct = .{ .source = .configured } },
        .model = "fixture-model",
        .retry_count = 0,
        .messages = &.{},
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &kinds, .emit_fn = Kinds.emit },
        .cancel_flag = &cancel,
    }, &reader, null);
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(!kinds.failed);
    try std.testing.expectEqualStrings("reasoning_started;content_delta;", kinds.names.items);
}

test "Grok response fixture cleanup joins without a client" {
    var fixture = try TestResponseFixture.init(.slow_head);
    defer fixture.deinit();
    try fixture.start();
    fixture.deinit();
    try std.testing.expect(fixture.thread == null);
    try std.testing.expect(fixture.failure == null);
}

fn readTestRequest(zio: std.Io, stream: std.Io.net.Stream) !void {
    var socket_buffer: [4096]u8 = undefined;
    var reader = stream.reader(zio, &socket_buffer);
    var request: [16 * 1024]u8 = undefined;
    var header_len: usize = 0;
    while (header_len < request.len) {
        request[header_len] = try reader.interface.takeByte();
        header_len += 1;
        if (!std.mem.endsWith(u8, request[0..header_len], "\r\n\r\n")) continue;
        const headers = request[0 .. header_len - 4];
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |line| {
            const prefix = "content-length:";
            if (line.len < prefix.len or !std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) continue;
            const length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[prefix.len..], " \t"), 10);
            try reader.interface.discardAll(length);
            return;
        }
        return;
    }
    return error.TestRequestTooLarge;
}

fn writeTestBytes(zio: std.Io, stream: std.Io.net.Stream, bytes: []const u8) !void {
    var buffer: [4096]u8 = undefined;
    var writer = stream.writer(zio, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
}

fn writeTestErrorResponse(zio: std.Io, stream: std.Io.net.Stream, body_bytes: usize) !void {
    var buffer: [16 * 1024]u8 = undefined;
    var writer = stream.writer(zio, &buffer);
    try writer.interface.print(
        "HTTP/1.1 429 Too Many Requests\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{body_bytes},
    );
    try writer.interface.splatByteAll('e', body_bytes);
    try writer.interface.flush();
}

const raw_answer_testing = @import("raw_answer_testing.zig");

fn runXaiTestStream(deadline: ?std.Io.Clock.Timestamp) !stream_provider.Result {
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    var request = testModelRequest(
        "grok-test-token",
        .grok_subscription,
        "acct_grok_test",
        &delivery,
        &evidence,
        &cancelled,
        &callback_context,
    );
    request.content_capture_limit = 1024;
    request.deadline = deadline;
    return agent_stream_provider.stream(std.testing.allocator, request);
}

test "xAI Grok unwraps truncated chunked SSE to HttpChunkTruncated" {
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n20\r\ndata: {\"a\":");
    defer server.abandon();
    const url = try server.url(alloc, "/responses");
    defer alloc.free(url);
    const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
    defer environment.deinit();

    const result = runXaiTestStream(null);
    if (result) |ok| {
        var owned = ok;
        owned.deinit(alloc);
        return error.TestExpectedTruncatedChunk;
    } else |err| try std.testing.expectEqual(error.HttpChunkTruncated, err);
}

test "xAI Grok request deadline closes slow headers and stalled SSE" {
    inline for (.{ TestResponseMode.slow_head, TestResponseMode.stalled_sse }) |mode| {
        errdefer std.debug.print("failed case: {t}\n", .{mode});
        var fixture = try TestResponseFixture.init(mode);
        defer fixture.deinit();
        try fixture.start();
        const url = try std.testing.allocator.print(
            "http://127.0.0.1:{d}/responses",
            .{fixture.port()},
        );
        defer std.testing.allocator.free(url);
        const environment = try raw_answer_testing.Env.install(std.testing.allocator, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(50),
        });
        const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        const result = runXaiTestStream(deadline);
        const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
        fixture.deinit();

        try std.testing.expectError(error.Timeout, result);
        if (fixture.failure) |err| return err;
        try std.testing.expect(fixture.reached_stage.load(.seq_cst));
        try std.testing.expect(elapsed_ms < 1000);
        try std.testing.expect(fixture.thread == null);
    }
}

test "xAI Grok agent stream closes a silent body as stalled so recovery restarts it" {
    gateway_client.test_body_stall_timeout_ms = 80;
    defer gateway_client.test_body_stall_timeout_ms = null;
    var fixture = try TestResponseFixture.init(.stalled_sse);
    defer fixture.deinit();
    try fixture.start();
    const url = try std.testing.allocator.print("http://127.0.0.1:{d}/responses", .{fixture.port()});
    defer std.testing.allocator.free(url);
    const environment = try raw_answer_testing.Env.install(std.testing.allocator, &.{.{ e2e_endpoint_env, url }});
    defer environment.deinit();

    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    var request = testModelRequest("grok-test-token", .grok_subscription, "acct_grok_test", &delivery, &evidence, &cancelled, &callback_context);
    request.content_capture_limit = 1024;
    // An agent stream has no caller deadline.
    request.deadline = null;
    const started = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
    const result = agent_stream_provider.stream(std.testing.allocator, request);
    const elapsed_ms = started.durationTo(std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake)).raw.toMilliseconds();
    fixture.deinit();

    try std.testing.expectError(error.StreamStalled, result);
    if (fixture.failure) |err| return err;
    try std.testing.expect(fixture.reached_stage.load(.seq_cst));
    try std.testing.expect(elapsed_ms >= 70 and elapsed_ms < 2_000);
    try std.testing.expectEqual(stream_provider.NetworkFailureCause.stream_stalled, evidence.network_failure.?.cause);
}

fn ignoreTestChunk(_: *anyopaque, _: []const u8) void {}
fn ignoreTestEvent(_: *anyopaque, _: stream_provider.Event) void {}
fn admitTestRequest(_: *anyopaque) !void {}

test "Grok request auth gives back wiped every block that held its Bearer header" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var headers = try requestAuthHeaders(scan.allocator(), .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .grok_subscription, .account_id = "acct_grok_test" } });
    const sent = std.mem.eql(u8, headers.authorization orelse "", "Bearer SECRET_MARK");
    headers.deinit(scan.allocator());
    try std.testing.expect(sent);
    try scan.expectWiped();
}

test "host-managed Grok request auth omits bearer and subscription headers" {
    var headers = try requestAuthHeaders(std.testing.allocator, .host_managed);
    defer headers.deinit(std.testing.allocator);

    try std.testing.expect(headers.authorization == null);
    try std.testing.expect(headers.account_id == null);
    try std.testing.expect(!headers.include_subscription_headers);
}

test "xAI Grok error-body reader accepts the exact bound and replaces one beyond" {
    inline for (.{ TestResponseMode.error_body_exact, TestResponseMode.error_body_excess }) |mode| {
        errdefer std.debug.print("failed case: {t}\n", .{mode});
        var fixture = try TestResponseFixture.init(mode);
        defer fixture.deinit();
        try fixture.start();
        const url = try std.testing.allocator.print(
            "http://127.0.0.1:{d}/responses",
            .{fixture.port()},
        );
        defer std.testing.allocator.free(url);
        const environment = try raw_answer_testing.Env.install(std.testing.allocator, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        var result = try runXaiTestStream(null);
        defer result.deinit(std.testing.allocator);
        fixture.deinit();
        if (fixture.failure) |err| return err;
        try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, result.failed.kind);
        if (mode == .error_body_exact) {
            // The reader keeps a body at the bound; masking the request's
            // token then replaces one that large with its own fixed message.
            try std.testing.expectEqualStrings(
                "Provider error details exceeded the local limit",
                result.failed.detail.?,
            );
        } else {
            try std.testing.expectEqualStrings(
                "xAI Grok error response exceeded the local limit",
                result.failed.detail.?,
            );
        }
    }
}

test "xAI Grok wipes the error body it reads and parses, one past the bound and over the limit too" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    const bare = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", 0);
    const one_past_bound = max_error_body_bytes + 1 - bare.len;
    alloc.free(bare);
    for ([_]usize{ 16 * 1024, one_past_bound, max_error_body_bytes }) |pad| {
        errdefer std.debug.print("failed case: {d}\n", .{pad});
        // The mark stands for what a body can quote. It is not the token: the
        // token's Bearer header is built elsewhere.
        const body = try raw_answer_testing.echoingErrorBody(alloc, "SECRET_MARK", pad);
        defer alloc.free(body);
        const answer = try raw_answer_testing.httpAnswer(alloc, "429 Too Many Requests", body);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var cancelled = std.atomic.Value(bool).init(false);
        var callback_context: u8 = 0;
        const streamed = agent_stream_provider.stream(scan.allocator(), testModelRequest("grok-test-token", .grok_subscription, "acct_grok_test", &delivery, &evidence, &cancelled, &callback_context));
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, result.failed.kind);
        // The detail is the caller's, past this adapter, so it goes back
        // around the scan.
        result.deinit(std.testing.allocator);
        try scan.expectWiped();
    }
}

test "xAI Grok masks the token that a reply's error event quotes" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    for (responses_protocol.test_quoting_failures) |event| {
        errdefer std.debug.print("failed case: {s}\n", .{event});
        const wire = try alloc.print("data: {s}\n\n", .{event});
        defer alloc.free(wire);
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        // The scan looks for the unmasked detail, not the bare token, whose
        // Bearer header is built elsewhere.
        var scan: testing_allocator.ReleaseScan = .{ .needle = "refused SECRET_MARK" };
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var cancelled = std.atomic.Value(bool).init(false);
        var callback_context: u8 = 0;
        const streamed = agent_stream_provider.stream(scan.allocator(), testModelRequest("SECRET_MARK", .grok_subscription, "acct_grok_test", &delivery, &evidence, &cancelled, &callback_context));
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        const completion = result.completed.completion;
        const detail = completion.provider_failure_detail orelse "";
        const finished_failed = completion.finish_reason.? == .provider_error;
        const masked = std.mem.find(u8, detail, "refused") != null and std.mem.find(u8, detail, "SECRET_MARK") == null;
        result.deinit(scan.allocator());
        try std.testing.expect(finished_failed);
        try std.testing.expect(masked);
        try scan.expectWiped();
    }
}

test "xAI Grok shows none of the bytes of a token that the detail's cut splits" {
    const alloc = std.testing.allocator;
    const token = "SECRET_MARK_0123456789";
    const stars: [token.len]u8 = @splat('*');
    // The detail fills its limit, with "..." where it was cut.
    const cut = types.provider_failure_detail_max_bytes - "...".len;
    for ([_]bool{ false, true }) |escaped| for ([_]usize{ 1, 9, token.len - 1 }) |before_cut| {
        const wire = try raw_answer_testing.responsesErrorQuotingAt(alloc, token, cut - before_cut - "invalid_api_key: ".len, escaped, 400);
        defer alloc.free(wire);
        const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
        defer alloc.free(answer);
        var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var cancelled = std.atomic.Value(bool).init(false);
        var callback_context: u8 = 0;
        const streamed = agent_stream_provider.stream(alloc, testModelRequest(token, .grok_subscription, "acct_grok_test", &delivery, &evidence, &cancelled, &callback_context));
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        defer result.deinit(alloc);
        const detail = result.completed.completion.provider_failure_detail.?;
        try std.testing.expectEqual(types.provider_failure_detail_max_bytes, detail.len);
        try std.testing.expect(std.mem.endsWith(u8, detail, "..."));
        try std.testing.expectEqualStrings(stars[0..before_cut], detail[cut - before_cut .. cut]);
        try std.testing.expectEqual(@as(u8, ' '), detail[cut - before_cut - 1]);
    };
}

fn deinitTestCompletion(completion: *types.ModelCompletion) void {
    if (completion.content) |value| std.testing.allocator.free(@constCast(value));
    if (completion.generation_id) |value| std.testing.allocator.free(@constCast(value));
    types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
    if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
    completion.* = .{};
}

fn consumeTestSse(bytes: []const u8) !types.ModelCompletion {
    var reader: std.Io.Reader = .fixed(bytes);
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    return consumeSse(
        std.testing.allocator,
        &reader,
        &callback_context,
        ignoreTestChunk,
        null,
        null,
        null,
        null,
        &cancelled,
        null,
        null,
        .{},
        &.{},
    );
}

fn expectTestSseError(expected: anyerror, bytes: []const u8) !void {
    var completion = consumeTestSse(bytes) catch |err| {
        try std.testing.expectEqual(expected, err);
        return;
    };
    defer deinitTestCompletion(&completion);
    return error.TestExpectedResourceLimit;
}

fn buildEventCountSse(alloc: Allocator, event_count: usize) ![]u8 {
    const terminal_json = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}";
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (1..event_count) |_| try out.writer.writeAll("data: {}\n\n");
    try out.writer.writeAll("data: ");
    try out.writer.writeAll(terminal_json);
    try out.writer.writeAll("\n\n");
    return out.toOwnedSlice();
}

fn buildIgnoredAggregateSse(alloc: Allocator, wire_bytes: usize) ![]u8 {
    const mixed_ignored_and_data = ": keepalive\n\nretry: 1000\ndata: {}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    if (wire_bytes < mixed_ignored_and_data.len + terminal.len) return error.NoSpaceLeft;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(mixed_ignored_and_data);
    var remaining = wire_bytes - mixed_ignored_and_data.len - terminal.len;
    while (remaining > 0) {
        const line_wire_bytes = @min(remaining, max_sse_line_bytes + 1);
        if (line_wire_bytes > 1) {
            try out.writer.writeByte(':');
            try out.writer.splatByteAll('a', line_wire_bytes - 2);
        }
        try out.writer.writeByte('\n');
        remaining -= line_wire_bytes;
    }
    try out.writer.writeAll(terminal);
    return out.toOwnedSlice();
}

fn buildToolArgumentsSse(alloc: Allocator, argument_bytes: usize) ![]u8 {
    const chunk_count: usize = 8;
    const delta_prefix = "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"";
    const delta_suffix = "\"}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0," ++
            "\"item\":{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"terminal\"}}\n\n",
    );
    const bytes_per_chunk = argument_bytes / chunk_count;
    var remainder = argument_bytes % chunk_count;
    for (0..chunk_count) |_| {
        const extra: usize = if (remainder > 0) 1 else 0;
        remainder -|= extra;
        try out.writer.writeAll(delta_prefix);
        try out.writer.splatByteAll('a', bytes_per_chunk + extra);
        try out.writer.writeAll(delta_suffix);
    }
    try out.writer.writeAll(terminal);
    return out.toOwnedSlice();
}

fn buildProviderStateSse(alloc: Allocator, provider_state_bytes: usize) ![]u8 {
    const item_count: usize = 8;
    const item_prefix = "{\"id\":\"rs";
    const item_middle = "\",\"type\":\"reasoning\",\"encrypted_content\":\"";
    const item_suffix = "\"}";
    const event_suffix = "}\n\n";
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const framing_bytes = 2 + (item_count - 1) + item_count * (item_prefix.len + 1 + item_middle.len + item_suffix.len);
    const content_bytes = provider_state_bytes - framing_bytes;
    const bytes_per_item = content_bytes / item_count;
    var remainder = content_bytes % item_count;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    for (0..item_count) |index| {
        const extra: usize = if (remainder > 0) 1 else 0;
        remainder -|= extra;
        try out.writer.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{s}{d}{s}", .{ index, item_prefix, index, item_middle });
        try out.writer.splatByteAll('a', bytes_per_item + extra);
        try out.writer.writeAll(item_suffix);
        try out.writer.writeAll(event_suffix);
    }
    try out.writer.writeAll(terminal);
    return out.toOwnedSlice();
}

test "xAI Grok SSE reader accepts the exact line bound and rejects one beyond" {
    inline for (.{ max_sse_line_bytes, max_sse_line_bytes + 1 }) |line_bytes| {
        errdefer std.debug.print("failed case: {d}\n", .{line_bytes});
        const bytes = try std.testing.allocator.alloc(u8, line_bytes + 2);
        defer std.testing.allocator.free(bytes);
        @memcpy(bytes[0.."data: ".len], "data: ");
        @memset(bytes["data: ".len..line_bytes], 'a');
        bytes[line_bytes] = '\n';
        bytes[line_bytes + 1] = '\n';
        var reader: std.Io.Reader = .fixed(bytes);
        var sse: sse_stream.Reader = .{ .max_event_bytes = max_sse_line_bytes, .progress = null };
        defer sse.deinit(std.testing.allocator);
        const cancelled = std.atomic.Value(bool).init(false);
        if (line_bytes == max_sse_line_bytes) {
            const value = (try sse.next(std.testing.allocator, &reader, &cancelled)).?;
            try std.testing.expectEqual(max_sse_line_bytes - "data: ".len, value.len);
        } else {
            try std.testing.expectError(
                error.EventTooLarge,
                sse.next(std.testing.allocator, &reader, &cancelled),
            );
        }
    }
}

test "xAI Grok SSE reducer enforces event and ignored-wire aggregate bounds" {
    const exact_events = try buildEventCountSse(std.testing.allocator, max_sse_events);
    defer std.testing.allocator.free(exact_events);
    var exact_event_completion = try consumeTestSse(exact_events);
    deinitTestCompletion(&exact_event_completion);

    const excess_events = try buildEventCountSse(std.testing.allocator, max_sse_events + 1);
    defer std.testing.allocator.free(excess_events);
    try expectTestSseError(error.XaiGrokResourceLimitExceeded, excess_events);

    const exact_aggregate = try buildIgnoredAggregateSse(std.testing.allocator, max_sse_aggregate_bytes);
    defer std.testing.allocator.free(exact_aggregate);
    try std.testing.expectEqual(max_sse_aggregate_bytes, exact_aggregate.len);
    var exact_aggregate_completion = try consumeTestSse(exact_aggregate);
    deinitTestCompletion(&exact_aggregate_completion);

    const excess_aggregate = try buildIgnoredAggregateSse(std.testing.allocator, max_sse_aggregate_bytes + 1);
    defer std.testing.allocator.free(excess_aggregate);
    try std.testing.expectEqual(max_sse_aggregate_bytes + 1, excess_aggregate.len);
    try expectTestSseError(error.XaiGrokResourceLimitExceeded, excess_aggregate);
}

test "xAI Grok SSE reducer cleans up bounded tool arguments and provider state" {
    const exact_arguments = try buildToolArgumentsSse(std.testing.allocator, max_tool_arguments_bytes);
    defer std.testing.allocator.free(exact_arguments);
    var argument_completion = try consumeTestSse(exact_arguments);
    defer deinitTestCompletion(&argument_completion);
    try std.testing.expectEqual(@as(usize, 1), argument_completion.tool_calls.len);
    try std.testing.expectEqual(max_tool_arguments_bytes, argument_completion.tool_calls[0].arguments_json.len);

    const excess_arguments = try buildToolArgumentsSse(std.testing.allocator, max_tool_arguments_bytes + 1);
    defer std.testing.allocator.free(excess_arguments);
    try expectTestSseError(error.XaiGrokToolArgumentsTooLarge, excess_arguments);

    const exact_state = try buildProviderStateSse(std.testing.allocator, max_provider_state_bytes);
    defer std.testing.allocator.free(exact_state);
    var state_completion = try consumeTestSse(exact_state);
    defer deinitTestCompletion(&state_completion);
    try std.testing.expectEqual(max_provider_state_bytes, state_completion.provider_state_json.?.len);

    const excess_state = try buildProviderStateSse(std.testing.allocator, max_provider_state_bytes + 1);
    defer std.testing.allocator.free(excess_state);
    try expectTestSseError(error.XaiGrokResourceLimitExceeded, excess_state);
}

test "an xAI event that is not JSON resends, and a duplicate key still ends the turn" {
    const partial = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"partial\"}\n\n";
    try expectTestSseError(error.MalformedXaiGrokSseEvent, partial ++ "data: {not-json}\n\n");
    try std.testing.expect(gateway_client.networkFailureEvidence(error.MalformedXaiGrokSseEvent, .possibly_sent) != null);
    try expectTestSseError(error.InvalidXaiGrokSseEvent, partial ++ "data: {\"type\":\"a\",\"type\":\"b\"}\n\n");
    try std.testing.expect(gateway_client.networkFailureEvidence(error.InvalidXaiGrokSseEvent, .possibly_sent) == null);
}

test "eb03: ChatMessage.input_id leaves Grok request body byte-identical" {
    const alloc = std.testing.allocator;
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const without_id = [_]types.ChatMessage{
        .{ .role = .user, .content = "initial prompt" },
        .{ .role = .assistant, .content = "working" },
        .{ .role = .user, .content = "follow up steer", .restored_steering = true },
    };
    var with_id = without_id;
    with_id[0].input_id = 42;
    with_id[2].input_id = 43;

    const body_without = try buildRequest(alloc, .{
        .model = "grok-3",
        .instructions = &instructions,
        .messages = &without_id,
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer alloc.free(body_without);
    const body_with = try buildRequest(alloc, .{
        .model = "grok-3",
        .instructions = &instructions,
        .messages = &with_id,
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer alloc.free(body_with);
    try std.testing.expectEqualStrings(body_without, body_with);
}

// The Fast Talker of live steering v2 on the Grok route: its requests go to
// the Grok subscription proxy on the active Grok session, with the Talker's
// own model, backend header, and effort (`tests/tla/talker/TalkerConnection.tla`).
const talker_route = @import("talker_route_testing.zig");
const talker_module = @import("../core/talker/talker.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");

/// The Grok route on the shared Talker catalog. Free with `deinit`.
const TalkerGrok = struct {
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry),

    fn init() !TalkerGrok {
        const result = try @import("xai_grok_models.zig").catalogFromBodies(std.testing.allocator, talker_module.fixtures.grok_catalog, null);
        return .{ .catalog = switch (result) {
            .catalog => |catalog| catalog,
            .failure => return error.TestCatalogRefused,
        } };
    }

    fn deinit(self: *TalkerGrok) void {
        model_catalog.freeModelCatalog(std.testing.allocator, &self.catalog);
    }

    fn route(self: *const TalkerGrok) talker_route.Route {
        return .{
            .provider = agent_stream_provider,
            .provider_id = .grok,
            .endpoint_env = e2e_endpoint_env,
            .catalog = self.catalog.items,
            .authoritative = @import("../builtins/providers.zig").native.grok.capabilities.authoritative_model_catalog,
            .main_model = "grok-main",
        };
    }
};

fn grokSignIn(token: []const u8, account: []const u8) types.CredentialLease {
    return talker_route.signIn(.grok_subscription, token, account);
}

test "a Grok Fast Talker request keeps the session and its model's backend, sends its own effort, and never reaches AI Gateway" {
    const alloc = std.testing.allocator;
    var grok = try TalkerGrok.init();
    defer grok.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, grok.route(), &.{.{ .events = talker_route.replies.status }});
    defer harness.stop();

    try harness.ask(1, "{\"grok\":{\"model\":\"grok-mini\"},\"codex\":{\"model\":\"gpt-mini\"}}", grokSignIn("grok-token-1", "acct_1"));
    var report = harness.report(1);
    defer report.deinit(alloc);
    try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.status, report.outcome.reply.intent);
    try std.testing.expectEqual(@as(?u64, 18), report.usage.output_tokens);

    const request = harness.server.waitFor(1)[0];
    try std.testing.expect(std.mem.startsWith(u8, request.head, "POST /responses "));
    try std.testing.expectEqualStrings("Bearer grok-token-1", request.header("authorization").?);
    try std.testing.expectEqualStrings("acct_1", request.header("x-grok-user-id").?);
    try std.testing.expectEqualStrings(talker_route.session_id, request.header("x-grok-conv-id").?);
    // The proxy picks the model's backend from this header.
    try std.testing.expectEqualStrings("grok-mini", request.header("x-grok-model-override").?);
    const body = request.body;
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"grok-mini\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":{\"effort\":\"low\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"store\":false") != null);
    try std.testing.expect(std.mem.find(u8, body, "previous_response_id") == null);
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"role\":\"user\""));
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"type\":\"function\""));
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"ask_user_question\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"only\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_output_tokens\":1024") != null);
    try harness.expectNoGatewayRequest();
}

test "a Grok Fast Talker sends no effort to a model without effort support, and keeps a model on another backend" {
    const alloc = std.testing.allocator;
    var grok = try TalkerGrok.init();
    defer grok.deinit();
    const status: talker_route.Reply = .{ .events = talker_route.replies.status };
    const harness = try talker_route.Harness.start(alloc, std.testing.io, grok.route(), &.{ status, status, status, status });
    defer harness.stop();
    const account = grokSignIn("grok-token-1", "acct_1");

    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8 };
    const cases = [_]Case{
        // The main model takes no effort: none by default, none when named.
        .{ .settings = "{}", .model = "grok-main", .effort = null },
        .{ .settings = "{\"grok\":{\"effort\":\"low\"}}", .model = "grok-main", .effort = null },
        // Grok's catalog does not list every model, so this one is sent.
        .{ .settings = "{\"grok\":{\"model\":\"grok-chat\",\"effort\":\"high\"}}", .model = "grok-chat", .effort = "\"reasoning\":{\"effort\":\"high\"" },
        .{ .settings = "{\"grok\":{\"model\":\"grok-mini\",\"effort\":\"auto\"}}", .model = "grok-mini", .effort = null },
    };
    for (cases, 1..) |case, input| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        try harness.ask(input, case.settings, account);
        var report = harness.report(input);
        report.deinit(alloc);
        const request = harness.server.waitFor(input)[input - 1];
        try std.testing.expectEqualStrings(case.model, request.header("x-grok-model-override").?);
        if (case.effort) |effort| {
            try std.testing.expect(std.mem.find(u8, request.body, effort) != null);
        } else try std.testing.expect(std.mem.find(u8, request.body, "\"reasoning\"") == null);
    }
    try harness.expectNoGatewayRequest();
}

test "a Grok sign-in change reaches the next Fast Talker request, and the one in flight keeps its own" {
    const alloc = std.testing.allocator;
    var grok = try TalkerGrok.init();
    defer grok.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, grok.route(), &.{
        .{ .held = talker_route.replies.status },
        .{ .events = talker_route.replies.status },
    });
    defer harness.stop();

    try harness.ask(1, "{}", grokSignIn("grok-token-1", "acct_1"));
    _ = harness.server.waitFor(1);
    try harness.ask(2, "{}", grokSignIn("grok-token-2", "acct_2"));
    var second = harness.report(2);
    defer second.deinit(alloc);
    harness.server.release(0);
    var first = harness.report(1);
    defer first.deinit(alloc);
    try std.testing.expect(first.outcome == .reply and second.outcome == .reply);

    const requests = harness.server.waitFor(2);
    try std.testing.expectEqualStrings("Bearer grok-token-1", requests[0].header("authorization").?);
    try std.testing.expectEqualStrings("acct_1", requests[0].header("x-grok-user-id").?);
    try std.testing.expectEqualStrings("Bearer grok-token-2", requests[1].header("authorization").?);
    try std.testing.expectEqualStrings("acct_2", requests[1].header("x-grok-user-id").?);
    try harness.expectNoGatewayRequest();
}

test "a Grok Fast Talker timeout and cancel leave the main stream running" {
    const alloc = std.testing.allocator;
    var grok = try TalkerGrok.init();
    defer grok.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, grok.route(), &.{
        .{ .held = talker_route.replies.main },
        .silent,
        .silent,
    });
    defer harness.stop();
    const account = grokSignIn("grok-token-1", "acct_1");
    var main = try harness.startMain(account);
    _ = harness.server.waitFor(1);

    harness.attempts.timeout_ms = 300;
    try harness.ask(1, "{}", account);
    var timed_out = harness.report(1);
    defer timed_out.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome{ .failed = .timeout }, timed_out.outcome);

    try harness.ask(2, "{}", account);
    _ = harness.server.waitFor(3);
    harness.attempts.cancel(2);
    var cancelled = harness.report(2);
    defer cancelled.deinit(alloc);
    try std.testing.expectEqual(talker_module.Outcome.cancelled, cancelled.outcome);
    try std.testing.expectEqual(null, cancelled.event(0));

    harness.server.release(0);
    const text = try main.finish(std.testing.io);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("The database tests passed.", text);
    try std.testing.expect(std.mem.find(u8, harness.server.waitFor(3)[0].body, "\"reasoning\":{\"effort\":\"high\"") != null);
    try harness.expectNoGatewayRequest();
}

test "xAI Grok default stall window allows one hour of silence and resets on deadline" {
    try std.testing.expectEqual(@as(i64, 3_600_000), gateway_client.ConnectionWatch.bodyStallTimeoutMs(null));
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1_000),
    });
    try std.testing.expectEqual(std.math.maxInt(i64), gateway_client.ConnectionWatch.bodyStallTimeoutMs(deadline));
    try std.testing.expectEqual(@as(i64, 3_600_000), gateway_client.ConnectionWatch.bodyNoDataTimeoutMs(null, 3_600_000, true));
    try std.testing.expectEqual(std.math.maxInt(i64), gateway_client.ConnectionWatch.bodyNoDataTimeoutMs(null, 3_600_000, false));
    try std.testing.expectEqual(std.math.maxInt(i64), gateway_client.ConnectionWatch.bodyNoDataTimeoutMs(deadline, 3_600_000, true));
}
