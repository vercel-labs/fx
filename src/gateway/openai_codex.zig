const std = @import("std");
const text_utils = @import("../core/shared/text_utils.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const chatgpt_oauth = @import("../core/auth/chatgpt_oauth.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const secret = @import("../core/auth/secret.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const types = @import("../core/shared/types.zig");
const durable_model = @import("../core/shared/durable_model.zig");
const gateway_client = @import("client.zig");
const chat_completions_protocol = @import("chat_completions_protocol.zig");
const responses_protocol = @import("responses_protocol.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse_stream = @import("sse.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const provider_set = @import("../core/gateway/provider_set.zig");

const Allocator = std.mem.Allocator;
const endpoint = "https://chatgpt.com/backend-api/codex/responses";
const e2e_endpoint_env = "FX_TEST_OPENAI_CODEX_RESPONSES_URL";
const max_error_body_bytes: usize = 1024 * 1024;
const max_sse_line_bytes: usize = 32 * 1024 * 1024;
const max_sse_aggregate_bytes: usize = 64 * 1024 * 1024;
const max_sse_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;
const transfer_buffer_bytes: usize = 256 * 1024;
const connect_timeout_ms: i64 = 30_000;

const CodexLimits = struct {
    aggregate_bytes: usize = max_sse_aggregate_bytes,
    events: usize = max_sse_events,
    tool_calls: usize = max_tool_calls,
    tool_identity_bytes: usize = max_tool_identity_bytes,
    tool_arguments_bytes: usize = max_tool_arguments_bytes,
    provider_state_bytes: usize = max_provider_state_bytes,
};

pub const agent_stream_provider = stream_provider.Provider{
    .stream_fn = streamCompletion,
    .build_request_fn = buildRequestForProvider,
    .project_replay_fn = responses_protocol.selectReplayParts,
    // Codex sends its replies' encrypted reasoning back, and GPT-6 and later
    // keep it only after the exact messages it was written after.
    .binds_reasoning_fn = vercel_model_policy.bindsReasoningAnyForm,
    .from_openai_or_anthropic_fn = vercel_model_policy.fromOpenAIOrAnthropic,
    .image_limits_fn = vercel_model_policy.openaiImageLimits,
};

fn validateModel(model: []const u8) !void {
    if (model.len == 0 or model.len > durable_model.max_bytes) return error.InvalidOpenAICodexModel;
    for (model) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidOpenAICodexModel;
    }
}

/// The capabilities every Codex provider bundle declares, in the CLI and in
/// libfx. `buildRequest` never writes an output limit, so a resend that only
/// raises the limit would repeat the request. The Codex models catalog lists
/// every model the account can use, so it checks subagent overrides.
pub const bundle_capabilities: provider_set.Bundle.Capabilities = .{
    .sends_output_limit = false,
    .authoritative_model_catalog = true,
};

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
    const projected = try types.projectProviderReplay(alloc, request.messages, .{ .provider = .codex, .model = request.model });
    defer if (projected) |messages| alloc.free(messages);
    if (projected != null) debug_trace.logf("gateway", "provider_replay_omitted provider=codex reason=source_mismatch", .{});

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
    try writer.writeAll(",\"store\":false,\"stream\":true,\"input\":[");
    // The stable prompt leads `input`, so later requests share its bytes as a cached prefix.
    try writer.writeAll("{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":");
    try text_utils.writeJsonCompact(instructions.written(), writer);
    try writer.writeAll("}]}");
    const developer_end = out.written().len;
    try writer.writeByte(',');
    const items_start = out.written().len;
    try writeResponsesInput(writer, std.heap.c_allocator, projected orelse request.messages, request.verified_images, budget);
    // No message wrote an item, so drop the separator: JSON has no trailing comma.
    if (out.written().len == items_start) out.shrinkRetainingCapacity(developer_end);
    try writer.writeByte(']');

    _ = try responses_protocol.writeTools(writer, alloc, request.tools);
    try writer.writeAll(",\"tool_choice\":");
    try text_utils.writeJsonCompact(request.tool_choice.label(), writer);
    try writer.writeAll(",\"parallel_tool_calls\":true,\"include\":[\"reasoning.encrypted_content\"]");
    // Codex exposes Fast mode as its priority service tier for supported
    // ChatGPT subscription models.
    if (request.provider_options.fast) try writer.writeAll(",\"service_tier\":\"priority\"");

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

    if (request.provider_options.reasoning) |*effort| if (effort.gatewayValue()) |raw| {
        const label = if (std.mem.eql(u8, raw, "minimal")) "low" else raw;
        try writer.writeAll(",\"reasoning\":{\"effort\":");
        try text_utils.writeJsonCompact(label, writer);
        try writer.writeAll(",\"summary\":\"auto\"}");
    };
    // The ChatGPT Codex endpoint chooses the model's output limit and rejects
    // the public Responses API max_output_tokens parameter.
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
        error.ProviderStateTooLarge => error.OpenAICodexProviderStateTooLarge,
        error.InvalidProviderState => error.InvalidOpenAICodexProviderState,
        error.ToolCallLimitExceeded => error.OpenAICodexToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.OpenAICodexToolArgumentsTooLarge,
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
        return stream_provider.failResult(error.CodexSubscriptionCredentialRequired);
    }
    try validateModel(request.model);
    const payload = request.prepared_request_body orelse
        try buildRequest(alloc, request.data());
    defer if (request.prepared_request_body == null) alloc.free(payload);
    var operation = PreparedStreamOperation{
        .alloc = alloc,
        .request = request,
        .payload = payload,
    };
    return (if (request.deadline) |deadline|
        gateway_client.runBoundedHttpOperation(
            stream_provider.Result,
            alloc,
            request.cancel_flag,
            deadline,
            &operation,
        )
    else
        operation.run()) catch |err| {
        if (request.cancel_flag.load(.seq_cst)) return stream_provider.failResult(error.Cancelled);
        request.attempt_evidence.network_failure = gateway_client.networkFailureEvidence(err, request.delivery.load());
        return err;
    };
}

const PreparedStreamOperation = struct {
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    payload: []const u8,

    pub fn run(self: *@This()) !stream_provider.Result {
        return streamPrepared(self.alloc, self.request, self.payload);
    }
};

/// True for the credentials a Codex request may use: a ChatGPT subscription,
/// or a host that authorizes the request itself.
pub fn acceptsCredential(lease: stream_provider.CredentialLease) bool {
    const source = lease.credentialSource() orelse return false;
    return source == .chatgpt_subscription or source == .host_managed;
}

/// The Responses endpoint, or a loopback test endpoint from the environment.
/// Borrowed; static or environment-owned.
pub fn responsesEndpoint() error{InvalidE2EOpenAICodexEndpoint}![]const u8 {
    const override = io_mod.getenv(e2e_endpoint_env) orelse return endpoint;
    if (!gateway_client.isLoopbackHttpUrl(override)) return error.InvalidE2EOpenAICodexEndpoint;
    return override;
}

pub const max_extra_headers = 6;

/// Writes the Codex headers other than authorization and content type into
/// `buf` and returns the used prefix. Values are borrowed from the arguments.
pub fn extraHeaders(
    buf: *[max_extra_headers]std.http.Header,
    account_id: ?[]const u8,
    session_id: ?[]const u8,
) []std.http.Header {
    var count: usize = 0;
    if (account_id) |value| {
        buf[count] = .{ .name = "chatgpt-account-id", .value = value };
        count += 1;
    }
    buf[count] = .{ .name = "originator", .value = "fx" };
    count += 1;
    buf[count] = .{ .name = "OpenAI-Beta", .value = "responses=experimental" };
    count += 1;
    buf[count] = .{ .name = "accept", .value = "text/event-stream" };
    count += 1;
    if (session_id) |value| if (value.len > 0) {
        buf[count] = .{ .name = "session-id", .value = value };
        count += 1;
        buf[count] = .{ .name = "x-client-request-id", .value = value };
        count += 1;
    };
    return buf[0..count];
}

const RequestAuthHeaders = struct {
    authorization: ?[]u8 = null,
    account_id: ?[]u8 = null,

    pub fn deinit(self: *RequestAuthHeaders, alloc: Allocator) void {
        if (self.authorization) |value| secret.zeroAndFree(alloc, value);
        if (self.account_id) |value| alloc.free(value);
        self.* = .{};
    }
};

/// Authorization for a direct ChatGPT credential; empty for a host-managed one,
/// whose host adds its own. The caller owns the result.
pub fn requestAuthHeaders(alloc: Allocator, auth: stream_provider.CredentialLease) !RequestAuthHeaders {
    return switch (auth) {
        .host_managed => .{},
        .direct => |direct| blk: {
            const authorization = try secret.allocPrint(alloc, "Bearer {s}", .{direct.secret_bytes});
            errdefer secret.zeroAndFree(alloc, authorization);
            const account_id = if (direct.account_id) |account|
                try alloc.dupe(u8, account)
            else
                try chatgpt_oauth.extractAccountId(alloc, direct.secret_bytes);
            errdefer alloc.free(account_id);
            if (!types.validCredentialAccountId(account_id)) {
                return error.InvalidChatGptSubscriptionAccount;
            }
            break :blk .{
                .authorization = authorization,
                .account_id = account_id,
            };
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
    const extra_headers = extraHeaders(&extra_headers_buf, auth_headers.account_id, request.session_id);

    const connect_clock: std.Io.Clock = if (request.deadline) |d| d.clock else .awake;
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
    var watch: gateway_client.ConnectionWatch = .init(.{
        .patient = true,
        .stall_timeout_ms = gateway_client.ConnectionWatch.bodyStallTimeoutMs(request.deadline),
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
        const body = secret.allocRemaining(alloc, reader, .limited(max_error_body_bytes)) catch |err| switch (err) {
            error.StreamTooLong => try alloc.dupe(u8, "OpenAI Codex error response exceeded the local limit"),
            else => return watch.failure(err),
        };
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

/// Parses one successful Codex event stream into a completion with its
/// subscription usage. The result owns the completion.
pub fn completeFromStream(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    reader: *std.Io.Reader,
    progress: ?sse_stream.Progress,
) !stream_provider.Result {
    return completeFromStreamWith(alloc, request, reader, progress, consumeDefaultSseCallbacks);
}

/// Parses one successful Responses event stream with `consume` and masks the
/// request credential in any completion failure detail. The result owns the
/// completion.
pub fn completeFromStreamWith(
    alloc: Allocator,
    request: stream_provider.ModelRequest,
    reader: *std.Io.Reader,
    progress: ?sse_stream.Progress,
    comptime consume: anytype,
) !stream_provider.Result {
    var events = request.events;
    var key_slot: [1][]const u8 = undefined;
    const callbacks: responses_protocol.StreamCallbacks = .{
        .context = &events,
        .on_content = stream_provider.EventSink.onContentChunk,
        .on_tool_start = stream_provider.EventSink.onToolStart,
        .on_reasoning = stream_provider.EventSink.onReasoningChunk,
        .on_reasoning_start = stream_provider.EventSink.onReasoningStart,
        .on_tool_input = stream_provider.EventSink.onToolInputChunk,
        .on_tool_input_progress = stream_provider.EventSink.onToolInputProgress,
    };
    const conversation: tool_call_ids.Conversation = .{
        .messages = request.messages,
        .current_turn_messages = request.current_turn_messages,
    };
    var completion = try consume(
        alloc,
        reader,
        callbacks,
        request.cancel_flag,
        request.content_capture_limit,
        progress,
        conversation,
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

fn consumeDefaultSseCallbacks(
    alloc: Allocator,
    reader: *std.Io.Reader,
    callbacks: responses_protocol.StreamCallbacks,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    progress: ?sse_stream.Progress,
    conversation: tool_call_ids.Conversation,
    secrets: []const []const u8,
) !types.ModelCompletion {
    return consumeSseCallbacks(alloc, reader, callbacks, cancel_flag, content_capture_limit, .{}, progress, conversation, secrets);
}

fn consumeSseCallbacks(
    alloc: Allocator,
    reader: *std.Io.Reader,
    callbacks: responses_protocol.StreamCallbacks,
    cancel_flag: *std.atomic.Value(bool),
    content_capture_limit: ?usize,
    limits: CodexLimits,
    progress: ?sse_stream.Progress,
    conversation: tool_call_ids.Conversation,
    /// The token the request sent, which the failure detail masks.
    secrets: []const []const u8,
) !types.ModelCompletion {
    var reducer = try responses_protocol.Reducer.init(alloc, conversation);
    defer reducer.deinit(alloc);
    reducer.secrets = secrets;
    var sse: sse_stream.Reader = .{ .max_event_bytes = max_sse_line_bytes, .max_total_bytes = limits.aggregate_bytes, .progress = progress };
    defer sse.deinit(alloc);
    const stream_limits = responses_protocol.StreamLimits{
        .aggregate_bytes = limits.aggregate_bytes,
        .count_json_bytes = false,
        .events = limits.events,
        .tool_calls = limits.tool_calls,
        .tool_identity_bytes = limits.tool_identity_bytes,
        .tool_arguments_bytes = limits.tool_arguments_bytes,
        .provider_state_bytes = limits.provider_state_bytes,
    };
    while (sse.next(alloc, reader, cancel_flag) catch |err| return mapReducerError(err)) |json_text| {
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        if (reducer.applyJson(
            alloc,
            json_text,
            callbacks,
            cancel_flag,
            content_capture_limit,
            stream_limits,
        ) catch |err| return mapReducerError(err)) break;
    }
    return reducer.finish(alloc, cancel_flag, stream_limits) catch |err|
        return mapReducerError(err);
}

fn mapReducerError(err: anyerror) anyerror {
    return switch (err) {
        error.EventTooLarge => error.OpenAICodexSseEventTooLarge,
        error.StreamTooLarge => error.OpenAICodexResourceLimitExceeded,
        error.InvalidEvent => error.InvalidOpenAICodexSseEvent,
        error.MalformedEvent => error.MalformedOpenAICodexSseEvent,
        error.StreamIncomplete => error.OpenAICodexStreamIncomplete,
        error.ToolCallLimitExceeded => error.OpenAICodexToolCallLimitExceeded,
        error.ToolArgumentsTooLarge => error.OpenAICodexToolArgumentsTooLarge,
        error.ResourceLimitExceeded => error.OpenAICodexResourceLimitExceeded,
        else => err,
    };
}

test "OpenAI Codex replies bind their reasoning from GPT-6 on, and Codex writes no compaction block" {
    try std.testing.expect(agent_stream_provider.bindsReasoning("gpt-6.1-sol"));
    try std.testing.expect(!agent_stream_provider.bindsReasoning("gpt-5.4-mini"));
    try std.testing.expect(agent_stream_provider.providerCompaction("gpt-6.1-sol") == null);
}

test "every model Codex sign-in serves is OpenAI's" {
    for ([_][]const u8{ "gpt-6.1-sol", "gpt-5.4-mini", "gpt-5.3-codex", "codex-mini-latest" }) |model| {
        errdefer std.debug.print("failed case: {s}\n", .{model});
        try std.testing.expect(agent_stream_provider.fromOpenAIOrAnthropic(model));
    }
}

test "OpenAI Codex request uses Responses input and converts AI SDK tool schemas" {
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
            .provider_replay = .{ .source = .{ .provider = .codex, .model = "gpt-5.4" }, .parts_json = "[{\"id\":\"rs_1\",\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}]" },
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "contents" },
    };
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.4",
        .instructions = &instructions,
        .messages = &messages,
        .tools = .{ .additional_functions = &.{read_file_schema} },
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true },
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gpt-5.4\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"Be concise.\"}]},") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"type\":\"function_call_output\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"encrypted_content\":\"opaque\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"parameters\":{\"type\":\"object\",\"properties\":{}}") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":{\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\":\"priority\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"max_output_tokens\"") == null);
}

test "OpenAI Codex omits reasoning when effort is auto" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const omitted = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(omitted);
    const auto_body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .reasoning = types.ReasoningEffort.auto },
    });
    defer std.testing.allocator.free(auto_body);
    try std.testing.expectEqualStrings(omitted, auto_body);
    try std.testing.expect(std.mem.find(u8, auto_body, "\"reasoning\"") == null);
}

