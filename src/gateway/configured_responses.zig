//! The OpenAI Responses protocol for a custom model connection whose
//! settings say `"protocol": "openai-responses"`
//! (`src/core/config/configured_provider.zig`): the request body and the
//! streamed reply. The wire format is `responses_protocol.zig`'s, which the
//! ChatGPT and Grok adapters share; `configured_transport.zig` sends it.
const std = @import("std");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const responses_protocol = @import("responses_protocol.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const request_fragment = @import("../core/config/request_fragment.zig");
const model_provider = @import("../core/config/model_provider.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const debug_trace = @import("../core/shared/debug_trace.zig");
const sse = @import("sse.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    tool_choice_mode: configured_provider.ToolChoiceMode = .omit,
    /// The connection's bound identity, borrowed during serialization. Replay
    /// recorded for another endpoint is left out.
    provider: *const model_provider.ProviderId,
    /// The model's own request fields, from the connection's settings.
    request_fields: request_fragment.Fragment = .{},
    /// The fields of the effort level the request carries; null when the
    /// model does not declare that level, and then a request that names one
    /// is refused (`tests/tla/configured_provider/ConfiguredRequest.tla`
    /// EffortOnlyWhenDeclared).
    effort_fields: ?request_fragment.Fragment = null,
    /// Ask for the reply's reasoning back encrypted. Only for a model whose
    /// settings declare effort levels: OpenAI refuses the request for a model
    /// that does not reason, and settings cannot take the field out.
    include_reasoning: bool = false,
};

const max_event_bytes: usize = 1024 * 1024;
const max_stream_bytes: usize = 64 * 1024 * 1024;
const max_events: usize = 100_000;
const max_tool_calls: usize = 128;
const max_tool_identity_bytes: usize = 1024;
const max_tool_arguments_bytes: usize = 4 * 1024 * 1024;
const max_provider_state_bytes: usize = 4 * 1024 * 1024;

const stream_limits = responses_protocol.StreamLimits{
    .aggregate_bytes = max_stream_bytes,
    .count_json_bytes = false,
    .events = max_events,
    .tool_calls = max_tool_calls,
    .tool_identity_bytes = max_tool_identity_bytes,
    .tool_arguments_bytes = max_tool_arguments_bytes,
    .provider_state_bytes = max_provider_state_bytes,
};

/// The request body. Caller owns it. The settings' fields come last, so
/// every field above them is fx's own and a fragment cannot name one.
pub fn build_request(alloc: Allocator, request: stream_provider.RequestData, options: Options) ![]u8 {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const provider_options = request.provider_options;
    if (provider_options.reasoning != null and options.effort_fields == null) return error.UnsupportedProviderOption;
    if (provider_options.fast or provider_options.prompt_caching or provider_options.provider_order.len != 0) return error.UnsupportedProviderOption;
    if (request.max_output_tokens == 0) return error.InvalidOutputLimit;
    if (request.response_format) |format| if (format.schema != .object) return error.UnsupportedResponseFormat;
    const budget: image_attachments.CaptureBudget = if (request.budget) |value|
        .{ .deadline = value.deadline, .cancel_flag = value.cancel_flag }
    else
        .{};
    try budget.check();
    const projected = try types.projectProviderReplay(alloc, request.messages, .{ .provider = options.provider.*, .model = request.model });
    defer if (projected) |messages| alloc.free(messages);
    if (projected != null) debug_trace.logf("gateway", "provider_replay_omitted reason=source_mismatch", .{});

    var instructions: std.Io.Writer.Allocating = .init(alloc);
    defer instructions.deinit();
    for (request.instructions) |instruction| {
        const text = instruction.content.?;
        if (text.len == 0) continue;
        if (instructions.written().len > 0) try instructions.writer.writeAll("\n\n");
        try instructions.writer.writeAll(text);
    }

    var tools = try selectTools(alloc, request);
    defer tools.deinit(alloc);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const writer = &out.writer;
    try writer.writeAll("{\"model\":");
    try text_utils.writeJsonCompact(request.model, writer);
    // fx keeps the conversation itself, so the server stores nothing.
    try writer.writeAll(",\"stream\":true,\"store\":false");
    try writer.writeAll(",\"input\":[");
    // The system text leads `input`, so its bytes stay the same from turn to turn.
    const has_system = instructions.written().len > 0;
    var system_end: usize = 0;
    if (has_system) {
        try writer.writeAll("{\"role\":\"system\",\"content\":[{\"type\":\"input_text\",\"text\":");
        try text_utils.writeJsonCompact(instructions.written(), writer);
        try writer.writeAll("}]}");
        system_end = out.written().len;
        try writer.writeByte(',');
    }
    const items_start = out.written().len;
    // Replay and image scratch must not grow the body's own buffer, as the
    // ChatGPT and Grok adapters keep it apart.
    try responses_protocol.writeInput(writer, std.heap.c_allocator, projected orelse request.messages, request.verified_images, .{
        .tool_calls = max_tool_calls,
        .tool_identity_bytes = max_tool_identity_bytes,
        .tool_arguments_bytes = max_tool_arguments_bytes,
        .provider_state_bytes = max_provider_state_bytes,
    }, budget);
    // No message wrote an item, so drop the separator: JSON has no trailing comma.
    if (has_system and out.written().len == items_start) out.shrinkRetainingCapacity(system_end);
    try writer.writeByte(']');
    const tool_count = if (request.tool_choice == .none) 0 else try responses_protocol.writeTools(writer, alloc, tools.selection);
    if (tool_count > 0) {
        if (options.tool_choice_mode == .send) {
            const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
            try writer.writeAll(",\"tool_choice\":");
            try text_utils.writeJsonCompact(@tagName(choice), writer);
        }
        if (provider_options.parallel_tool_calls) |parallel| {
            try writer.writeAll(",\"parallel_tool_calls\":");
            try text_utils.writeJsonCompact(parallel, writer);
        }
    }
    // With nothing stored, a reasoning model's reasoning travels back
    // encrypted, so a later turn can send it again.
    if (options.include_reasoning) try writer.writeAll(",\"include\":[\"reasoning.encrypted_content\"]");
    if (request.response_format) |format| {
        try writer.writeAll(",\"text\":{\"format\":{\"type\":\"json_schema\",\"name\":");
        try text_utils.writeJsonCompact(format.name, writer);
        if (format.description.len != 0) {
            try writer.writeAll(",\"description\":");
            try text_utils.writeJsonCompact(format.description, writer);
        }
        try writer.writeAll(",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeAll(",\"strict\":true}}");
    }
    if (request.max_output_tokens) |limit| try fmt_rt.print(writer, ",\"max_output_tokens\":{d}", .{limit});
    const effort_fields = if (provider_options.reasoning != null) options.effort_fields orelse request_fragment.Fragment{} else request_fragment.Fragment{};
    try request_fragment.write(writer, options.request_fields, effort_fields);
    try writer.writeByte('}');
    return out.toOwnedSlice();
}

/// The request's tools, with the image fallback's `vision` tool added when
/// the request may use it, and alone when it must, as the gateway sends it.
const SelectedTools = struct {
    selection: stream_provider.ToolSelection,
    /// Owned when the vision tool was added to the request's own list.
    added: ?[]model_tool_schema.FunctionSchema = null,

    fn deinit(self: *SelectedTools, alloc: Allocator) void {
        if (self.added) |functions| alloc.free(functions);
        self.* = undefined;
    }
};

fn selectTools(alloc: Allocator, request: stream_provider.RequestData) !SelectedTools {
    const tools = request.tools;
    if (request.vision_mode == .unavailable) return .{ .selection = tools };
    const vision = tools.registry.lookup("vision") orelse return error.InvalidToolSelection;
    if (request.vision_mode == .required) {
        const only: []const model_tool_schema.FunctionSchema = (&vision.model_schema)[0..1];
        return .{ .selection = .{ .registry = tools.registry, .additional_functions = only } };
    }
    for (tools.advertised_names) |name| if (std.mem.eql(u8, name, "vision")) return .{ .selection = tools };
    for (tools.additional_functions) |function| if (std.mem.eql(u8, function.name, "vision")) return .{ .selection = tools };
    const functions = try std.mem.concat(alloc, model_tool_schema.FunctionSchema, &.{ tools.additional_functions, &.{vision.model_schema} });
    var selection = tools;
    selection.additional_functions = functions;
    return .{ .selection = selection, .added = functions };
}

/// Reads a successful streamed reply. The result owns the completion, whose
/// failure detail masks `secrets` before it is cut.
pub fn consume(alloc: Allocator, reader: *std.Io.Reader, request: stream_provider.ModelRequest, progress: ?sse.Progress, secrets: []const []const u8) !stream_provider.Result {
    var events = request.events;
    var reducer = try responses_protocol.Reducer.init(alloc, .{ .messages = request.messages, .current_turn_messages = request.current_turn_messages });
    defer reducer.deinit(alloc);
    reducer.requested_model = request.model;
    reducer.secrets = secrets;
    var lines: sse.Reader = .{ .max_event_bytes = max_event_bytes, .max_total_bytes = max_stream_bytes, .progress = progress };
    defer lines.deinit(alloc);
    const callbacks = responses_protocol.StreamCallbacks{
        .context = &events,
        .on_content = stream_provider.EventSink.onContentChunk,
        .on_tool_start = stream_provider.EventSink.onToolStart,
        .on_reasoning = stream_provider.EventSink.onReasoningChunk,
        .on_reasoning_start = stream_provider.EventSink.onReasoningStart,
        .on_tool_input = stream_provider.EventSink.onToolInputChunk,
        .on_tool_input_progress = stream_provider.EventSink.onToolInputProgress,
    };
    while (lines.next(alloc, reader, request.cancel_flag) catch |err| return named(err)) |json_text| {
        // Some servers end with the Chat Completions sentinel as well.
        if (std.mem.eql(u8, json_text, "[DONE]")) break;
        const before = reducer.content_marks;
        const done = reducer.applyJson(alloc, json_text, callbacks, request.cancel_flag, request.content_capture_limit, stream_limits) catch |err| return named(err);
        if (reducer.content_marks != before) if (progress) |p| p.mark_fn(p.context, .content);
        if (done) break;
    }
    const completion = reducer.finish(alloc, request.cancel_flag, stream_limits) catch |err| return named(err);
    return .{ .completed = .{ .completion = completion, .ownership = .owned } };
}

/// The shared reducer's errors under names that say which protocol failed;
/// request recovery resends an unreadable reply by these names
/// (`src/gateway/client.zig` isUnreadableReply).
fn named(err: anyerror) anyerror {
    return switch (err) {
        error.InvalidEvent => error.InvalidResponsesEvent,
        error.MalformedEvent => error.MalformedResponsesEvent,
        error.EventTooLarge => error.ResponsesEventTooLarge,
        error.StreamIncomplete => error.ResponsesStreamIncomplete,
        else => err,
    };
}

fn test_provider() model_provider.ProviderId {
    var identity = model_provider.parse("local").?;
    identity.configured.binding = @splat(7);
    return identity;
}

fn test_request() stream_provider.RequestData {
    return .{
        .model = "qwen2.5:1.5b",
        .instructions = &.{ .{ .role = .system, .content = "first" }, .{ .role = .system, .content = "second" } },
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tool_choice = .auto,
        .provider_options = .{},
        .max_output_tokens = 512,
    };
}

test "configured responses body has fx's fields, then the model's, with a declared level's over them" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var registry = try configured_provider.Registry.parse_json(alloc,
        \\{"local":{"protocol":"openai-responses","base_url":"http://127.0.0.1:1/v1","auth":{"type":"none"},
        \\"model_metadata":{"qwen2.5:1.5b":{"request":{"temperature":0.2,"top_p":0.9},
        \\"reasoning_efforts":{"high":{"reasoning":{"effort":"high"},"temperature":0.7}}}}}}
    );
    defer registry.deinit(alloc);
    const metadata = registry.get("local").?.metadata_for("qwen2.5:1.5b").?;
    var request = test_request();
    request.provider_options.reasoning = types.ReasoningEffort.literal("high");
    const body = try build_request(alloc, request, .{
        .provider = &provider,
        .request_fields = metadata.request.?,
        .effort_fields = metadata.effort("high").?.fields,
    });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expectEqualStrings("qwen2.5:1.5b", fields.get("model").?.string);
    try std.testing.expect(fields.get("stream").?.bool);
    try std.testing.expect(!fields.get("store").?.bool);
    try std.testing.expect(fields.get("instructions") == null);
    try std.testing.expectEqual(@as(i64, 512), fields.get("max_output_tokens").?.integer);
    try std.testing.expectEqualStrings("high", fields.get("reasoning").?.object.get("effort").?.string);
    try std.testing.expectEqual(@as(f64, 0.7), fields.get("temperature").?.float);
    try std.testing.expectEqual(@as(f64, 0.9), fields.get("top_p").?.float);
    try std.testing.expect(fields.get("tools") == null);
    const input = fields.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);

    // No level chosen: the level's fields stay out, the model's stay in.
    request.provider_options = .{};
    const plain = try build_request(alloc, request, .{ .provider = &provider, .request_fields = metadata.request.?, .effort_fields = metadata.effort("high").?.fields });
    defer alloc.free(plain);
    var plain_parsed = try std.json.parseFromSlice(std.json.Value, alloc, plain, .{});
    defer plain_parsed.deinit();
    try std.testing.expect(plain_parsed.value.object.get("reasoning") == null);
    try std.testing.expectEqual(@as(f64, 0.2), plain_parsed.value.object.get("temperature").?.float);
}