test "codex request ignores omit reasoning summary" {
    const alloc = std.testing.allocator;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const base_default = try buildRequest(alloc, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .omit_reasoning_summary = false },
    });
    defer alloc.free(base_default);
    const omit_default = try buildRequest(alloc, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{ .omit_reasoning_summary = true },
    });
    defer alloc.free(omit_default);
    try std.testing.expectEqualStrings(base_default, omit_default);
    try std.testing.expect(std.mem.find(u8, omit_default, "reasoningSummary") == null);

    const base_reasoning = try buildRequest(alloc, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true, .omit_reasoning_summary = false },
    });
    defer alloc.free(base_reasoning);
    const omit_reasoning = try buildRequest(alloc, .{
        .model = "gpt-5.4",
        .instructions = &.{},
        .messages = &messages,
        .tool_choice = .auto,
        .provider_options = .{ .reasoning = types.ReasoningEffort.literal("high"), .fast = true, .omit_reasoning_summary = true },
    });
    defer alloc.free(omit_reasoning);
    try std.testing.expectEqualStrings(base_reasoning, omit_reasoning);
    try std.testing.expect(std.mem.find(u8, omit_reasoning, "\"summary\":\"auto\"") != null);
    try std.testing.expect(std.mem.find(u8, omit_reasoning, "reasoningSummary") == null);
}