test "configured responses sends the joined instructions as the first input item, not as instructions" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    const body = try build_request(alloc, test_request(), .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expect(fields.get("instructions") == null);
    const input = fields.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), input.len);
    try std.testing.expectEqualStrings("system", input[0].object.get("role").?.string);
    const part = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("input_text", part.get("type").?.string);
    try std.testing.expectEqualStrings("first\n\nsecond", part.get("text").?.string);
    try std.testing.expectEqualStrings("user", input[1].object.get("role").?.string);
}

test "configured responses writes no system item when there are no instructions" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.instructions = &.{};
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const fields = parsed.value.object;
    try std.testing.expect(fields.get("instructions") == null);
    const input = fields.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("user", input[0].object.get("role").?.string);
}

test "configured responses sends instructions alone as one system input item" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.messages = &.{};
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("system", input[0].object.get("role").?.string);
    const part = input[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("first\n\nsecond", part.get("text").?.string);
}

test "configured responses sends no item for an empty assistant message after instructions" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.messages = &.{.{ .role = .assistant }};
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const input = parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), input.len);
    try std.testing.expectEqualStrings("system", input[0].object.get("role").?.string);
}

test "configured responses keeps the system item byte-identical from one turn to the next" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    const item = "\"input\":[{\"role\":\"system\",\"content\":[{\"type\":\"input_text\",\"text\":\"first\\n\\nsecond\"}]},";
    const first = try build_request(alloc, test_request(), .{ .provider = &provider });
    defer alloc.free(first);
    var later = test_request();
    later.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "first answer" },
        .{ .role = .user, .content = "second question" },
    };
    const second = try build_request(alloc, later, .{ .provider = &provider });
    defer alloc.free(second);
    try std.testing.expect(std.mem.find(u8, first, item) != null);
    try std.testing.expect(std.mem.find(u8, second, item) != null);
}

test "configured responses asks for encrypted reasoning only for a model that reasons" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    for ([_]bool{ false, true }) |reasons| {
        errdefer std.debug.print("failed case: reasons {}\n", .{reasons});
        const body = try build_request(alloc, test_request(), .{ .provider = &provider, .include_reasoning = reasons });
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const include = parsed.value.object.get("include");
        try std.testing.expectEqual(reasons, include != null);
        if (include) |list| try std.testing.expectEqualStrings("reasoning.encrypted_content", list.array.items[0].string);
    }
}

test "configured responses refuses what the connection cannot send" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var request = test_request();
    request.provider_options.reasoning = types.ReasoningEffort.literal("high");
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{ .provider = &provider }));
    request = test_request();
    request.provider_options = .{ .fast = true };
    try std.testing.expectError(error.UnsupportedProviderOption, build_request(alloc, request, .{ .provider = &provider }));
    request = test_request();
    request.max_output_tokens = 0;
    try std.testing.expectError(error.InvalidOutputLimit, build_request(alloc, request, .{ .provider = &provider }));
    request = test_request();
    request.response_format = .{ .name = "answer", .description = "", .schema = .null };
    try std.testing.expectError(error.UnsupportedResponseFormat, build_request(alloc, request, .{ .provider = &provider }));
    request = test_request();
    request.vision_mode = .optional;
    try std.testing.expectError(error.InvalidToolSelection, build_request(alloc, request, .{ .provider = &provider }));
}