test "OpenAI Codex sends the instructions as one developer item first in input" {
    const instructions = [_]types.ChatMessage{
        .{ .role = .system, .content = "Be concise." },
        .{ .role = .system, .content = "Use tools." },
    };
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .instructions = &instructions,
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
    const part = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("input_text", part.get("type").?.string);
    try std.testing.expectEqualStrings("Be concise.\n\nUse tools.", part.get("text").?.string);
    try std.testing.expectEqualStrings("user", input[1].object.get("role").?.string);
    try std.testing.expect(parsed.value.object.get("instructions") == null);
}

test "OpenAI Codex sends the default developer item when no instruction text is set" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
    const part = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("You are a helpful assistant.", part.get("text").?.string);
    try std.testing.expect(parsed.value.object.get("instructions") == null);
}

test "OpenAI Codex sends only the developer item when a request has no messages" {
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .instructions = &instructions,
        .messages = &.{},
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
    const part = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("Be concise.", part.get("text").?.string);
    try std.testing.expect(parsed.value.object.get("instructions") == null);
}

test "OpenAI Codex keeps the body valid when no message writes an input item" {
    const messages = [_]types.ChatMessage{.{ .role = .assistant }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("developer", input[0].object.get("role").?.string);
}

test "OpenAI Codex keeps the developer item byte-identical across turns of a session" {
    const instructions = [_]types.ChatMessage{.{ .role = .system, .content = "Be concise." }};
    const first_turn = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const later_turn = [_]types.ChatMessage{
        .{ .role = .user, .content = "Hello." },
        .{ .role = .assistant, .content = "Hi." },
        .{ .role = .user, .content = "More." },
    };
    const first = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .instructions = &instructions,
        .messages = &first_turn,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(first);
    const later = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .instructions = &instructions,
        .messages = &later_turn,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(later);

    const developer_first = "\"input\":[{\"role\":\"developer\",\"content\":[{\"type\":\"input_text\",\"text\":\"Be concise.\"}]},";
    try std.testing.expect(std.mem.find(u8, first, developer_first) != null);
    try std.testing.expect(std.mem.find(u8, later, developer_first) != null);
}

fn makeSizedProviderState(alloc: Allocator, size: usize) ![]u8 {
    const prefix = "[{\"type\":\"reasoning\",\"encrypted_content\":\"";
    const suffix = "\"}]";
    if (size < prefix.len + suffix.len) return error.TestProviderStateSizeTooSmall;
    const state = try alloc.alloc(u8, size);
    @memcpy(state[0..prefix.len], prefix);
    @memset(state[prefix.len .. size - suffix.len], 'x');
    @memcpy(state[size - suffix.len ..], suffix);
    return state;
}

fn makeSizedToolArguments(alloc: Allocator, size: usize) ![]u8 {
    const prefix = "{\"value\":\"";
    const suffix = "\"}";
    if (size < prefix.len + suffix.len) return error.TestToolArgumentsSizeTooSmall;
    const arguments = try alloc.alloc(u8, size);
    @memcpy(arguments[0..prefix.len], prefix);
    @memset(arguments[prefix.len .. size - suffix.len], 'x');
    @memcpy(arguments[size - suffix.len ..], suffix);
    return arguments;
}

fn buildOpenAICodexReplay(messages: []const types.ChatMessage) ![]u8 {
    return buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
}

fn expectOpenAICodexReplaySuccess(messages: []const types.ChatMessage) !void {
    const body = try buildOpenAICodexReplay(messages);
    std.testing.allocator.free(body);
}

fn expectOpenAICodexReplayError(expected: anyerror, messages: []const types.ChatMessage) !void {
    const result = buildOpenAICodexReplay(messages);
    if (result) |body| {
        std.testing.allocator.free(body);
        return error.TestExpectedOpenAICodexReplayError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "OpenAI Codex replay provider state accepts the limit and rejects one byte beyond" {
    {
        const provider_state = try makeSizedProviderState(std.testing.allocator, max_provider_state_bytes);
        defer std.testing.allocator.free(provider_state);
        const messages = [_]types.ChatMessage{.{
            .role = .assistant,
            .provider_replay = .{ .source = .{ .provider = .codex, .model = "gpt-5.6-sol" }, .parts_json = provider_state },
        }};
        try expectOpenAICodexReplaySuccess(&messages);
    }
    {
        const provider_state = try makeSizedProviderState(std.testing.allocator, max_provider_state_bytes + 1);
        defer std.testing.allocator.free(provider_state);
        const messages = [_]types.ChatMessage{.{
            .role = .assistant,
            .provider_replay = .{ .source = .{ .provider = .codex, .model = "gpt-5.6-sol" }, .parts_json = provider_state },
        }};
        try expectOpenAICodexReplayError(error.OpenAICodexProviderStateTooLarge, &messages);
    }
}

test "OpenAI Codex replay tool count accepts the limit and rejects one call beyond" {
    var calls: [max_tool_calls + 1]types.ToolCall = undefined;
    for (&calls) |*call| call.* = .{ .id = "call", .name = "read_file", .arguments_json = "{}" };
    var message: types.ChatMessage = .{ .role = .assistant, .tool_calls = calls[0..max_tool_calls] };
    try expectOpenAICodexReplaySuccess(&.{message});
    message.tool_calls = &calls;
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});
}

test "OpenAI Codex replay tool identities accept the limit and reject one byte beyond" {
    const identity = try std.testing.allocator.alloc(u8, max_tool_identity_bytes + 1);
    defer std.testing.allocator.free(identity);
    @memset(identity, 'i');
    var call: types.ToolCall = .{ .id = identity[0..max_tool_identity_bytes], .name = "read", .arguments_json = "{}" };
    var message: types.ChatMessage = .{ .role = .assistant, .tool_calls = &.{call} };
    try expectOpenAICodexReplaySuccess(&.{message});
    call.id = identity;
    message.tool_calls = &.{call};
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});

    call = .{ .id = "call", .name = identity[0..max_tool_identity_bytes], .arguments_json = "{}" };
    message.tool_calls = &.{call};
    try expectOpenAICodexReplaySuccess(&.{message});
    call.name = identity;
    message.tool_calls = &.{call};
    try expectOpenAICodexReplayError(error.OpenAICodexToolCallLimitExceeded, &.{message});
}

test "OpenAI Codex replay tool arguments accept the limit and reject one byte beyond" {
    {
        const arguments = try makeSizedToolArguments(std.testing.allocator, max_tool_arguments_bytes);
        defer std.testing.allocator.free(arguments);
        const calls = [_]types.ToolCall{.{ .id = "call", .name = "read", .arguments_json = arguments }};
        const messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
        try expectOpenAICodexReplaySuccess(&messages);
    }
    {
        const arguments = try makeSizedToolArguments(std.testing.allocator, max_tool_arguments_bytes + 1);
        defer std.testing.allocator.free(arguments);
        const calls = [_]types.ToolCall{.{ .id = "call", .name = "read", .arguments_json = arguments }};
        const messages = [_]types.ChatMessage{.{ .role = .assistant, .tool_calls = &calls }};
        try expectOpenAICodexReplayError(error.OpenAICodexToolArgumentsTooLarge, &messages);
    }
}

test "OpenAI Codex standard requests omit the priority service tier" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
    });
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"service_tier\"") == null);
}