test "configured responses sends a structured reply's schema" {
    const alloc = std.testing.allocator;
    const provider = test_provider();
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\"}", .{});
    defer schema.deinit();
    var request = test_request();
    request.response_format = .{ .name = "vision_result", .description = "", .schema = schema.value };
    const body = try build_request(alloc, request, .{ .provider = &provider });
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const format = parsed.value.object.get("text").?.object.get("format").?.object;
    try std.testing.expectEqualStrings("json_schema", format.get("type").?.string);
    try std.testing.expectEqualStrings("vision_result", format.get("name").?.string);
    try std.testing.expect(format.get("description") == null);
    try std.testing.expectEqualStrings("object", format.get("schema").?.object.get("type").?.string);
}

const RecordedEvents = struct {
    content: std.ArrayList(u8) = .empty,
    /// The name of each event, in order, such as `reasoning_started;content_delta;`.
    kinds: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn emit(raw: *anyopaque, event: stream_provider.Event) void {
        const self: *RecordedEvents = @ptrCast(@alignCast(raw));
        self.kinds.print(std.testing.allocator, "{s};", .{@tagName(event)}) catch {
            self.failed = true;
        };
        switch (event) {
            .content_delta => |text| self.content.appendSlice(std.testing.allocator, text) catch {
                self.failed = true;
            },
            else => {},
        }
    }

    fn deinit(self: *RecordedEvents) void {
        self.content.deinit(std.testing.allocator);
        self.kinds.deinit(std.testing.allocator);
    }
};

fn test_consume(alloc: Allocator, bytes: []const u8, recorded: *RecordedEvents) !stream_provider.Result {
    return test_consume_in(alloc, bytes, recorded, &.{});
}

fn test_consume_in(alloc: Allocator, bytes: []const u8, recorded: *RecordedEvents, messages: []const types.ChatMessage) !stream_provider.Result {
    var reader = std.Io.Reader.fixed(bytes);
    var cancel = std.atomic.Value(bool).init(false);
    var delivery = stream_provider.DeliveryCertainty.init();
    var evidence: stream_provider.AttemptEvidence = .{};
    return consume(alloc, &reader, .{
        .credential = .{ .direct = .{ .source = .configured } },
        .model = "qwen2.5:0.5b",
        .retry_count = 0,
        .messages = messages,
        .tool_choice = .auto,
        .provider_options = .{},
        .trace_ctx = .{},
        .content_capture_limit = null,
        .delivery = &delivery,
        .attempt_evidence = &evidence,
        .events = .{ .context = recorded, .emit_fn = RecordedEvents.emit },
        .cancel_flag = &cancel,
    }, null, &.{});
}

test "configured responses reads a real server's text reply with its cached and reasoning counts" {
    const alloc = std.testing.allocator;
    // Abridged from tests/e2e/fixtures/custom-endpoint-captures/responses-text.sse:
    // the events and the usage block as Ollama sent them.
    const captured =
        "event: response.created\ndata: {\"response\":{\"id\":\"resp_1\",\"model\":\"qwen2.5:0.5b\",\"object\":\"response\",\"output\":[],\"status\":\"in_progress\"},\"sequence_number\":0,\"type\":\"response.created\"}\n\n" ++
        "event: response.output_item.added\ndata: {\"item\":{\"content\":[],\"id\":\"msg_1\",\"role\":\"assistant\",\"status\":\"in_progress\",\"type\":\"message\"},\"output_index\":0,\"sequence_number\":1,\"type\":\"response.output_item.added\"}\n\n" ++
        "event: response.output_text.delta\ndata: {\"content_index\":0,\"delta\":\"Hello\",\"item_id\":\"msg_1\",\"output_index\":0,\"sequence_number\":2,\"type\":\"response.output_text.delta\"}\n\n" ++
        "event: response.output_text.done\ndata: {\"content_index\":0,\"item_id\":\"msg_1\",\"output_index\":0,\"sequence_number\":3,\"text\":\"Hello\",\"type\":\"response.output_text.done\"}\n\n" ++
        "event: response.output_item.done\ndata: {\"item\":{\"content\":[{\"annotations\":[],\"text\":\"Hello\",\"type\":\"output_text\"}],\"id\":\"msg_1\",\"role\":\"assistant\",\"status\":\"completed\",\"type\":\"message\"},\"output_index\":0,\"sequence_number\":4,\"type\":\"response.output_item.done\"}\n\n" ++
        "event: response.completed\ndata: {\"response\":{\"id\":\"resp_1\",\"model\":\"qwen2.5:0.5b\",\"object\":\"response\",\"output\":[{\"content\":[{\"annotations\":[],\"text\":\"Hello\",\"type\":\"output_text\"}],\"id\":\"msg_1\",\"role\":\"assistant\",\"status\":\"completed\",\"type\":\"message\"}],\"status\":\"completed\",\"usage\":{\"input_tokens\":30,\"input_tokens_details\":{\"cached_tokens\":12},\"output_tokens\":2,\"output_tokens_details\":{\"reasoning_tokens\":1},\"total_tokens\":32}},\"sequence_number\":5,\"type\":\"response.completed\"}\n\n";
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    var result = try test_consume(alloc, captured, &recorded);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("Hello", completion.content.?);
    try std.testing.expectEqualStrings("Hello", recorded.content.items);
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqual(@as(?u64, 30), completion.usage.input_tokens);
    try std.testing.expectEqual(@as(?u64, 2), completion.usage.output_tokens);
    try std.testing.expectEqual(@as(?u64, 12), completion.usage.cache_read_tokens);
    try std.testing.expectEqual(@as(?u64, 1), completion.usage.reasoning_tokens);
}