test "OpenAI Codex serializes each verified image directly once" {
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Describe it." }};
    const images = [_]image_attachments.VerifiedSnapshot{.{
        .bytes = @constCast(&[_]u8{ 1, 2, 3, 4 }),
        .media_type = "image/png",
    }};
    const body = try buildRequest(std.testing.allocator, .{
        .model = "gpt-5.6-sol",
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

test "OpenAI Codex rejects a wrong-origin credential before network I/O" {
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    try std.testing.expectError(
        error.CodexSubscriptionCredentialRequired,
        agent_stream_provider.stream(std.testing.allocator, .{
            .credential = .{ .direct = .{ .secret_bytes = "gateway-key", .source = .ai_gateway_api_key } },
            .model = "gpt-5.6-sol",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = struct {
                fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
            }.ignore },
            .cancel_flag = &cancelled,
        }),
    );
    try std.testing.expectEqual(stream_provider.DeliveryCertainty.State.definitely_unsent, delivery.load());
}

test "OpenAI Codex wipes the error body it reads and parses, over the limit too" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const alloc = std.testing.allocator;
    for ([_]usize{ 16 * 1024, max_error_body_bytes }) |pad| {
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
        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var callback_context: u8 = 0;
        const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
        const streamed = agent_stream_provider.stream(scan.allocator(), .{
            .credential = .{ .direct = .{ .secret_bytes = "codex-test-token", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
            .model = "gpt-5.6-sol",
            .retry_count = 1,
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = struct {
                fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
            }.ignore },
            .admission = .{ .context = &callback_context, .admit_fn = struct {
                fn admit(_: *anyopaque) anyerror!void {}
            }.admit },
            .cancel_flag = &cancelled,
        });
        if (streamed) |_| try server.finish() else |_| server.abandon();
        var result = try streamed;
        try std.testing.expectEqual(stream_provider.FailureKind.rate_limited, result.failed.kind);
        // The detail is the caller's, past this adapter, so it goes back
        // around the scan.
        result.deinit(std.testing.allocator);
        try scan.expectWiped();
    }
}

test "OpenAI Codex unwraps truncated chunked SSE to HttpChunkTruncated" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const alloc = std.testing.allocator;
    var server = try raw_answer_testing.AnswerServer.start(alloc, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n20\r\ndata: {\"a\":");
    defer server.abandon();
    const url = try server.url(alloc, "/responses");
    defer alloc.free(url);
    const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
    defer environment.deinit();

    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const streamed = agent_stream_provider.stream(alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = "token", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
        .model = "gpt-5.6-sol",
        .retry_count = 1,
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = struct {
            fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
        }.ignore },
        .admission = .{ .context = &callback_context, .admit_fn = struct {
            fn admit(_: *anyopaque) anyerror!void {}
        }.admit },
        .cancel_flag = &cancelled,
    });
    if (streamed) |ok| {
        var owned = ok;
        owned.deinit(alloc);
        return error.TestExpectedTruncatedChunk;
    } else |err| try std.testing.expectEqual(error.HttpChunkTruncated, err);
}

test "OpenAI Codex masks the token that a reply's error event quotes" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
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
        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var callback_context: u8 = 0;
        const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
        const streamed = agent_stream_provider.stream(scan.allocator(), .{
            .credential = .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
            .model = "gpt-5.6-sol",
            .retry_count = 1,
            .messages = &messages,
            .tool_choice = .none,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = struct {
                fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
            }.ignore },
            .admission = .{ .context = &callback_context, .admit_fn = struct {
                fn admit(_: *anyopaque) anyerror!void {}
            }.admit },
            .cancel_flag = &cancelled,
        });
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

/// The failure detail a Codex reply of `wire` hands out to a request that
/// sent `token`. The caller frees it.
fn testCodexDetail(alloc: Allocator, wire: []const u8, token: []const u8) ![]u8 {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const answer = try raw_answer_testing.httpAnswer(alloc, "200 OK", wire);
    defer alloc.free(answer);
    var server = try raw_answer_testing.AnswerServer.start(alloc, answer);
    const url = try server.url(alloc, "/responses");
    defer alloc.free(url);
    const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
    defer environment.deinit();
    var cancelled = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    var callback_context: u8 = 0;
    const messages = [_]types.ChatMessage{.{ .role = .user, .content = "Hello." }};
    const streamed = agent_stream_provider.stream(alloc, .{
        .credential = .{ .direct = .{ .secret_bytes = token, .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
        .model = "gpt-5.6-sol",
        .retry_count = 1,
        .messages = &messages,
        .tool_choice = .none,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = &callback_context, .emit_fn = struct {
            fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
        }.ignore },
        .admission = .{ .context = &callback_context, .admit_fn = struct {
            fn admit(_: *anyopaque) anyerror!void {}
        }.admit },
        .cancel_flag = &cancelled,
    });
    if (streamed) |_| try server.finish() else |_| server.abandon();
    var result = try streamed;
    defer result.deinit(alloc);
    return alloc.dupe(u8, result.completed.completion.provider_failure_detail.?);
}

test "OpenAI Codex shows none of the bytes of a token that the detail's cut splits" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const alloc = std.testing.allocator;
    const token = "SECRET_MARK_0123456789";
    const stars: [token.len]u8 = @splat('*');
    // The detail fills its limit, with "..." where it was cut.
    const cut = types.provider_failure_detail_max_bytes - "...".len;
    for ([_]bool{ false, true }) |escaped| for ([_]usize{ 1, 9, token.len - 1 }) |before_cut| {
        const wire = try raw_answer_testing.responsesErrorQuotingAt(alloc, token, cut - before_cut - "invalid_api_key: ".len, escaped, 400);
        defer alloc.free(wire);
        const detail = try testCodexDetail(alloc, wire, token);
        defer alloc.free(detail);
        try std.testing.expectEqual(types.provider_failure_detail_max_bytes, detail.len);
        try std.testing.expect(std.mem.endsWith(u8, detail, "..."));
        try std.testing.expectEqualStrings(stars[0..before_cut], detail[cut - before_cut .. cut]);
        try std.testing.expectEqual(@as(u8, ' '), detail[cut - before_cut - 1]);
    };
}

test "OpenAI Codex keeps every byte of a detail with no token near its cut" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const alloc = std.testing.allocator;
    const token = "SECRET_MARK_0123456789";
    const wire = try raw_answer_testing.responsesErrorQuotingAt(alloc, token, 40, false, 2 * types.provider_failure_detail_max_bytes);
    defer alloc.free(wire);
    const detail = try testCodexDetail(alloc, wire, token);
    defer alloc.free(detail);
    const filler: [39]u8 = @splat('x');
    const stars: [token.len]u8 = @splat('*');
    const head = "invalid_api_key: " ++ &filler ++ " " ++ &stars ++ " ";
    const tail: [types.provider_failure_detail_max_bytes - "...".len - head.len]u8 = @splat('y');
    try std.testing.expectEqualStrings(head ++ &tail ++ "...", detail);
}

test "Codex request auth gives back wiped every block that held its Bearer header" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
    var headers = try requestAuthHeaders(scan.allocator(), .{ .direct = .{ .secret_bytes = "SECRET_MARK", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } });
    const sent = std.mem.eql(u8, headers.authorization orelse "", "Bearer SECRET_MARK");
    headers.deinit(scan.allocator());
    try std.testing.expect(sent);
    try scan.expectWiped();
}

test "host-managed Codex request auth omits bearer and account headers" {
    var headers = try requestAuthHeaders(std.testing.allocator, .host_managed);
    defer headers.deinit(std.testing.allocator);

    try std.testing.expect(headers.authorization == null);
    try std.testing.expect(headers.account_id == null);
}

test "OpenAI Codex SSE maps text reasoning tools and usage" {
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
    const completion = try consumeSseCallbacks(
        std.testing.allocator,
        &reader,
        .{
            .context = &capture,
            .on_content = Capture.contentChunk,
            .on_tool_start = Capture.toolStart,
            .on_reasoning = Capture.reasoningChunk,
        },
        &cancelled,
        null,
        .{},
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

test "OpenAI Codex reasoning start: an encrypted reasoning item with no summary says so before the answer" {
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

fn consumeOpenAICodexTestSse(sse_text: []const u8, limits: CodexLimits) !types.ModelCompletion {
    var reader: std.Io.Reader = .fixed(sse_text);
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    return consumeSseCallbacks(
        std.testing.allocator,
        &reader,
        .{
            .context = &callback_context,
            .on_content = struct {
                fn ignore(_: *anyopaque, _: []const u8) void {}
            }.ignore,
        },
        &cancelled,
        null,
        limits,
        null,
        .{},
        &.{},
    );
}

fn freeOpenAICodexTestCompletion(completion: types.ModelCompletion) void {
    if (completion.content) |value| std.testing.allocator.free(@constCast(value));
    types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
    if (completion.generation_id) |value| std.testing.allocator.free(@constCast(value));
    if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
}

fn expectOpenAICodexSseError(expected: anyerror, sse_text: []const u8, limits: CodexLimits) !void {
    const result = consumeOpenAICodexTestSse(sse_text, limits);
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
        return error.TestExpectedOpenAICodexSseError;
    } else |err| {
        try std.testing.expectEqual(expected, err);
    }
}

test "OpenAI Codex checked stream sizes accept the bound and reject overflow" {
    try std.testing.expectEqual(@as(usize, 7), try responses_protocol.checkedAccumulatedSize(6, 1, 7));
    try std.testing.expectError(
        error.ResourceLimitExceeded,
        responses_protocol.checkedAccumulatedSize(std.math.maxInt(usize), 1, std.math.maxInt(usize)),
    );
}

test "OpenAI Codex rejects cumulative event and byte limits" {
    const terminal_json = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}";
    const terminal_event = "data: " ++ terminal_json ++ "\n\n";
    const completion = try consumeOpenAICodexTestSse(
        terminal_event,
        .{ .events = 1, .aggregate_bytes = terminal_event.len },
    );
    defer freeOpenAICodexTestCompletion(completion);

    const event = "data: {\"type\":\"response.reasoning_summary_part.done\"}\n\n";
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        event ++ event,
        .{ .events = 1 },
    );
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        terminal_event,
        .{ .aggregate_bytes = terminal_event.len - 1 },
    );
}

test "OpenAI Codex caps total SSE bytes including ignored comment lines" {
    const terminal = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const pad = ": pad\n\n";

    // A normal stream under the default cap still succeeds.
    {
        const normal = try consumeOpenAICodexTestSse(
            "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"hello\"}\n\n" ++ terminal,
            .{},
        );
        defer freeOpenAICodexTestCompletion(normal);
        try std.testing.expectEqualStrings("hello", normal.content.?);
    }

    // Stream of `: pad\n\n` comments exceeding a bounded limit while the single
    // `data:` JSON payload stays far below the limit.
    {
        var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer wire.deinit();
        for (0..32) |_| try wire.writer.writeAll(pad);
        try wire.writer.writeAll(terminal);
        const bytes = wire.written();

        const exact = try consumeOpenAICodexTestSse(bytes, .{ .aggregate_bytes = bytes.len });
        freeOpenAICodexTestCompletion(exact);
        try expectOpenAICodexSseError(
            error.OpenAICodexResourceLimitExceeded,
            bytes,
            .{ .aggregate_bytes = bytes.len - 1 },
        );
    }

    // Default `completeFromStream` cap (`max_sse_aggregate_bytes`) accepts exact
    // 64 MiB of ignored wire bytes plus terminal event and rejects 64 MiB + 1
    // (stopping before draining an extra 1 MiB tail).
    {
        const CommentStream = struct {
            interface: std.Io.Reader,
            buf: [64 * 1024]u8 = undefined,
            pattern: []const u8,
            repeat_end: usize,
            prefix_end: usize,
            tail: []const u8,
            pos: usize = 0,

            fn init(self: *@This(), pattern: []const u8, prefix_bytes: usize, tail: []const u8) void {
                self.* = .{
                    .interface = .{
                        .vtable = &.{ .stream = std.Io.Reader.failing.vtable.stream, .readVec = readVec },
                        .buffer = &self.buf,
                        .seek = 0,
                        .end = 0,
                    },
                    .pattern = pattern,
                    .repeat_end = (prefix_bytes / pattern.len) * pattern.len,
                    .prefix_end = prefix_bytes,
                    .tail = tail,
                };
            }

            fn fill(self: *@This(), dest: []u8) std.Io.Reader.Error!usize {
                const total = self.prefix_end + self.tail.len;
                if (self.pos >= total) return error.EndOfStream;
                if (self.pos < self.repeat_end) {
                    const offset = self.pos % self.pattern.len;
                    const n = @min(dest.len, @min(self.pattern.len - offset, self.repeat_end - self.pos));
                    @memcpy(dest[0..n], self.pattern[offset .. offset + n]);
                    self.pos += n;
                    return n;
                }
                if (self.pos < self.prefix_end) {
                    const rem = self.prefix_end - self.repeat_end;
                    const offset = self.pos - self.repeat_end;
                    const n = @min(dest.len, rem - offset);
                    for (0..n) |i| {
                        const idx = offset + i;
                        dest[i] = if (idx == rem - 1) '\n' else if (idx == 0) ':' else 'a';
                    }
                    self.pos += n;
                    return n;
                }
                const offset = self.pos - self.prefix_end;
                const n = @min(dest.len, self.tail.len - offset);
                @memcpy(dest[0..n], self.tail[offset .. offset + n]);
                self.pos += n;
                return n;
            }

            fn readVec(reader: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
                const self: *@This() = @alignCast(@fieldParentPtr("interface", reader));
                for (data) |dest| if (dest.len > 0) return self.fill(dest);
                const dest = reader.buffer[reader.end..];
                if (dest.len == 0) return 0;
                reader.end += try self.fill(dest);
                return 0;
            }
        };

        const runDefault = struct {
            fn call(pattern: []const u8, total_bytes: usize, tail: []const u8, read_out: *usize) !void {
                var stream: CommentStream = undefined;
                stream.init(pattern, total_bytes - tail.len, tail);
                defer read_out.* = stream.pos;
                var cancel = std.atomic.Value(bool).init(false);
                var delivery = stream_provider.DeliveryCertainty.init();
                var evidence: stream_provider.AttemptEvidence = .{};
                var ctx: u8 = 0;
                var result = try completeFromStream(std.testing.allocator, .{
                    .credential = .{ .direct = .{ .source = .chatgpt_subscription } },
                    .model = "gpt-5.4",
                    .retry_count = 0,
                    .messages = &.{},
                    .tool_choice = .auto,
                    .provider_options = .{},
                    .trace_ctx = .{},
                    .content_capture_limit = null,
                    .delivery = &delivery,
                    .attempt_evidence = &evidence,
                    .events = .{
                        .context = &ctx,
                        .emit_fn = struct {
                            fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
                        }.ignore,
                    },
                    .cancel_flag = &cancel,
                }, &stream.interface, null);
                result.deinit(std.testing.allocator);
            }
        }.call;

        var long_comment: [64 * 1024]u8 = @splat('a');
        long_comment[0] = ':';
        long_comment[long_comment.len - 1] = '\n';

        var read_bytes: usize = 0;
        try runDefault(&long_comment, max_sse_aggregate_bytes, terminal, &read_bytes);
        try std.testing.expectEqual(max_sse_aggregate_bytes, read_bytes);

        try std.testing.expectError(
            error.OpenAICodexResourceLimitExceeded,
            runDefault(&long_comment, max_sse_aggregate_bytes + 1, terminal, &read_bytes),
        );

        try std.testing.expectError(
            error.OpenAICodexResourceLimitExceeded,
            runDefault(&long_comment, max_sse_aggregate_bytes + 1024 * 1024, terminal, &read_bytes),
        );
        try std.testing.expect(read_bytes <= max_sse_aggregate_bytes + long_comment.len);
        try std.testing.expect(gateway_client.networkFailureEvidence(error.OpenAICodexResourceLimitExceeded, .possibly_sent) == null);
    }

    // Fixed-seed check across varied comment padding lengths, ignored SSE fields,
    // and split read-buffer sizes.
    {
        var prng = std.Random.DefaultPrng.init(0x636f6465_78535345);
        const random = prng.random();
        var wire: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer wire.deinit();
        var read_buf: [64]u8 = undefined;

        for (0..64) |_| {
            wire.clearRetainingCapacity();
            const line_count = random.intRangeAtMost(usize, 1, 24);
            for (0..line_count) |_| {
                switch (random.intRangeAtMost(u8, 0, 4)) {
                    0 => try wire.writer.writeAll(pad),
                    1 => {
                        try wire.writer.writeByte(':');
                        try wire.writer.splatByteAll('x', random.intRangeAtMost(usize, 0, 128));
                        try wire.writer.writeAll(if (random.boolean()) "\r\n" else "\n");
                    },
                    2 => try wire.writer.writeAll("event: ping\n"),
                    3 => try wire.writer.writeAll("retry: 1000\r\n"),
                    else => try wire.writer.writeByte('\n'),
                }
            }
            const delta_event = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"ok\"}\n\n";
            if (random.boolean()) try wire.writer.writeAll(delta_event);
            try wire.writer.writeAll(terminal);

            const bytes = wire.written();
            const chunk_len = random.intRangeAtMost(usize, 1, read_buf.len);
            var cancelled = std.atomic.Value(bool).init(false);
            var ctx: u8 = 0;
            const callbacks: responses_protocol.StreamCallbacks = .{
                .context = &ctx,
                .on_content = struct {
                    fn ignore(_: *anyopaque, _: []const u8) void {}
                }.ignore,
            };

            var exact_fixed: std.Io.Reader = .fixed(bytes);
            var exact_limited = exact_fixed.limited(.unlimited, read_buf[0..chunk_len]);
            const ok = try consumeSseCallbacks(std.testing.allocator, &exact_limited.interface, callbacks, &cancelled, null, .{ .aggregate_bytes = bytes.len }, null, .{}, &.{});
            freeOpenAICodexTestCompletion(ok);

            var over_fixed: std.Io.Reader = .fixed(bytes);
            var over_limited = over_fixed.limited(.unlimited, read_buf[0..chunk_len]);
            try std.testing.expectError(
                error.OpenAICodexResourceLimitExceeded,
                consumeSseCallbacks(std.testing.allocator, &over_limited.interface, callbacks, &cancelled, null, .{ .aggregate_bytes = bytes.len - 1 }, null, .{}, &.{}),
            );
        }
    }
}