fn test_function_call(comptime index: []const u8, comptime call_id_field: []const u8) []const u8 {
    const item = "{\"type\":\"function_call\"" ++ call_id_field ++ ",\"name\":\"read_file\",\"arguments\":\"{}\"}";
    return "data: {\"type\":\"response.output_item.added\",\"output_index\":" ++ index ++ ",\"item\":" ++ item ++ "}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":" ++ index ++ ",\"item\":" ++ item ++ "}\n\n";
}

const test_completed = "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[]}}\n\n";

fn test_call_ids(alloc: Allocator, completion: types.ModelCompletion) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (completion.tool_calls) |call| try out.print(alloc, "{s};", .{call.id});
    return out.toOwnedSlice(alloc);
}

test "configured responses reasoning start: an encrypted reasoning item with no summary says so before the answer" {
    const alloc = std.testing.allocator;
    const wire =
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[]}}\n\n" ++
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"id\":\"rs_1\",\"type\":\"reasoning\",\"summary\":[],\"encrypted_content\":\"opaque\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"message\"}}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hello\"}\n\n" ++
        test_completed;
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    var result = try test_consume(alloc, wire, &recorded);
    defer result.deinit(alloc);
    try std.testing.expect(!recorded.failed);
    try std.testing.expectEqualStrings("reasoning_started;content_delta;", recorded.kinds.items);
    try std.testing.expectEqualStrings("hello", recorded.content.items);
}