test "OpenAI Codex gives an oversized call id an fx id and rejects an oversized tool name" {
    const completion = try consumeOpenAICodexTestSse(
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call\",\"name\":\"ok\"}}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"call\",\"name\":\"ok\",\"arguments\":\"{}\"}}\n\n" ++
            "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
        .{ .tool_identity_bytes = 3 },
    );
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[0].id);
    try expectOpenAICodexSseError(
        error.OpenAICodexToolCallLimitExceeded,
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"ok\",\"name\":\"read\"}}\n\n",
        .{ .tool_identity_bytes = 3 },
    );
}

test "OpenAI Codex bounds every streamed argument representation and cleans staged state" {
    const prefix =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}}\n\n";
    const cases = [_][]const u8{
        prefix ++ "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"four\"}\n\n",
        prefix ++ "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"four\"}\n\n",
        prefix ++ "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"arguments\":\"four\"}}\n\n",
    };
    for (cases) |sse_text| {
        // Only the event after the shared prefix tells the cases apart, and it
        // fits one line of the test runner's output.
        errdefer std.debug.print("failed case: {s}\n", .{std.mem.trimEnd(u8, sse_text[prefix.len..], "\n")});
        try expectOpenAICodexSseError(
            error.OpenAICodexToolArgumentsTooLarge,
            sse_text,
            .{ .tool_arguments_bytes = 3 },
        );
    }
}

test "OpenAI Codex rejects oversized encrypted provider state" {
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"opaque\"}}\n\n",
        .{ .provider_state_bytes = 16 },
    );
}

test "OpenAI Codex provider state accepts the exact framed limit" {
    const expected_state = "[{\"type\":\"reasoning\",\"encrypted_content\":\"a\"},{\"type\":\"reasoning\",\"encrypted_content\":\"b\"}]";
    const sse_text =
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"a\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"reasoning\",\"encrypted_content\":\"b\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n";
    const completion = try consumeOpenAICodexTestSse(
        sse_text,
        .{ .provider_state_bytes = expected_state.len },
    );
    defer freeOpenAICodexTestCompletion(completion);
    try std.testing.expectEqualStrings(expected_state, completion.provider_state_json.?);
    try expectOpenAICodexSseError(
        error.OpenAICodexResourceLimitExceeded,
        sse_text,
        .{ .provider_state_bytes = expected_state.len - 1 },
    );
}

test "OpenAI Codex rejects a 129th streamed tool call" {
    var stream: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stream.deinit();
    for (0..129) |index| {
        try stream.writer.print(
            "data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"call_id\":\"call_{d}\",\"name\":\"read_file\"}}}}\n\n",
            .{ index, index },
        );
    }
    try stream.writer.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n");

    const result = consumeOpenAICodexTestSse(stream.written(), .{});
    if (result) |completion| {
        freeOpenAICodexTestCompletion(completion);
        return error.TestExpectedToolCallLimit;
    } else |err| {
        try std.testing.expectEqual(error.OpenAICodexToolCallLimitExceeded, err);
    }
}

const stream_fuzz = @import("stream_fuzz_testing.zig");