test "configured responses gives a call the id an earlier step used an fx id" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{\"path\":\"old\"}" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .tool_name = "read_file", .content = "read" },
    };
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    var result = try test_consume_in(alloc, comptime test_function_call("0", ",\"call_id\":\"dup\"") ++ test_completed, &recorded, &messages);
    defer result.deinit(alloc);
    const ids = try test_call_ids(alloc, result.completed.completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("fx_call_1;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
}

test "configured responses keeps the id of a call sent again with an earlier call's id, tool, and arguments" {
    const alloc = std.testing.allocator;
    const earlier = [_]types.ToolCall{.{ .id = "dup", .name = "read_file", .arguments_json = "{ }" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .tool_calls = &earlier },
        .{ .role = .tool, .tool_call_id = "dup", .tool_name = "read_file", .content = "read" },
    };
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    const wire = comptime test_function_call("0", ",\"call_id\":\"dup\"") ++ test_function_call("1", ",\"call_id\":\"dup\"") ++ test_completed;
    var result = try test_consume_in(alloc, wire, &recorded, &messages);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    const ids = try test_call_ids(alloc, completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("dup;fx_call_2;", ids);
    try std.testing.expectEqualStrings("fx_call_1", completion.tool_calls[0].provisional_id.?);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(completion));
}

test "configured responses gives repeated, missing, and empty call ids fx ids" {
    const alloc = std.testing.allocator;
    const wire = comptime test_function_call("0", ",\"call_id\":\"same\"") ++
        test_function_call("1", ",\"call_id\":\"same\"") ++
        test_function_call("2", "") ++
        test_function_call("3", ",\"call_id\":\"\"") ++
        test_completed;
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    var result = try test_consume_in(alloc, wire, &recorded, &.{});
    defer result.deinit(alloc);
    const ids = try test_call_ids(alloc, result.completed.completion);
    defer alloc.free(ids);
    try std.testing.expectEqualStrings("same;fx_call_1;fx_call_2;fx_call_3;", ids);
    try std.testing.expectEqual(types.AuthoritativeToolAdmission.admitted, types.authoritativeToolAdmission(result.completed.completion));
}

test "configured responses fails a reply that never finishes" {
    const alloc = std.testing.allocator;
    const cut = "event: response.created\ndata: {\"response\":{\"id\":\"resp_1\",\"status\":\"in_progress\",\"output\":[]},\"type\":\"response.created\"}\n\n";
    var recorded: RecordedEvents = .{};
    defer recorded.deinit();
    try std.testing.expectError(error.ResponsesStreamIncomplete, test_consume(alloc, cut, &recorded));
    try std.testing.expectError(error.MalformedResponsesEvent, test_consume(alloc, "data: {not json\n\n", &recorded));
}

test "configured responses wipes the parse of a failure that quotes the key, read in small pieces" {
    const testing_allocator = @import("../core/shared/testing_allocator.zig");
    const secret = @import("../core/auth/secret.zig");
    for (responses_protocol.test_quoting_failures) |event| for ([_]usize{ 1, 7, 64 }) |size| {
        errdefer std.debug.print("failed case: {s}, read size: {d}\n", .{ event, size });
        const wire = try std.testing.allocator.print("data: {s}\n\n", .{event});
        defer std.testing.allocator.free(wire);
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        var recorded: RecordedEvents = .{};
        var cancel = std.atomic.Value(bool).init(false);
        var delivery = stream_provider.DeliveryCertainty.init();
        var evidence: stream_provider.AttemptEvidence = .{};
        var result = try consume(scan.allocator(), &source.interface, .{
            .credential = .{ .direct = .{ .source = .configured } },
            .model = "qwen2.5:0.5b",
            .retry_count = 0,
            .messages = &.{},
            .tool_choice = .auto,
            .provider_options = .{},
            .trace_ctx = .{},
            .content_capture_limit = null,
            .delivery = &delivery,
            .attempt_evidence = &evidence,
            .events = .{ .context = &recorded, .emit_fn = RecordedEvents.emit },
            .cancel_flag = &cancel,
        }, null, &.{});
        const completion = &result.completed.completion;
        try std.testing.expectEqual(types.ProviderFinishReason.provider_error, completion.finish_reason.?);
        try std.testing.expect(std.mem.find(u8, completion.provider_failure_detail.?, "SECRET_MARK") != null);
        // The detail leaves wiped, as a caller that masks it would give it back.
        secret.zeroAndFree(scan.allocator(), @constCast(completion.provider_failure_detail.?));
        completion.provider_failure_detail = null;
        result.deinit(scan.allocator());
        try scan.expectWiped();
    };
}

test "configured responses marks content progress only on substantive deltas" {
    const Counter = struct {
        content: usize = 0,
        keepalive: usize = 0,

        fn mark(ctx: *anyopaque, kind: sse.Progress.Kind) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (kind) {
                .content => self.content += 1,
                .keepalive => self.keepalive += 1,
            }
        }
        fn progress(self: *@This()) sse.Progress {
            return .{ .context = self, .mark_fn = mark };
        }
    };
    const Runner = struct {
        fn run(alloc: Allocator, wire: []const u8) !Counter {
            var source = std.Io.Reader.fixed(wire);
            var recorded: RecordedEvents = .{};
            defer recorded.deinit();
            var cancel = std.atomic.Value(bool).init(false);
            var delivery = stream_provider.DeliveryCertainty.init();
            var evidence: stream_provider.AttemptEvidence = .{};
            var counter: Counter = .{};
            const res = consume(alloc, &source, .{
                .credential = .{ .direct = .{ .source = .configured } },
                .model = "qwen2.5:0.5b",
                .retry_count = 0,
                .messages = &.{},
                .tool_choice = .auto,
                .provider_options = .{},
                .trace_ctx = .{},
                .content_capture_limit = null,
                .delivery = &delivery,
                .attempt_evidence = &evidence,
                .events = .{ .context = &recorded, .emit_fn = RecordedEvents.emit },
                .cancel_flag = &cancel,
            }, counter.progress(), &.{});
            if (res) |ok| {
                var owned = ok;
                owned.deinit(alloc);
            } else |err| try std.testing.expectEqual(error.ResponsesStreamIncomplete, err);
            return counter;
        }
    };
    const alloc = std.testing.allocator;

    // Non-content frames only emit keepalive.
    const no_content =
        "data: {}\n\n" ++
        "data: []\n\n" ++
        "data: null\n\n" ++
        "data: {\"type\":\"response.created\"}\n\n" ++
        "data: {\"type\":\"response.in_progress\"}\n\n" ++
        "data: {\"type\":\"unknown.ping\"}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\"}}\n\n" ++
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\"}}\n\n" ++
        "data: {\"type\":\"response.reasoning_summary_part.done\",\"output_index\":0}\n\n" ++
        "data: {\"type\":\"response.reasoning_text.delta\",\"output_index\":0,\"delta\":\"\"}\n\n" ++
        "data: {\"type\":\"response.output_text.delta\",\"output_index\":1,\"content_index\":0,\"delta\":\"\"}\n\n" ++
        "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":2,\"item_id\":\"fc_0\",\"delta\":\"\"}\n\n";
    const empty_cnt = try Runner.run(alloc, no_content);
    try std.testing.expectEqual(@as(usize, 0), empty_cnt.content);
    try std.testing.expect(empty_cnt.keepalive > 0);

    // Substantive frames emit content; empty deltas and duplicate reasoning done do not increment.
    const text_cnt = try Runner.run(alloc, "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"content_index\":0,\"delta\":\"hi\"}\n\n");
    try std.testing.expectEqual(@as(usize, 1), text_cnt.content);

    const reasoning_cnt = try Runner.run(alloc, "data: {\"type\":\"response.reasoning_text.delta\",\"output_index\":0,\"delta\":\"think\"}\n\n");
    try std.testing.expectEqual(@as(usize, 1), reasoning_cnt.content);

    const tool_cnt = try Runner.run(
        alloc,
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"c1\",\"name\":\"read_file\",\"arguments\":\"\"}}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"item_id\":\"fc_1\",\"delta\":\"\"}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"item_id\":\"fc_1\",\"delta\":\"{\\\"path\\\":\"}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"item_id\":\"fc_1\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n" ++
            "data: {\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"item_id\":\"fc_1\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"}\n\n",
    );
    try std.testing.expectEqual(@as(usize, 3), tool_cnt.content);

    const encrypted_cnt = try Runner.run(
        alloc,
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"sealed\"}}\n\n" ++
            "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"sealed\"}}\n\n",
    );
    try std.testing.expectEqual(@as(usize, 1), encrypted_cnt.content);
}