fn fuzzResponsesChunkedStream(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var reasoning: stream_fuzz.Text = .{};
    try reasoning.generate(arena, smith, "", "", false);
    var content: stream_fuzz.Text = .{};
    try content.generate(arena, smith, "", "", false);
    const with_tool = smith.boolWeighted(1, 1);
    var arguments: stream_fuzz.Text = .{};
    try arguments.generate(arena, smith, "{\"path\":\"", "\"}", true);

    // Each output item has its own index. Its closing `output_item.done`
    // event is optional, and when sent it repeats the complete text.
    var wire_buffer: std.Io.Writer.Allocating = .init(arena);
    const wire = &wire_buffer.writer;
    var index: usize = 0;
    if (reasoning.text.items.len > 0) {
        try wire.print("data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"reasoning\"}}}}\n\n", .{index});
        for (try reasoning.pieces(arena)) |piece| {
            try wire.print("data: {{\"type\":\"response.reasoning_summary_text.delta\",\"output_index\":{d},\"delta\":{f}}}\n\n", .{ index, std.json.fmt(piece, .{}) });
        }
        if (smith.boolWeighted(1, 1)) {
            try wire.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}}}\n\n", .{index});
        }
        index += 1;
    }
    if (content.text.items.len > 0) {
        try wire.print("data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"message\"}}}}\n\n", .{index});
        for (try content.pieces(arena)) |piece| {
            if (smith.boolWeighted(1, 7)) try wire.writeAll(": ping\n\n");
            try wire.print("data: {{\"type\":\"response.output_text.delta\",\"output_index\":{d},\"delta\":{f}}}\n\n", .{ index, std.json.fmt(piece, .{}) });
        }
        if (smith.boolWeighted(1, 1)) {
            try wire.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[{{\"type\":\"output_text\",\"text\":{f}}}]}}}}\n\n", .{ index, std.json.fmt(content.text.items, .{}) });
        }
        index += 1;
    }
    if (with_tool) {
        try wire.print("data: {{\"type\":\"response.output_item.added\",\"output_index\":{d},\"item\":{{\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}}}\n\n", .{index});
        for (try arguments.pieces(arena)) |piece| {
            try wire.print("data: {{\"type\":\"response.function_call_arguments.delta\",\"output_index\":{d},\"delta\":{f}}}\n\n", .{ index, std.json.fmt(piece, .{}) });
        }
        if (smith.boolWeighted(1, 1)) {
            try wire.print("data: {{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":{{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"read_file\",\"arguments\":{f}}}}}\n\n", .{ index, std.json.fmt(arguments.text.items, .{}) });
        }
    }
    try wire.writeAll("data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":10,\"output_tokens\":4}}}\n\n");

    const read_buffer = try stream_fuzz.readBuffer(arena, smith);
    var fixed = std.Io.Reader.fixed(wire_buffer.written());
    var source = fixed.limited(.unlimited, read_buffer);
    var deltas: stream_fuzz.Deltas = .{ .alloc = arena };
    var cancelled = std.atomic.Value(bool).init(false);
    const completion = try consumeSseCallbacks(
        std.testing.allocator,
        &source.interface,
        .{
            .context = &deltas,
            .on_content = stream_fuzz.Deltas.onContent,
            .on_reasoning = stream_fuzz.Deltas.onReasoning,
        },
        &cancelled,
        null,
        .{},
        null,
        .{},
        &.{stream_fuzz.held_key},
    );
    defer {
        if (completion.content) |value| std.testing.allocator.free(@constCast(value));
        types.freeToolCallSlice(std.testing.allocator, @constCast(completion.tool_calls));
        if (completion.provider_state_json) |value| std.testing.allocator.free(@constCast(value));
    }

    try std.testing.expectEqualStrings(content.text.items, completion.content orelse "");
    try deltas.expectEqual(content.text.items, reasoning.text.items);
    try stream_fuzz.expectToolCall(completion.tool_calls, with_tool, "call_1", arguments.text.items);
}

test "Responses streams give the same result however they are cut into events and reads" {
    try std.testing.fuzz({}, fuzzResponsesChunkedStream, .{
        .corpus = &(.{""} ++ @import("fuzz_corpus").responses_stream.*),
    });
}

/// The completion of a Responses stream read from `reader` by a request that
/// sent `secrets`. Free it with `freeCodexFailedCompletion`.
fn consumeCodexTestSseSending(reader: *std.Io.Reader, secrets: []const []const u8) !types.ModelCompletion {
    var cancelled = std.atomic.Value(bool).init(false);
    var callback_context: u8 = 0;
    const ignore = struct {
        fn chunk(_: *anyopaque, _: []const u8) void {}
    }.chunk;
    return consumeSseCallbacks(std.testing.allocator, reader, .{ .context = &callback_context, .on_content = ignore }, &cancelled, null, .{}, null, .{}, secrets);
}

fn freeCodexFailedCompletion(completion: types.ModelCompletion) void {
    if (completion.provider_failure_detail) |value| std.testing.allocator.free(@constCast(value));
    freeOpenAICodexTestCompletion(completion);
}

test "a Responses error masks a held secret whole when another sits inside it or overlaps it, whichever comes first" {
    const quoted = "tenantA-inner-key-suffix";
    const wire = "data: {\"type\":\"error\",\"code\":\"invalid_api_key\",\"message\":\"refused " ++ quoted ++ "\"}\n\n";
    const stars: [quoted.len]u8 = @splat('*');
    const orders = [_][]const []const u8{
        &.{ "inner-key", quoted },
        &.{ quoted, "inner-key" },
        &.{ "tenantA-inner", "inner-key-suffix" },
    };
    for (orders) |secrets| {
        errdefer std.debug.print("failed case: {s} then {s}\n", .{ secrets[0], secrets[1] });
        var reader: std.Io.Reader = .fixed(wire);
        const completion = try consumeCodexTestSseSending(&reader, secrets);
        defer freeCodexFailedCompletion(completion);
        try std.testing.expectEqualStrings("invalid_api_key: refused " ++ &stars, completion.provider_failure_detail.?);
    }
}

fn fuzzResponsesErrorShowsNoKeyPiece(_: void, smith: *std.testing.Smith) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const code = try stream_fuzz.heldKeyText(arena, smith, 64);
    const message = try stream_fuzz.heldKeyText(arena, smith, 2 * types.provider_failure_detail_max_bytes);
    // A custom connection also sends a header value, which can sit inside the key.
    const secrets: []const []const u8 = if (smith.boolWeighted(1, 1)) &.{ stream_fuzz.inner_key, stream_fuzz.held_key } else &.{stream_fuzz.held_key};
    const wire = try arena.print("data: {{\"type\":\"error\",\"code\":{f},\"message\":{f}}}\n\n", .{ std.json.fmt(code, .{}), std.json.fmt(message, .{}) });
    const read_buffer = try stream_fuzz.readBuffer(arena, smith);
    var fixed = std.Io.Reader.fixed(wire);
    var source = fixed.limited(.unlimited, read_buffer);
    const completion = try consumeCodexTestSseSending(&source.interface, secrets);
    defer freeCodexFailedCompletion(completion);
    try stream_fuzz.expectNoPieceOf(completion.provider_failure_detail orelse "", stream_fuzz.held_key);
}

test "a Responses error event shows no piece of a held secret, wherever it falls and whatever secret sits inside it" {
    const fuzz_seed = @import("fuzz_seed");
    const seeds = [_][]const u8{
        // The key across the message's cut, with the header value inside it masked first.
        fuzz_seed.encode(&.{ .{ .bytes = "" }, .{ .int = 0 }, .{ .bytes = &@as([300]u8, @splat('x')) }, .{ .int = 1 }, .{ .int = 240 }, .{ .int = 1 }, .{ .int = 64 } }),
        // The key in the code and early in the message, read a byte at a time.
        fuzz_seed.encode(&.{ .{ .bytes = "bad" }, .{ .int = 1 }, .{ .int = 3 }, .{ .bytes = &@as([20]u8, @splat(0xc0)) }, .{ .int = 1 }, .{ .int = 10 }, .{ .int = 0 }, .{ .int = 1 } }),
    };
    try fuzz_seed.expectSeedsReadWhole({}, fuzzResponsesErrorShowsNoKeyPiece, &seeds);
    try std.testing.fuzz({}, fuzzResponsesErrorShowsNoKeyPiece, .{
        .corpus = &(.{""} ++ seeds ++ @import("fuzz_corpus").responses_error_key.*),
    });
}

test "a Codex event that is not JSON resends, and a duplicate key still ends the turn" {
    const partial = "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"partial\"}\n\n";
    try expectOpenAICodexSseError(error.MalformedOpenAICodexSseEvent, partial ++ "data: {not-json}\n\n", .{});
    try std.testing.expect(gateway_client.networkFailureEvidence(error.MalformedOpenAICodexSseEvent, .possibly_sent) != null);
    try expectOpenAICodexSseError(error.InvalidOpenAICodexSseEvent, partial ++ "data: {\"type\":\"a\",\"type\":\"b\"}\n\n", .{});
    try std.testing.expect(gateway_client.networkFailureEvidence(error.InvalidOpenAICodexSseEvent, .possibly_sent) == null);
}

test "eb03: ChatMessage.input_id leaves Codex request body byte-identical" {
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
        .model = "gpt-5",
        .instructions = &instructions,
        .messages = &without_id,
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer alloc.free(body_without);
    const body_with = try buildRequest(alloc, .{
        .model = "gpt-5",
        .instructions = &instructions,
        .messages = &with_id,
        .tool_choice = .auto,
        .provider_options = .{},
    });
    defer alloc.free(body_with);
    try std.testing.expectEqualStrings(body_without, body_with);
}

// The Fast Talker of live steering v2 on the Codex route: its requests go
// to the Codex endpoint on the active ChatGPT account, with the Talker's own
// model and effort (`tests/tla/talker/TalkerConnection.tla`).
const talker_route = @import("talker_route_testing.zig");
const talker_module = @import("../core/talker/talker.zig");
const model_catalog = @import("../core/gateway/model_catalog.zig");

/// The Codex route on the shared Talker catalog. Free with `deinit`.
const TalkerCodex = struct {
    catalog: std.ArrayList(model_catalog.ModelCatalogEntry),

    fn init() !TalkerCodex {
        const result = try @import("openai_codex_models.zig").catalogFromBody(std.testing.allocator, talker_module.fixtures.codex_catalog);
        return .{ .catalog = switch (result) {
            .catalog => |catalog| catalog,
            .failure => return error.TestCatalogRefused,
        } };
    }

    fn deinit(self: *TalkerCodex) void {
        model_catalog.freeModelCatalog(std.testing.allocator, &self.catalog);
    }

    fn route(self: *const TalkerCodex) talker_route.Route {
        return .{
            .provider = agent_stream_provider,
            .provider_id = .codex,
            .endpoint_env = e2e_endpoint_env,
            .catalog = self.catalog.items,
            .authoritative = bundle_capabilities.authoritative_model_catalog,
            .main_model = "gpt-main",
        };
    }
};

fn codexSignIn(token: []const u8, account: []const u8) types.CredentialLease {
    return talker_route.signIn(.chatgpt_subscription, token, account);
}

test "a Codex Fast Talker request keeps the account and session, sends its own model and effort, and never reaches AI Gateway" {
    const alloc = std.testing.allocator;
    var codex = try TalkerCodex.init();
    defer codex.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, codex.route(), &.{.{ .events = talker_route.replies.status }});
    defer harness.stop();

    try harness.ask(1, "{\"codex\":{\"model\":\"gpt-mini\"},\"grok\":{\"model\":\"grok-mini\"}}", codexSignIn("codex-token-1", "acct-1"));
    var report = harness.report(1);
    defer report.deinit(alloc);
    try std.testing.expectEqual(@import("../core/live_steering/live_steering.zig").Intent.status, report.outcome.reply.intent);
    try std.testing.expectEqual(@as(?u64, 18), report.usage.output_tokens);

    const request = harness.server.waitFor(1)[0];
    try std.testing.expect(std.mem.startsWith(u8, request.head, "POST /responses "));
    try std.testing.expectEqualStrings("Bearer codex-token-1", request.header("authorization").?);
    try std.testing.expectEqualStrings("acct-1", request.header("chatgpt-account-id").?);
    try std.testing.expectEqualStrings(talker_route.session_id, request.header("session-id").?);
    const body = request.body;
    // The Codex entry's model at that model's lowest level, never the main effort.
    try std.testing.expect(std.mem.find(u8, body, "\"model\":\"gpt-mini\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":{\"effort\":\"none\"") != null);
    // A fresh request: no stored response, no earlier one, one user message.
    try std.testing.expect(std.mem.find(u8, body, "\"store\":false") != null);
    try std.testing.expect(std.mem.find(u8, body, "previous_response_id") == null);
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"role\":\"user\""));
    try std.testing.expect(std.mem.find(u8, body, "Did the connection test pass?") != null);
    // ask_user_question alone, no AI Gateway routing, and no output cap,
    // which the Codex endpoint refuses.
    try std.testing.expectEqual(@as(usize, 1), talker_route.count(body, "\"type\":\"function\""));
    try std.testing.expect(std.mem.find(u8, body, "\"name\":\"ask_user_question\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"only\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "max_output_tokens") == null);
    try harness.expectNoGatewayRequest();
}

test "a Codex Fast Talker effort follows the Talker model: effort only, no levels, auto, and a model the account lacks" {
    const alloc = std.testing.allocator;
    var codex = try TalkerCodex.init();
    defer codex.deinit();
    const status: talker_route.Reply = .{ .events = talker_route.replies.status };
    const harness = try talker_route.Harness.start(alloc, std.testing.io, codex.route(), &.{ status, status, status });
    defer harness.stop();
    const account = codexSignIn("codex-token-1", "acct-1");

    const Case = struct { settings: []const u8, model: []const u8, effort: ?[]const u8 };
    const cases = [_]Case{
        .{ .settings = "{\"codex\":{\"effort\":\"high\"}}", .model = "\"model\":\"gpt-main\"", .effort = "\"reasoning\":{\"effort\":\"high\"" },
        .{ .settings = "{\"codex\":{\"model\":\"gpt-plain\",\"effort\":\"low\"}}", .model = "\"model\":\"gpt-plain\"", .effort = null },
        .{ .settings = "{\"codex\":{\"effort\":\"auto\"}}", .model = "\"model\":\"gpt-main\"", .effort = null },
    };
    for (cases, 1..) |case, input| {
        errdefer std.debug.print("failed case: {s}\n", .{case.settings});
        try harness.ask(input, case.settings, account);
        var report = harness.report(input);
        report.deinit(alloc);
        const body = harness.server.waitFor(input)[input - 1].body;
        try std.testing.expect(std.mem.find(u8, body, case.model) != null);
        if (case.effort) |effort| {
            try std.testing.expect(std.mem.find(u8, body, effort) != null);
        } else try std.testing.expect(std.mem.find(u8, body, "\"reasoning\"") == null);
    }
    // Codex's catalog lists every model the account can use: nothing is sent.
    try harness.expectFallback(9, "{\"codex\":{\"model\":\"gpt-gone\"}}", account);
    try harness.expectNoGatewayRequest();
}

test "a Codex sign-in change reaches the next Fast Talker request, and the one in flight keeps its own" {
    const alloc = std.testing.allocator;
    var codex = try TalkerCodex.init();
    defer codex.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, codex.route(), &.{
        .{ .held = talker_route.replies.status },
        .{ .events = talker_route.replies.status },
    });
    defer harness.stop();

    try harness.ask(1, "{}", codexSignIn("codex-token-1", "acct-1"));
    _ = harness.server.waitFor(1);
    // A token refresh or another account: the host's next ask carries it.
    try harness.ask(2, "{}", codexSignIn("codex-token-2", "acct-2"));
    var second = harness.report(2);
    defer second.deinit(alloc);
    harness.server.release(0);
    var first = harness.report(1);
    defer first.deinit(alloc);
    try std.testing.expect(first.outcome == .reply and second.outcome == .reply);

    const requests = harness.server.waitFor(2);
    try std.testing.expectEqualStrings("Bearer codex-token-1", requests[0].header("authorization").?);
    try std.testing.expectEqualStrings("acct-1", requests[0].header("chatgpt-account-id").?);
    try std.testing.expectEqualStrings("Bearer codex-token-2", requests[1].header("authorization").?);
    try std.testing.expectEqualStrings("acct-2", requests[1].header("chatgpt-account-id").?);
    try harness.expectNoGatewayRequest();
}

test "a Codex Fast Talker timeout and cancel leave the main stream running" {
    const alloc = std.testing.allocator;
    var codex = try TalkerCodex.init();
    defer codex.deinit();
    const harness = try talker_route.Harness.start(alloc, std.testing.io, codex.route(), &.{
        .{ .held = talker_route.replies.main },
        .silent,
        .silent,
    });
    defer harness.stop();
    const account = codexSignIn("codex-token-1", "acct-1");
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

    // The main request was never touched: it ends with its own reply.
    harness.server.release(0);
    const text = try main.finish(std.testing.io);
    defer alloc.free(text);
    try std.testing.expectEqualStrings("The database tests passed.", text);
    const requests = harness.server.waitFor(3);
    try std.testing.expect(std.mem.find(u8, requests[0].body, "\"reasoning\":{\"effort\":\"high\"") != null);
    try std.testing.expect(std.mem.find(u8, requests[1].body, "\"reasoning\":{\"effort\":\"low\"") != null);
    try harness.expectNoGatewayRequest();
}

test "OpenAI Codex streamPrepared honors request deadline on connect and silent response head" {
    const raw_answer_testing = @import("raw_answer_testing.zig");
    const test_server = @import("responses_test_server.zig");
    const alloc = std.testing.allocator;
    const Callbacks = struct {
        fn ignore(_: *anyopaque, _: stream_provider.Event) void {}
        fn admit(_: *anyopaque) anyerror!void {}
    };
    const payload = "{\"model\":\"gpt-5.6-luna\",\"input\":[]}";

    // Already-expired deadline stops before connecting to the server.
    {
        const server = try test_server.Server.start(alloc, std.testing.io, &.{.silent});
        defer server.stop();
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var callback_context: u8 = 0;
        const expired = std.Io.Clock.Timestamp.now(io_mod.getIo(), .awake);
        const streamed = streamPrepared(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "token", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
            .model = "gpt-5.6-luna",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .required,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = expired,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = Callbacks.ignore },
            .admission = .{ .context = &callback_context, .admit_fn = Callbacks.admit },
            .cancel_flag = &cancelled,
        }, payload);
        if (streamed) |ok| {
            var owned = ok;
            owned.deinit(alloc);
            return error.TestExpectedTimeout;
        } else |err| try std.testing.expectEqual(error.Timeout, err);
        try std.testing.expectEqual(@as(usize, 0), server.received().len);
    }

    // Active deadline aborts a connected request whose response head stays silent.
    {
        const server = try test_server.Server.start(alloc, std.testing.io, &.{.silent});
        defer server.stop();
        const url = try server.url(alloc, "/responses");
        defer alloc.free(url);
        const environment = try raw_answer_testing.Env.install(alloc, &.{.{ e2e_endpoint_env, url }});
        defer environment.deinit();

        var cancelled = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var callback_context: u8 = 0;
        const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
            .clock = .awake,
            .raw = .fromMilliseconds(200),
        });
        const streamed = streamPrepared(alloc, .{
            .credential = .{ .direct = .{ .secret_bytes = "token", .source = .chatgpt_subscription, .account_id = "acct_codex_test" } },
            .model = "gpt-5.6-luna",
            .retry_count = 1,
            .messages = &.{},
            .tool_choice = .required,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = 16 * 1024,
            .deadline = deadline,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &callback_context, .emit_fn = Callbacks.ignore },
            .admission = .{ .context = &callback_context, .admit_fn = Callbacks.admit },
            .cancel_flag = &cancelled,
        }, payload);
        if (streamed) |ok| {
            var owned = ok;
            owned.deinit(alloc);
            return error.TestExpectedTimeout;
        } else |err| try std.testing.expectEqual(error.Timeout, err);
        try std.testing.expectEqual(@as(usize, 1), server.received().len);
    }
}
