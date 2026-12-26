//! Google Gemini Interactions API codec: builds stateless request bodies for
//! `/v1beta/interactions:createPerUserQuota` and reduces server-sent events.
//! The transport owns the connection, headers, deadlines, and credentials;
//! nothing here does I/O beyond the reader it is handed.
const std = @import("std");
const collections = @import("../core/shared/collections.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const types = @import("../core/shared/types.zig");
const error_codes = @import("error_codes.zig");
const gemini_errors = @import("gemini_errors.zig");
const model_tool_schema = @import("../core/tooling/model_tool_schema.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const sse = @import("sse.zig");
const function_tools = @import("function_tools.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const configured_provider = @import("../core/config/configured_provider.zig");
const model_provider = @import("../core/config/model_provider.zig");
const io_mod = @import("../core/shared/io.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const secret = @import("../core/auth/secret.zig");

const Allocator = std.mem.Allocator;

pub const ThinkingLevel = enum { minimal, low, medium, high, xhigh };

pub const Options = struct {
    provider: model_provider.ProviderId,
    thinking_level: ?ThinkingLevel = null,
};

pub const Error = error{
    OutOfMemory,
    InvalidProviderPrompt,
    InvalidModel,
    UnsupportedProviderOption,
    UnsupportedVision,
    UnsupportedResponseFormat,
    UnsupportedReplay,
    InvalidProviderState,
    ReplayTooLarge,
    UnsupportedToolProvenance,
    InvalidOutputLimit,
    InvalidToolSelection,
    InvalidToolSchema,
    InvalidToolCallId,
    InvalidToolName,
    InvalidToolArguments,
    InvalidToolHistory,
    ImageUnavailable,
    RequiredToolMissing,
    UnexpectedToolCall,
    /// Valid JSON that is not an event this protocol sends.
    InvalidEvent,
    /// Event data that is not JSON at all, as if damaged on the way.
    MalformedInteractionsEvent,
    ConflictingIdentity,
    InvalidFinishReason,
    InconsistentFinishReason,
    IncompleteStream,
    StreamClosed,
    EventTooLarge,
    StreamTooLarge,
    TooManyEvents,
    TooManySteps,
    TooManyTools,
    IdentityTooLarge,
    ArgumentsTooLarge,
    ContentTooLarge,
    JsonTooDeep,
    Cancelled,
    ReadFailed,
};

const max_history_arguments_bytes: usize = 1024 * 1024;
const max_error_detail_bytes: usize = 64 * 1024;

fn validate_request(request: stream_provider.RequestData, has_thinking_level: bool) Error!void {
    try request.validatePrompt();
    configured_provider.validate_model_id(request.model) catch return error.InvalidModel;
    const options = request.provider_options;
    if (options.reasoning != null and !has_thinking_level) return error.UnsupportedProviderOption;
    if (options.fast or options.ultrafast or options.prompt_caching or options.explicit_prefix_caching or options.cache_markers != .none) return error.UnsupportedProviderOption;
    if (options.provider_order.len != 0) return error.UnsupportedProviderOption;
    if (request.response_format) |format| if (format.schema != .object) return error.UnsupportedResponseFormat;
    if (request.verified_images) |images| if (images.len != 0) {
        if (request.response_format == null or function_tools.last_user_index(request.messages) == null) return error.UnsupportedVision;
    };
    if (request.max_output_tokens == 0) return error.InvalidOutputLimit;
    for (request.messages) |message| {
        if (message.images.len != 0 and message.role != .user) return error.InvalidProviderPrompt;
        if (message.provider_replay != null and message.role != .assistant) return error.InvalidProviderState;
        if (message.role != .assistant and message.tool_calls.len != 0) return error.InvalidToolHistory;
        if (message.role != .tool and message.tool_call_id != null) return error.InvalidToolHistory;
        if (message.role != .assistant and message.content == null) return error.InvalidProviderPrompt;
        if (message.role == .assistant and message.content == null and message.tool_calls.len == 0 and message.provider_replay == null) return error.InvalidProviderPrompt;
    }
}

fn check_json_depth(text: []const u8) Error!void {
    if (json_depth.exceeds(text)) return error.JsonTooDeep;
}

fn validate_arguments(alloc: Allocator, text: []const u8) Error!void {
    try check_json_depth(text);
    if (try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, text) != .valid) return error.InvalidToolArguments;
}

fn validate_history(alloc: Allocator, messages: []const types.ChatMessage) Error!void {
    var pending: collections.StringArrayMap([]const u8) = .empty;
    defer pending.deinit(alloc);
    for (messages) |message| {
        if (message.role == .tool) {
            const id = message.tool_call_id orelse return error.InvalidToolCallId;
            const name = pending.get(id) orelse return error.InvalidToolHistory;
            if (message.tool_name) |tool_name| if (!std.mem.eql(u8, tool_name, name)) return error.InvalidToolHistory;
            _ = pending.remove(id);
            continue;
        }
        if (pending.count() != 0) return error.InvalidToolHistory;
        if (message.tool_calls.len > function_tools.max_selected_tools) return error.TooManyTools;
        for (message.tool_calls) |call| {
            if (call.provenance == .fx_local and call.provider_result != null) return error.UnsupportedToolProvenance;
            if (call.id.len == 0 or call.final_identity != .valid) return error.InvalidToolCallId;
            try function_tools.validate_name(call.name);
            if (call.arguments_json.len > max_history_arguments_bytes) return error.ArgumentsTooLarge;
            if (call.provenance == .provider_executed) {
                try check_json_depth(call.arguments_json);
                if (try types.ToolArgumentIntegrity.classifySerialized(alloc, call.arguments_json) != .valid) return error.InvalidToolArguments;
            } else {
                try validate_arguments(alloc, call.arguments_json);
            }
            const entry = try pending.getOrPut(alloc, call.id);
            if (entry.found_existing) return error.InvalidToolHistory;
            entry.value_ptr.* = call.name;
        }
    }
    if (pending.count() != 0) return error.InvalidToolHistory;
}

/// Parses one assistant message's replay: the JSON array of `thought` steps
/// `Reducer.provider_state` wrote, in the reply's order.
fn parse_replay(alloc: Allocator, raw: []const u8) Error!std.json.Parsed(std.json.Value) {
    if (raw.len > types.ProviderReplay.max_bytes) return error.ReplayTooLarge;
    try check_json_depth(raw);
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, raw, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidProviderState,
    };
    errdefer parsed.deinit();
    if (parsed.value != .array or parsed.value.array.items.len == 0) return error.InvalidProviderState;
    for (parsed.value.array.items) |step| try validate_replay_step(step);
    return parsed;
}

fn validate_replay_step(step: std.json.Value) Error!void {
    if (step != .object) return error.InvalidProviderState;
    const fields = step.object;
    const kind = fields.get("type") orelse return error.InvalidProviderState;
    if (kind != .string or !std.mem.eql(u8, kind.string, "thought")) return error.InvalidProviderState;
    const signature = fields.get("signature") orelse return error.InvalidProviderState;
    if (signature != .string) return error.InvalidProviderState;
    var expected_keys: usize = 2;
    if (fields.get("summary")) |summary| {
        expected_keys += 1;
        if (summary != .array) return error.InvalidProviderState;
        for (summary.array.items) |item| {
            if (item != .object) return error.InvalidProviderState;
            const item_fields = item.object;
            if (item_fields.keys().len != 2) return error.InvalidProviderState;
            const item_type = item_fields.get("type") orelse return error.InvalidProviderState;
            const item_text = item_fields.get("text") orelse return error.InvalidProviderState;
            if (item_type != .string or !std.mem.eql(u8, item_type.string, "text")) return error.InvalidProviderState;
            if (item_text != .string) return error.InvalidProviderState;
        }
    }
    if (fields.keys().len != expected_keys) return error.InvalidProviderState;
}

/// Borrows `replay` unchanged after validating it. Never drops a valid replay
/// on a text or local-tool step, because Google rejects the next turn with HTTP
/// 400 "Invalid thought signature" if any kept assistant turn loses its thought
/// steps. Drops it on the synthetic provider-executed-only call step when text
/// is projected separately so thought steps are not sent twice.
pub fn project_replay(alloc: Allocator, replay: ?types.ProviderReplay, calls: []const types.ToolCall, keep_text: bool, _: bool) Error!?types.ProviderReplay {
    const value = replay orelse return null;
    var parsed = try parse_replay(alloc, value.parts_json);
    parsed.deinit();
    if (!keep_text and calls.len > 0 and types.allToolCallsProviderExecuted(calls)) return null;
    return value;
}

fn google_search_requested(tools: stream_provider.ToolSelection, choice: types.ToolChoice, vision_mode: stream_provider.VisionMode) bool {
    if (choice == .none or vision_mode == .required) return false;
    for (tools.advertised_names) |name| {
        if (tools.advertisedFunction(name) != null) continue;
        const registered = tools.registry.lookup(name) orelse continue;
        if (registered.provider_executed and registered.executor_kind == .web_search) return true;
    }
    return false;
}

/// Caller owns the returned request body. Model IDs are opaque.
pub fn build_request(alloc: Allocator, input: stream_provider.RequestData, options: Options) Error![]u8 {
    try validate_request(input, options.thinking_level != null);
    const projected = try types.projectProviderReplay(alloc, input.messages, .{ .provider = options.provider, .model = input.model });
    defer if (projected) |messages| alloc.free(messages);
    var request = input;
    request.messages = projected orelse input.messages;
    try validate_history(alloc, request.messages);
    const google_search = google_search_requested(request.tools, request.tool_choice, request.vision_mode);
    const function_choice: types.ToolChoice = if (google_search and request.tool_choice == .required) .auto else request.tool_choice;
    var functions = try function_tools.select_functions(alloc, request.tools, function_choice, request.vision_mode);
    defer functions.deinit(alloc);
    if (request.tool_choice == .required and functions.items.len == 0 and !google_search) return error.RequiredToolMissing;
    var projection = tool_call_ids.Projection.init(alloc, request.messages) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidToolCallId,
    };
    defer projection.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    write_request(&out.writer, alloc, request, options, functions.items, google_search, &projection) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        error.InvalidProviderState, error.ReplayTooLarge, error.JsonTooDeep, error.ImageUnavailable, error.InvalidProviderPrompt, error.InvalidToolHistory => |failure| return failure,
        else => return error.InvalidToolSchema,
    };
    return out.toOwnedSlice();
}

fn write_request(
    writer: *std.Io.Writer,
    alloc: Allocator,
    request: stream_provider.RequestData,
    options: Options,
    functions: []const function_tools.Function,
    google_search: bool,
    projection: *const tool_call_ids.Projection,
) !void {
    try write_json_string(writer, "{\"model\":", request.model);
    try writer.writeAll(",\"store\":false,\"stream\":true");
    try write_system(writer, alloc, request.instructions);
    try write_input(writer, alloc, request, projection);
    const has_tools = functions.len != 0 or google_search;
    if (has_tools) {
        try writer.writeAll(",\"tools\":[");
        var first_tool = true;
        for (functions) |function| {
            try write_comma(writer, &first_tool);
            try write_json_string(writer, "{\"type\":\"function\",\"name\":", function.name);
            try writer.writeAll(",\"description\":");
            try model_tool_schema.writeCappedDescriptionJsonString(alloc, writer, function.description);
            try writer.writeAll(",\"parameters\":");
            switch (function.schema) {
                .builtin => |schema| try model_tool_schema.writeObjectSchema(alloc, writer, schema),
                .dynamic => |schema| try text_utils.writeJsonCompact(schema, writer),
            }
            try writer.writeByte('}');
        }
        if (google_search) {
            try write_comma(writer, &first_tool);
            try writer.writeAll("{\"type\":\"google_search\"}");
        }
        try writer.writeByte(']');
    }
    if (request.response_format) |format| {
        try writer.writeAll(",\"response_format\":{\"type\":\"text\",\"mime_type\":\"application/json\",\"schema\":");
        try text_utils.writeJsonCompact(format.schema, writer);
        try writer.writeByte('}');
    }
    try write_generation_config(writer, request, options, has_tools);
    try writer.writeByte('}');
}

fn write_generation_config(
    writer: *std.Io.Writer,
    request: stream_provider.RequestData,
    options: Options,
    has_tools: bool,
) !void {
    try writer.writeAll(",\"generation_config\":{");
    if (options.thinking_level) |level| {
        try write_json_string(writer, "\"thinking_level\":", @tagName(level));
        try writer.writeByte(',');
    }
    try writer.writeAll("\"thinking_summaries\":\"auto\"");
    if (has_tools) {
        const choice: types.ToolChoice = if (request.vision_mode == .required) .required else request.tool_choice;
        try writer.writeAll(",\"tool_choice\":");
        try writer.writeAll(switch (choice) {
            .auto => "\"auto\"",
            .required => "\"any\"",
            .none => "\"none\"",
        });
    }
    if (request.max_output_tokens) |limit| try writer.print(",\"max_output_tokens\":{d}", .{limit});
    try writer.writeByte('}');
}

fn write_system(writer: *std.Io.Writer, alloc: Allocator, instructions: []const types.ChatMessage) !void {
    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(alloc);
    for (instructions) |instruction| {
        const text = instruction.content orelse continue;
        if (text.len == 0) continue;
        if (joined.items.len != 0) try joined.appendSlice(alloc, "\n\n");
        try joined.appendSlice(alloc, text);
    }
    if (joined.items.len == 0) return;
    try write_json_string(writer, ",\"system_instruction\":", joined.items);
}

fn write_input(writer: *std.Io.Writer, alloc: Allocator, request: stream_provider.RequestData, projection: *const tool_call_ids.Projection) !void {
    try writer.writeAll(",\"input\":[");
    var first = true;
    const verified = request.verified_images orelse &.{};
    const verified_at = if (verified.len != 0) function_tools.last_user_index(request.messages) else null;
    for (request.messages, 0..) |message, index| switch (message.role) {
        .user => try write_user(writer, alloc, &first, message, if (verified_at == index) verified else &.{}),
        .assistant => try write_assistant(writer, alloc, &first, message, projection),
        .tool => try write_tool_result(writer, &first, request.messages, index, projection),
        .system => return error.InvalidProviderPrompt,
    };
    try writer.writeByte(']');
}

fn write_user(
    writer: *std.Io.Writer,
    alloc: Allocator,
    first: *bool,
    message: types.ChatMessage,
    verified: []const image_attachments.VerifiedSnapshot,
) !void {
    const text = message.content orelse "";
    const has_images = message.images.len != 0 or verified.len != 0;
    try write_comma(writer, first);
    try writer.writeAll("{\"type\":\"user_input\",\"content\":[");
    var first_part = true;
    if (text.len != 0 or !has_images) {
        try write_comma(writer, &first_part);
        try write_text_block(writer, text);
    }
    for (message.images) |image| {
        var snapshot = image_attachments.loadVerifiedSnapshot(alloc, image, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ImageUnavailable,
        };
        defer snapshot.deinit(alloc);
        try write_comma(writer, &first_part);
        try write_image_block(writer, snapshot.media_type, snapshot.bytes);
    }
    for (verified) |snapshot| {
        try write_comma(writer, &first_part);
        try write_image_block(writer, snapshot.media_type, snapshot.bytes);
    }
    try writer.writeAll("]}");
}

/// Gemini 3 and newer refuse a function call in history with no signed
/// thought step before it (HTTP 400 "Function call is missing a
/// thought_signature"). Calls Gemini did not make, such as another model's
/// calls shown to the safety reviewer, have no signature, so they carry the
/// placeholder Google documents for that case
/// (aistudio.google.com/docs/thought-signatures, FAQ 1).
const unsigned_calls_thought_step = "{\"type\":\"thought\",\"signature\":\"skip_thought_signature_validator\"}";

fn write_assistant(
    writer: *std.Io.Writer,
    alloc: Allocator,
    first: *bool,
    message: types.ChatMessage,
    projection: *const tool_call_ids.Projection,
) !void {
    if (message.provider_replay) |replay| {
        var parsed = try parse_replay(alloc, replay.parts_json);
        defer parsed.deinit();
        for (parsed.value.array.items) |step| {
            try write_comma(writer, first);
            try text_utils.writeJsonCompact(step, writer);
        }
    }
    if (non_empty(message.content)) |text| {
        try write_comma(writer, first);
        try writer.writeAll("{\"type\":\"model_output\",\"content\":[");
        try write_text_block(writer, text);
        try writer.writeAll("]}");
    }
    var has_local_calls = false;
    for (message.tool_calls) |call| {
        if (call.provenance == .fx_local) {
            has_local_calls = true;
            break;
        }
    }
    if (message.provider_replay == null and has_local_calls) {
        try write_comma(writer, first);
        try writer.writeAll(unsigned_calls_thought_step);
    }
    for (message.tool_calls) |call| {
        if (call.provenance != .fx_local) continue;
        try write_comma(writer, first);
        try write_json_string(writer, "{\"type\":\"function_call\",\"id\":", projection.resolve(call.id));
        try write_json_string(writer, ",\"name\":", call.name);
        // validate_history proved the arguments are one JSON object.
        try writer.writeAll(",\"arguments\":");
        try writer.writeAll(call.arguments_json);
        try writer.writeByte('}');
    }
}

fn write_tool_result(
    writer: *std.Io.Writer,
    first: *bool,
    messages: []const types.ChatMessage,
    message_index: usize,
    projection: *const tool_call_ids.Projection,
) !void {
    const message = messages[message_index];
    const call_id = message.tool_call_id.?;
    const matched = resolve_tool_call(messages, message_index, call_id) orelse return error.InvalidToolHistory;
    if (matched.provenance != .fx_local) return;
    const name = message.tool_name orelse matched.name;
    const is_error = message.tool_result_status == .failure;
    try write_comma(writer, first);
    try write_json_string(writer, "{\"type\":\"function_result\",\"call_id\":", projection.resolve(call_id));
    try write_json_string(writer, ",\"name\":", name);
    try write_json_string(writer, ",\"result\":{\"content\":", message.content.?);
    try writer.writeAll("},\"is_error\":");
    try writer.writeAll(if (is_error) "true" else "false");
    try writer.writeByte('}');
}

fn resolve_tool_call(messages: []const types.ChatMessage, tool_index: usize, call_id: []const u8) ?types.ToolCall {
    var index = tool_index;
    while (index > 0) {
        index -= 1;
        const message = messages[index];
        if (message.role == .tool) continue;
        if (message.role == .assistant) {
            for (message.tool_calls) |call| {
                if (std.mem.eql(u8, call.id, call_id)) return call;
            }
        }
        break;
    }
    return null;
}

fn write_comma(writer: *std.Io.Writer, first: *bool) !void {
    if (!first.*) try writer.writeByte(',');
    first.* = false;
}

fn write_json_string(writer: *std.Io.Writer, prefix: []const u8, value: []const u8) !void {
    try writer.writeAll(prefix);
    try text_utils.writeJsonCompact(value, writer);
}

fn write_text_block(writer: *std.Io.Writer, text: []const u8) !void {
    try write_json_string(writer, "{\"type\":\"text\",\"text\":", text);
    try writer.writeByte('}');
}

fn write_image_block(writer: *std.Io.Writer, media_type: []const u8, bytes: []const u8) !void {
    try write_json_string(writer, "{\"type\":\"image\",\"mime_type\":", media_type);
    try writer.writeAll(",\"data\":\"");
    var offset: usize = 0;
    while (offset < bytes.len) {
        const end = @min(offset + 3 * 1024, bytes.len);
        try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, bytes[offset..end]);
        offset = end;
    }
    try writer.writeAll("\"}");
}

fn non_empty(text: ?[]const u8) ?[]const u8 {
    const value = text orelse return null;
    return if (value.len == 0) null else value;
}

pub const Limits = struct {
    /// One event's data, and all wire between two dispatched events.
    event_bytes: usize = 1024 * 1024,
    total_wire_bytes: usize = 32 * 1024 * 1024,
    events: usize = 100_000,
    /// Steps of every type, known or not.
    steps: usize = 1024,
    tool_calls: usize = 128,
    identity_bytes: usize = 256,
    arguments_bytes: usize = 1024 * 1024,
    /// The reply's text.
    content_bytes: usize = 8 * 1024 * 1024,
    /// Thought summaries and signatures kept for replay.
    reasoning_bytes: usize = types.ProviderReplay.max_bytes,
};

const google_search_failure_result =
    "{\"error\":{\"type\":\"tool_execution_failed\",\"tool_name\":\"google_search\",\"message\":\"Google Search failed\"}}";

/// What one event adds for presentation. Slices borrow reducer storage until
/// the next accept, finish, or deinit.
const Deltas = struct {
    content: ?[]const u8 = null,
    reasoning_started: bool = false,
    reasoning: ?[]const u8 = null,
    tool_started: ?struct {
        id: []const u8,
        name: []const u8,
        arguments_json: ?[]const u8 = null,
        early_request: bool = false,
    } = null,
    tool_input: ?[]const u8 = null,
    tool_input_progress: ?struct {
        id: []const u8,
        arguments: []const u8,
    } = null,
    provider_tool_result: ?types.ToolCall = null,
};

const Step = struct {
    kind: enum { model_output, thought, function_call, google_search_call, google_search_result, ignored },
    /// The entry in `tools` or `thoughts` this step fills.
    slot: usize = 0,
    open: bool = true,
};

const Tool = struct {
    /// The id the call keeps in fx (`tool_call_ids.ReplyIds`).
    id: ?[]u8 = null,
    /// The id the server sent, when it sent one fx could read.
    source_id: ?[]u8 = null,
    name: ?[]u8 = null,
    arguments: std.ArrayList(u8) = .empty,
    /// The step's starting `arguments` as JSON, when it was not empty.
    start_input: ?[]u8 = null,
    argument_integrity: types.ToolArgumentIntegrity = .malformed_json,
    provenance: types.ToolExecutionProvenance = .fx_local,
    provider_result: ?[]u8 = null,
    is_error: bool = false,
    has_result_step: bool = false,
    start_emitted: bool = false,

    fn deinit(self: *Tool, alloc: Allocator) void {
        if (self.id) |id| alloc.free(id);
        if (self.source_id) |id| alloc.free(id);
        if (self.name) |name| alloc.free(name);
        self.arguments.deinit(alloc);
        if (self.start_input) |input| alloc.free(input);
        if (self.provider_result) |result| alloc.free(result);
    }

    fn current_arguments(self: *const Tool) []const u8 {
        if (self.arguments.items.len != 0) return self.arguments.items;
        if (self.start_input) |input| return input;
        return "{}";
    }

    /// Caller owns the result: the streamed input, else the input the step
    /// started with, else `{}`.
    fn take_arguments(self: *Tool, alloc: Allocator) Allocator.Error![]u8 {
        if (self.arguments.items.len != 0) return self.arguments.toOwnedSlice(alloc);
        if (self.start_input) |input| {
            self.start_input = null;
            return input;
        }
        return alloc.dupe(u8, "{}");
    }
};

const Thought = struct {
    summary: std.ArrayList(u8) = .empty,
    signature: std.ArrayList(u8) = .empty,
};

const Stop = struct {
    reason: types.ProviderFinishReason,
    raw: types.ProviderFinishRaw,
};

const Failure = struct {
    kind: stream_provider.FailureKind,
    /// Owned: the error event or failed interaction payload as sent. It can
    /// quote the key, and only the caller masks it, so a drop wipes it.
    detail: []u8,
    image_refusal: stream_provider.ImageRefusal,
};

const Counts = struct {
    input: ?u64 = null,
    output: ?u64 = null,
    cache_read: ?u64 = null,
    reasoning: ?u64 = null,
};

/// Single-owner, request-local state machine. No I/O, callbacks, tool
/// execution, or hidden cancellation reads. Any accept or finish failure
/// poisons the reducer; deinit remains mandatory. A successful finish transfers
/// independent owned results.
const Reducer = struct {
    alloc: Allocator,
    limits: Limits,
    choice: types.ToolChoice,
    google_search_allowed: bool,
    call_ids: tool_call_ids.ReplyIds,
    steps: std.ArrayList(Step) = .empty,
    tools: std.ArrayList(Tool) = .empty,
    thoughts: std.ArrayList(Thought) = .empty,
    content: std.ArrayList(u8) = .empty,
    generation_id: ?[]u8 = null,
    counts: Counts = .{},
    stop: ?Stop = null,
    failure: ?Failure = null,
    phase: enum { initial, streaming, completed, done, failed, closed } = .initial,
    event_count: usize = 0,
    json_bytes: usize = 0,
    reasoning_bytes: usize = 0,

    fn init(alloc: Allocator, request: stream_provider.RequestData, limits: Limits) Error!Reducer {
        try validate_request(request, true);
        return .{
            .alloc = alloc,
            .limits = limits,
            .choice = request.tool_choice,
            .google_search_allowed = google_search_requested(request.tools, request.tool_choice, request.vision_mode),
            .call_ids = try tool_call_ids.ReplyIds.init(alloc, .{
                .messages = request.messages,
                .current_turn_messages = request.current_turn_messages,
            }),
        };
    }

    fn deinit(self: *Reducer) void {
        self.call_ids.deinit();
        self.steps.deinit(self.alloc);
        for (self.tools.items) |*tool| tool.deinit(self.alloc);
        self.tools.deinit(self.alloc);
        for (self.thoughts.items) |*part| {
            part.summary.deinit(self.alloc);
            part.signature.deinit(self.alloc);
        }
        self.thoughts.deinit(self.alloc);
        self.content.deinit(self.alloc);
        if (self.generation_id) |id| self.alloc.free(id);
        if (self.failure) |failure| secret.zeroAndFree(self.alloc, failure.detail);
        self.* = undefined;
    }

    fn accept(self: *Reducer, data: []const u8, cancelled: bool) Error!Deltas {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        if (self.phase != .initial and self.phase != .streaming and self.phase != .completed) return error.StreamClosed;
        if (data.len > self.limits.event_bytes) return error.EventTooLarge;
        if (data.len > self.limits.total_wire_bytes - self.json_bytes) return error.StreamTooLarge;
        self.json_bytes += data.len;
        if (self.event_count == self.limits.events) return error.TooManyEvents;
        self.event_count += 1;
        if (std.mem.eql(u8, data, "[DONE]")) {
            if (self.phase != .completed) return error.IncompleteStream;
            self.phase = .done;
            return .{};
        }
        try check_json_depth(data);
        // The parse decodes every string, escapes too, before the event type
        // says it is an error that can quote the key, so its blocks go back wiped.
        var wiping: secret.Wiping = .init(self.alloc);
        var parsed = std.json.parseFromSlice(std.json.Value, wiping.allocator(), data, .{ .duplicate_field_behavior = .@"error", .parse_numbers = false }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DuplicateField => return error.InvalidEvent,
            else => return error.MalformedInteractionsEvent,
        };
        defer parsed.deinit();
        const root = try object(parsed.value);
        const kind = try string(root.get("event_type") orelse return error.InvalidEvent);
        if (std.mem.eql(u8, kind, "error")) {
            try self.accept_error(data, root);
            return .{};
        }
        if (std.mem.eql(u8, kind, "interaction.created")) {
            try self.accept_interaction_created(root);
            return .{};
        }
        const stream_events = std.StaticStringMap(enum { step_start, step_delta, step_stop, interaction_completed }).initComptime(.{
            .{ "step.start", .step_start },
            .{ "step.delta", .step_delta },
            .{ "step.stop", .step_stop },
            .{ "interaction.completed", .interaction_completed },
        });
        const stream_event = stream_events.get(kind) orelse return .{};
        if (self.phase != .streaming) return error.InvalidEvent;
        switch (stream_event) {
            .step_start => return self.accept_step_start(root),
            .step_delta => return self.accept_step_delta(root),
            .step_stop => return self.accept_step_stop(root),
            .interaction_completed => {
                try self.accept_interaction_completed(data, root);
                return .{};
            },
        }
    }

    fn accept_interaction_created(self: *Reducer, root: std.json.ObjectMap) Error!void {
        if (self.phase != .initial) return error.InvalidEvent;
        const interaction = try object(root.get("interaction") orelse return error.InvalidEvent);
        try self.record_identity(interaction);
        self.phase = .streaming;
    }

    fn record_identity(self: *Reducer, interaction: std.json.ObjectMap) Error!void {
        const value = non_null(interaction, "id") orelse return;
        const id = try string(value);
        // An interaction sent with store:false is not kept, so Google sends an empty id.
        if (id.len == 0) return;
        if (id.len > self.limits.identity_bytes) return error.IdentityTooLarge;
        if (self.generation_id) |existing| {
            if (!std.mem.eql(u8, existing, id)) return error.ConflictingIdentity;
            return;
        }
        self.generation_id = try self.alloc.dupe(u8, id);
    }

    fn accept_step_start(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index != self.steps.items.len) return error.InvalidEvent;
        if (index == self.limits.steps) return error.TooManySteps;
        const step = try object(root.get("step") orelse return error.InvalidEvent);
        const kind = try string(step.get("type") orelse return error.InvalidEvent);
        try self.steps.ensureUnusedCapacity(self.alloc, 1);
        if (std.mem.eql(u8, kind, "model_output")) {
            self.steps.appendAssumeCapacity(.{ .kind = .model_output });
            return .{ .content = try self.append_step_text_parts(step, "content", &self.content, false) };
        }
        if (std.mem.eql(u8, kind, "function_call")) return self.start_tool(step);
        if (std.mem.eql(u8, kind, "google_search_call")) return self.start_google_search_call(step);
        if (std.mem.eql(u8, kind, "google_search_result")) {
            try self.start_google_search_result(step);
            return .{};
        }
        if (!std.mem.eql(u8, kind, "thought")) {
            self.steps.appendAssumeCapacity(.{ .kind = .ignored });
            return .{};
        }
        try self.thoughts.append(self.alloc, .{});
        self.steps.appendAssumeCapacity(.{ .kind = .thought, .slot = self.thoughts.items.len - 1 });
        const part = &self.thoughts.items[self.thoughts.items.len - 1];
        if (non_null(step, "signature")) |value| _ = try self.append_reasoning(&part.signature, try string(value));
        return .{ .reasoning_started = true, .reasoning = try self.append_step_text_parts(step, "summary", &part.summary, true) };
    }

    fn append_step_text_parts(
        self: *Reducer,
        step: std.json.ObjectMap,
        key: []const u8,
        destination: *std.ArrayList(u8),
        reasoning: bool,
    ) Error!?[]const u8 {
        const value = non_null(step, key) orelse return null;
        if (value != .array) return error.InvalidEvent;
        const start = destination.items.len;
        for (value.array.items) |item| {
            const fields = try object(item);
            const item_type = try string(fields.get("type") orelse return error.InvalidEvent);
            if (!std.mem.eql(u8, item_type, "text")) continue;
            const text = try string(fields.get("text") orelse return error.InvalidEvent);
            _ = if (reasoning) try self.append_reasoning(destination, text) else try self.append_text(text);
        }
        return if (destination.items.len == start) null else destination.items[start..];
    }

    fn start_tool(self: *Reducer, step: std.json.ObjectMap) Error!Deltas {
        const source_id = try self.tool_source_id(non_null(step, "id"));
        const name = try string(step.get("name") orelse return error.InvalidEvent);
        if (name.len > @min(function_tools.max_name_bytes, self.limits.identity_bytes)) return error.IdentityTooLarge;
        if (self.choice == .none) return error.UnexpectedToolCall;
        if (self.tools.items.len == self.limits.tool_calls) return error.TooManyTools;
        var tool: Tool = .{};
        errdefer tool.deinit(self.alloc);
        tool.id = try self.alloc.dupe(u8, try self.call_ids.assign(source_id));
        if (source_id) |id| tool.source_id = try self.alloc.dupe(u8, id);
        tool.name = try self.alloc.dupe(u8, name);
        if (non_null(step, "arguments")) |args| {
            if (args != .object) return error.InvalidEvent;
            if (args.object.keys().len != 0) {
                const encoded = try std.json.Stringify.valueAlloc(self.alloc, args, .{});
                tool.start_input = encoded;
                if (encoded.len > self.limits.arguments_bytes) return error.ArgumentsTooLarge;
            }
        }
        try self.tools.ensureUnusedCapacity(self.alloc, 1);
        self.steps.appendAssumeCapacity(.{ .kind = .function_call, .slot = self.tools.items.len });
        self.tools.appendAssumeCapacity(tool);
        const stored = &self.tools.items[self.tools.items.len - 1];
        if (stored.name.?.len == 0) return .{};
        return .{ .tool_started = .{ .id = stored.id.?, .name = stored.name.?, .arguments_json = stored.start_input } };
    }

    fn start_google_search_call(self: *Reducer, step: std.json.ObjectMap) Error!Deltas {
        const source_id = try self.tool_source_id(non_null(step, "id"));
        if (!self.google_search_allowed) return error.UnexpectedToolCall;
        if (self.tools.items.len == self.limits.tool_calls) return error.TooManyTools;
        var tool: Tool = .{ .provenance = .provider_executed };
        errdefer tool.deinit(self.alloc);
        tool.id = try self.alloc.dupe(u8, try self.call_ids.assign(source_id));
        if (source_id) |id| tool.source_id = try self.alloc.dupe(u8, id);
        tool.name = try self.alloc.dupe(u8, "google_search");
        if (non_null(step, "arguments")) |args| {
            if (args != .object) return error.InvalidEvent;
            if (args.object.keys().len != 0) {
                const encoded = try std.json.Stringify.valueAlloc(self.alloc, args, .{});
                tool.start_input = encoded;
                if (encoded.len > self.limits.arguments_bytes) return error.ArgumentsTooLarge;
            }
        }
        try self.tools.ensureUnusedCapacity(self.alloc, 1);
        self.steps.appendAssumeCapacity(.{ .kind = .google_search_call, .slot = self.tools.items.len });
        self.tools.appendAssumeCapacity(tool);
        const stored = &self.tools.items[self.tools.items.len - 1];
        if (stored.start_input == null) return .{};
        stored.start_emitted = true;
        return .{ .tool_started = .{ .id = stored.id.?, .name = stored.name.?, .arguments_json = stored.start_input, .early_request = true } };
    }

    fn start_google_search_result(self: *Reducer, step: std.json.ObjectMap) Error!void {
        const call_id = try self.tool_source_id(non_null(step, "call_id"));
        const slot = self.find_google_search_slot(call_id) orelse {
            self.steps.appendAssumeCapacity(.{ .kind = .ignored });
            return;
        };
        const tool = &self.tools.items[slot];
        tool.has_result_step = true;
        try note_google_search_error(tool, step);
        self.steps.appendAssumeCapacity(.{ .kind = .google_search_result, .slot = slot });
    }

    fn find_google_search_slot(self: *const Reducer, call_id: ?[]const u8) ?usize {
        if (call_id) |wanted| {
            var index = self.tools.items.len;
            while (index > 0) {
                index -= 1;
                const tool = &self.tools.items[index];
                if (tool.provenance != .provider_executed or tool.has_result_step) continue;
                if (tool.source_id) |source| if (std.mem.eql(u8, source, wanted)) return index;
                if (tool.id) |id| if (std.mem.eql(u8, id, wanted)) return index;
            }
            return null;
        }
        var index = self.tools.items.len;
        while (index > 0) {
            index -= 1;
            const tool = &self.tools.items[index];
            if (tool.provenance == .provider_executed and !tool.has_result_step) return index;
        }
        return null;
    }

    fn note_google_search_error(tool: *Tool, fields: std.json.ObjectMap) Error!void {
        if (non_null(fields, "is_error")) |val| {
            if (val != .bool) return error.InvalidEvent;
            tool.is_error = val.bool;
        }
    }

    fn tool_source_id(self: *const Reducer, value: ?std.json.Value) Error!?[]const u8 {
        const text = try string(value orelse return null);
        if (text.len == 0 or text.len > self.limits.identity_bytes) return null;
        return text;
    }

    fn restore_sent_again(self: *Reducer, tool: *Tool, arguments: []const u8) Error!?[]u8 {
        const source = tool.source_id orelse return null;
        const started = tool.id.?;
        if (std.mem.eql(u8, source, started)) return null;
        if (!try self.call_ids.sameCallAgain(source, tool.name.?, arguments)) return null;
        tool.id = source;
        tool.source_id = null;
        return started;
    }

    fn accept_step_delta(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const step = (try self.open_step(root)).*;
        const delta = try object(root.get("delta") orelse return error.InvalidEvent);
        const kind = try string(delta.get("type") orelse return error.InvalidEvent);
        const DeltaKind = enum {
            text,
            thought_summary,
            thought_signature,
            arguments_delta,
            google_search_call,
            google_search_result,
        };
        const delta_kinds = std.StaticStringMap(DeltaKind).initComptime(.{
            .{ "text", .text },
            .{ "thought_summary", .thought_summary },
            .{ "thought_signature", .thought_signature },
            .{ "arguments_delta", .arguments_delta },
            .{ "google_search_call", .google_search_call },
            .{ "google_search_result", .google_search_result },
        });
        const delta_kind = delta_kinds.get(kind) orelse return .{};
        if (step.kind == .ignored) return .{};
        switch (delta_kind) {
            .text => {
                if (step.kind != .model_output) return error.InvalidEvent;
                return .{ .content = try self.append_text(try string(delta.get("text") orelse return error.InvalidEvent)) };
            },
            .arguments_delta => {
                if (step.kind != .function_call) return error.InvalidEvent;
                const tool = &self.tools.items[step.slot];
                const partial = try string(delta.get("arguments") orelse return error.InvalidEvent);
                const start = tool.arguments.items.len;
                try append_bounded(self.alloc, &tool.arguments, partial, self.limits.arguments_bytes, error.ArgumentsTooLarge);
                if (partial.len == 0) return .{};
                return .{
                    .tool_input = tool.arguments.items[start..],
                    .tool_input_progress = if (tool.name.?.len > 0) .{ .id = tool.id.?, .arguments = tool.arguments.items } else null,
                };
            },
            .google_search_call => {
                if (step.kind != .google_search_call) return error.InvalidEvent;
                const tool = &self.tools.items[step.slot];
                const args = non_null(delta, "arguments") orelse return .{};
                if (args != .object) return error.InvalidEvent;
                const encoded = try std.json.Stringify.valueAlloc(self.alloc, args, .{});
                defer self.alloc.free(encoded);
                if (encoded.len > self.limits.arguments_bytes) return error.ArgumentsTooLarge;
                try tool.arguments.ensureTotalCapacity(self.alloc, encoded.len);
                tool.arguments.clearRetainingCapacity();
                tool.arguments.appendSliceAssumeCapacity(encoded);
                if (!tool.start_emitted) {
                    tool.start_emitted = true;
                    return .{ .tool_started = .{ .id = tool.id.?, .name = tool.name.?, .arguments_json = tool.arguments.items, .early_request = true } };
                }
                return .{ .tool_input_progress = .{ .id = tool.id.?, .arguments = tool.arguments.items } };
            },
            .google_search_result => {
                if (step.kind != .google_search_result) return error.InvalidEvent;
                try note_google_search_error(&self.tools.items[step.slot], delta);
                return .{};
            },
            .thought_signature => {
                if (step.kind != .thought) return error.InvalidEvent;
                const part = &self.thoughts.items[step.slot];
                _ = try self.append_reasoning(&part.signature, try string(delta.get("signature") orelse return error.InvalidEvent));
                return .{};
            },
            .thought_summary => {
                if (step.kind != .thought) return error.InvalidEvent;
                const part = &self.thoughts.items[step.slot];
                const summary_content = try object(delta.get("content") orelse return error.InvalidEvent);
                const content_type = try string(summary_content.get("type") orelse return error.InvalidEvent);
                if (!std.mem.eql(u8, content_type, "text")) return .{};
                return .{ .reasoning = try self.append_reasoning(&part.summary, try string(summary_content.get("text") orelse return error.InvalidEvent)) };
            },
        }
    }

    fn accept_step_stop(self: *Reducer, root: std.json.ObjectMap) Error!Deltas {
        const step = try self.open_step(root);
        step.open = false;
        var deltas: Deltas = .{};
        switch (step.kind) {
            .function_call => {
                const tool = &self.tools.items[step.slot];
                const args = tool.current_arguments();
                try check_json_depth(args);
                tool.argument_integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(self.alloc, args);
            },
            .google_search_call => {
                const tool = &self.tools.items[step.slot];
                const args = tool.current_arguments();
                try check_json_depth(args);
                tool.argument_integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(self.alloc, args);
                if (!tool.start_emitted) {
                    tool.start_emitted = true;
                    deltas.tool_started = .{ .id = tool.id.?, .name = tool.name.?, .arguments_json = null, .early_request = true };
                }
            },
            .google_search_result => {
                const tool = &self.tools.items[step.slot];
                const result_json = try self.alloc.dupe(u8, if (tool.is_error) google_search_failure_result else "{\"status\":\"completed\"}");
                if (tool.provider_result) |old| self.alloc.free(old);
                tool.provider_result = result_json;
                deltas.provider_tool_result = .{
                    .id = tool.id.?,
                    .name = tool.name.?,
                    .arguments_json = tool.current_arguments(),
                    .argument_integrity = tool.argument_integrity,
                    .provider_result = tool.provider_result,
                    .provenance = .provider_executed,
                };
            },
            else => {},
        }
        if (non_null(root, "usage")) |usage| try self.accept_usage(usage);
        return deltas;
    }

    fn open_step(self: *Reducer, root: std.json.ObjectMap) Error!*Step {
        const index = try index_value(root.get("index") orelse return error.InvalidEvent);
        if (index >= self.steps.items.len or !self.steps.items[index].open) return error.InvalidEvent;
        return &self.steps.items[index];
    }

    fn append_text(self: *Reducer, text: []const u8) Error!?[]const u8 {
        const start = self.content.items.len;
        try append_bounded(self.alloc, &self.content, text, self.limits.content_bytes, error.ContentTooLarge);
        if (text.len == 0) return null;
        return self.content.items[start..];
    }

    fn append_reasoning(self: *Reducer, destination: *std.ArrayList(u8), text: []const u8) Error!?[]const u8 {
        const limit = @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes);
        if (text.len > limit - self.reasoning_bytes) return error.ReplayTooLarge;
        self.reasoning_bytes += text.len;
        const start = destination.items.len;
        try destination.appendSlice(self.alloc, text);
        return if (text.len == 0) null else destination.items[start..];
    }

    fn accept_interaction_completed(self: *Reducer, data: []const u8, root: std.json.ObjectMap) Error!void {
        const interaction = try object(root.get("interaction") orelse return error.InvalidEvent);
        try self.record_identity(interaction);
        if (non_null(interaction, "usage")) |usage| try self.accept_usage(usage);
        const status = try string(interaction.get("status") orelse return error.InvalidEvent);
        if (std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled")) {
            try self.set_failure(.provider_error, data, first_error(interaction));
            return;
        }
        const finish_reasons = std.StaticStringMap(types.ProviderFinishReason).initComptime(.{
            .{ "completed", .stop },
            .{ "requires_action", .tool_calls },
            .{ "incomplete", .length },
        });
        const reason = finish_reasons.get(status) orelse return error.InvalidFinishReason;
        if (self.stop != null) return error.InconsistentFinishReason;
        self.stop = .{ .reason = reason, .raw = .init(status) };
        self.phase = .completed;
    }

    fn accept_usage(self: *Reducer, value: std.json.Value) Error!void {
        const fields = try object(value);
        if (try token_count(fields, "total_input_tokens")) |count| self.counts.input = count;
        if (try token_count(fields, "total_output_tokens")) |count| self.counts.output = count;
        if (detail_count(fields, "total_cached_tokens")) |count| self.counts.cache_read = count;
        if (detail_count(fields, "total_thought_tokens")) |count| self.counts.reasoning = count;
    }

    fn accept_error(self: *Reducer, data: []const u8, root: std.json.ObjectMap) Error!void {
        const kind = if (cause_text(non_null(root, "error"), "code")) |code| failure_kind(code) else .provider_error;
        try self.set_failure(kind, data, non_null(root, "error"));
    }

    fn set_failure(self: *Reducer, kind: stream_provider.FailureKind, data: []const u8, cause: ?std.json.Value) Allocator.Error!void {
        const message = cause_text(cause, "message") orelse "";
        const too_long = gemini_errors.namesContextOverflow(message);
        // Copied first: a failed copy must leave no half-set failure.
        const detail = try self.alloc.dupe(u8, if (too_long)
            context_overflow_message
        else if (data.len > max_error_detail_bytes)
            "Provider error details exceeded the local limit"
        else
            data);
        self.failure = .{
            .kind = if (too_long) .invalid_request else kind,
            .detail = detail,
            .image_refusal = if (too_long) .other_cause else gemini_errors.imageRefusal(cause_text(cause, "code"), message),
        };
        self.phase = .failed;
    }

    fn final_usage(self: *const Reducer) types.Usage {
        // Gemini counts thought tokens apart from `total_output_tokens`;
        // `types.Usage` counts them in the output, as every other route does.
        const output: ?u64 = if (self.counts.output) |visible|
            visible +| (self.counts.reasoning orelse 0)
        else
            self.counts.reasoning;
        return .{
            .input_tokens = self.counts.input,
            .output_tokens = output,
            .cache_read_tokens = self.counts.cache_read,
            .reasoning_tokens = self.counts.reasoning,
        };
    }

    /// Caller owns the replay state: the reply's thought steps in order, as
    /// `write_assistant` sends them back.
    fn provider_state(self: *const Reducer) Error!?[]u8 {
        if (self.thoughts.items.len == 0) return null;
        var out: std.Io.Writer.Allocating = .init(self.alloc);
        defer out.deinit();
        write_provider_state(&out.writer, self.thoughts.items) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
        };
        if (out.written().len > @min(self.limits.reasoning_bytes, types.ProviderReplay.max_bytes)) return error.ReplayTooLarge;
        return try out.toOwnedSlice();
    }

    fn write_provider_state(writer: *std.Io.Writer, thoughts: []const Thought) !void {
        try writer.writeByte('[');
        for (thoughts, 0..) |part, index| {
            if (index != 0) try writer.writeByte(',');
            try write_json_string(writer, "{\"type\":\"thought\",\"signature\":", part.signature.items);
            try writer.writeAll(",\"summary\":[");
            if (part.summary.items.len != 0) try write_text_block(writer, part.summary.items);
            try writer.writeAll("]}");
        }
        try writer.writeByte(']');
    }

    /// Requires `interaction.completed`, or returns the failure an `error`
    /// event or `status: "failed"` reported. Results use
    /// `stream_provider.Result.deinit` with this reducer's allocator.
    fn finish(self: *Reducer, cancelled: bool) Error!stream_provider.Result {
        errdefer self.phase = .closed;
        if (cancelled) return error.Cancelled;
        switch (self.phase) {
            .closed => return error.StreamClosed,
            .failed => {
                const failure = self.failure.?;
                self.failure = null;
                self.phase = .closed;
                return .{ .failed = .{ .kind = failure.kind, .detail = failure.detail, .image_refusal = failure.image_refusal, .ownership = .owned } };
            },
            .completed, .done => {},
            .initial, .streaming => return error.IncompleteStream,
        }
        const stop = self.stop orelse return error.InvalidFinishReason;
        const reason = stop.reason;
        var has_local_tools = false;
        for (self.tools.items) |tool| {
            if (tool.provenance == .fx_local) has_local_tools = true;
            try function_tools.validate_name(tool.name.?);
            try check_json_depth(tool.current_arguments());
        }
        if (reason == .stop or reason == .tool_calls) {
            if ((reason == .tool_calls) != has_local_tools) return error.InconsistentFinishReason;
            if (self.choice == .required and self.tools.items.len == 0) return error.RequiredToolMissing;
        }
        const state = try self.provider_state();
        errdefer if (state) |bytes| self.alloc.free(bytes);
        var content: ?[]u8 = null;
        errdefer if (content) |text| self.alloc.free(text);
        var calls: std.ArrayList(types.ToolCall) = .empty;
        errdefer {
            for (calls.items) |call| types.freeToolCall(self.alloc, call);
            calls.deinit(self.alloc);
        }
        try calls.ensureTotalCapacityPrecise(self.alloc, self.tools.items.len);
        for (self.tools.items) |*tool| {
            const arguments = try tool.take_arguments(self.alloc);
            errdefer self.alloc.free(arguments);
            const provisional_id = if (tool.provenance == .fx_local)
                try self.restore_sent_again(tool, arguments)
            else
                null;
            calls.appendAssumeCapacity(.{
                .id = tool.id.?,
                .name = tool.name.?,
                .arguments_json = arguments,
                .argument_integrity = tool.argument_integrity,
                .provisional_id = provisional_id,
                .provider_result = tool.provider_result,
                .provenance = tool.provenance,
            });
            tool.id = null;
            tool.name = null;
            tool.provider_result = null;
        }
        if (self.content.items.len != 0) content = try self.content.toOwnedSlice(self.alloc);
        const owned_calls = try calls.toOwnedSlice(self.alloc);
        const generation_id = self.generation_id;
        self.generation_id = null;
        self.phase = .closed;
        return .{ .completed = .{
            .completion = .{
                .content = content,
                .tool_calls = owned_calls,
                .generation_id = generation_id,
                .finish_reason = reason,
                .finish_reason_raw = stop.raw,
                .usage = self.final_usage(),
                .provider_state_json = state,
            },
            .ownership = .owned,
        } };
    }
};

/// Worded as `stream_provider.isContextOverflow` reads it, so the turn makes
/// the conversation shorter and goes on.
pub const context_overflow_message = "Gemini request exceeds the context window.";

/// The first of a failed interaction's `errors`.
fn first_error(interaction: std.json.ObjectMap) ?std.json.Value {
    const errors = non_null(interaction, "errors") orelse return null;
    if (errors != .array or errors.array.items.len == 0) return null;
    return errors.array.items[0];
}

/// The text under `key` in an error object of the stream.
fn cause_text(cause: ?std.json.Value, key: []const u8) ?[]const u8 {
    const fields = cause orelse return null;
    if (fields != .object) return null;
    const value = fields.object.get(key) orelse return null;
    return if (value == .string) value.string else null;
}

fn failure_kind(code: []const u8) stream_provider.FailureKind {
    return error_codes.kindOf(code) orelse .provider_error;
}

test "a Gemini error code reads as the same failure as other providers' codes" {
    try std.testing.expectEqual(stream_provider.FailureKind.unavailable, failure_kind("unavailable"));
    try std.testing.expectEqual(stream_provider.FailureKind.server_error, failure_kind("overloaded_error"));
    try std.testing.expectEqual(stream_provider.FailureKind.gateway_timeout, failure_kind("timeout_error"));
    try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, failure_kind("authentication_error"));
    try std.testing.expectEqual(stream_provider.FailureKind.provider_error, failure_kind("something_new"));
}

fn object(value: std.json.Value) Error!std.json.ObjectMap {
    return if (value == .object) value.object else error.InvalidEvent;
}

fn string(value: std.json.Value) Error![]const u8 {
    return if (value == .string) value.string else error.InvalidEvent;
}

fn non_null(fields: std.json.ObjectMap, key: []const u8) ?std.json.Value {
    const value = fields.get(key) orelse return null;
    return if (value == .null) null else value;
}

fn integer(value: std.json.Value) Error!i64 {
    return switch (value) {
        .integer => value.integer,
        .number_string => std.fmt.parseInt(i64, value.number_string, 10) catch error.InvalidEvent,
        else => error.InvalidEvent,
    };
}

fn index_value(value: std.json.Value) Error!usize {
    return std.math.cast(usize, try integer(value)) orelse error.InvalidEvent;
}

fn token_count(fields: std.json.ObjectMap, key: []const u8) Error!?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, try integer(value)) orelse error.InvalidEvent;
}

fn detail_count(fields: std.json.ObjectMap, key: []const u8) ?u64 {
    const value = non_null(fields, key) orelse return null;
    return std.math.cast(u64, integer(value) catch return null);
}

fn append_bounded(alloc: Allocator, destination: *std.ArrayList(u8), text: []const u8, limit: usize, failure: Error) Error!void {
    if (text.len > limit - destination.items.len) return failure;
    try destination.appendSlice(alloc, text);
}

fn emit(sink: stream_provider.EventSink, deltas: Deltas, cancel_flag: *const std.atomic.Value(bool)) Error!void {
    if (deltas.tool_started) |tool| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_started = .{ .id = tool.id, .name = tool.name, .arguments_json = tool.arguments_json, .early_request = tool.early_request } });
    }
    if (deltas.reasoning_started) {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.reasoning_started);
    }
    if (deltas.reasoning) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .reasoning_delta = text });
    }
    if (deltas.content) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .content_delta = text });
    }
    if (deltas.tool_input) |text| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_input_delta = text });
    }
    if (deltas.tool_input_progress) |progress| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .tool_input_progress = .{ .id = progress.id, .arguments = progress.arguments } });
    }
    if (deltas.provider_tool_result) |call| {
        if (cancel_flag.load(.seq_cst)) return error.Cancelled;
        sink.emit(.{ .provider_tool_result = call });
    }
}

/// Thin stream consumer, not a network transport. The source owns blocking-I/O
/// cancellation. EventSink receives synchronous presentation-only text. Stops
/// at `data: [DONE]` (or EOF after `interaction.completed`) or an `error` event /
/// `status: "failed"`. `event_bytes` bounds each event and all wire between two
/// dispatched events (including `event:` lines and `: keep-alive` comments);
/// `total_wire_bytes` bounds the entire consumed stream.
pub fn consume_stream(
    alloc: Allocator,
    source: *std.Io.Reader,
    request: stream_provider.RequestData,
    limits: Limits,
    events: ?stream_provider.EventSink,
    cancel_flag: *const std.atomic.Value(bool),
    progress: ?sse.Progress,
) Error!stream_provider.Result {
    if (cancel_flag.load(.seq_cst)) return error.Cancelled;
    var reducer = try Reducer.init(alloc, request, limits);
    defer reducer.deinit();
    var framing = sse.Reader{ .max_event_bytes = limits.event_bytes, .progress = progress };
    defer framing.deinit(alloc);
    while (true) {
        const remaining = limits.total_wire_bytes - framing.total_bytes;
        const event_limited = limits.event_bytes < remaining;
        framing.max_total_bytes = framing.total_bytes + @min(limits.event_bytes, remaining);
        const data = framing.next(alloc, source, cancel_flag) catch |err| switch (err) {
            error.StreamTooLarge => return if (event_limited) error.EventTooLarge else error.StreamTooLarge,
            else => return err,
        };
        const chunk = data orelse {
            if (reducer.phase == .completed) return reducer.finish(cancel_flag.load(.seq_cst));
            return error.IncompleteStream;
        };
        const deltas = try reducer.accept(chunk, cancel_flag.load(.seq_cst));
        if (events) |sink| try emit(sink, deltas, cancel_flag);
        if (reducer.phase == .done or reducer.phase == .failed) return reducer.finish(cancel_flag.load(.seq_cst));
    }
}

// Tests.

fn sse_wire(comptime events: []const []const u8) []const u8 {
    comptime var wire: []const u8 = "";
    inline for (events) |event| wire = wire ++ "data: " ++ event ++ "\n\n";
    return wire;
}

/// Caller owns the result.
fn test_wire(alloc: Allocator, events: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (events) |event| try out.print(alloc, "data: {s}\n\n", .{event});
    return out.toOwnedSlice(alloc);
}

const test_created =
    \\{"event_type":"interaction.created","interaction":{"id":"int_1","status":"in_progress","object":"interaction","model":"gemini-4-hydrogen"}}
;
const test_text_start =
    \\{"event_type":"step.start","index":0,"step":{"type":"model_output"}}
;
const test_text_delta =
    \\{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"hello"}}
;
const test_stop_0 =
    \\{"event_type":"step.stop","index":0}
;
const test_completed =
    \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_input_tokens":11,"total_cached_tokens":4,"total_output_tokens":7,"total_thought_tokens":20,"total_tokens":38}}}
;
const test_done = "[DONE]";

const test_functions = [_]model_tool_schema.FunctionSchema{
    .{ .name = "read_file", .description = "Read a file.", .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &.{.{ .name = "path", .json_type = .string }},
        .required = &.{"path"},
        .additional_properties = false,
    }) },
    .{ .name = "shell", .description = "Run a command.", .input_schema = model_tool_schema.ObjectSchema.pack(.{
        .properties = &.{.{ .name = "request", .json_type = .object, .shape = &.{ .object = &.{
            .properties = &.{.{ .name = "command", .json_type = .string }},
            .required = &.{"command"},
        } } }},
    }) },
};

fn test_request() stream_provider.RequestData {
    return .{
        .model = "gemini-4-hydrogen",
        .instructions = &.{},
        .messages = &.{.{ .role = .user, .content = "hi" }},
        .tool_choice = .auto,
        .provider_options = .{},
    };
}

fn test_tool_request() stream_provider.RequestData {
    var request = test_request();
    request.tools = .{ .advertised_names = &.{ "read_file", "shell" }, .advertised_functions = &test_functions };
    return request;
}

fn test_consume(alloc: Allocator, wire: []const u8, request: stream_provider.RequestData, events: ?stream_provider.EventSink) Error!stream_provider.Result {
    var source = std.Io.Reader.fixed(wire);
    const cancelled = std.atomic.Value(bool).init(false);
    return consume_stream(alloc, &source, request, .{}, events, &cancelled, null);
}

fn test_accept(reducer: *Reducer, data: []const u8) Error!void {
    _ = try reducer.accept(data, false);
}

const Recorder = struct {
    alloc: Allocator,
    content: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    tool_input: std.ArrayList(u8) = .empty,
    started: std.ArrayList(u8) = .empty,
    /// The name of each event, in order, such as `reasoning_started;content_delta;`.
    kinds: std.ArrayList(u8) = .empty,
    failed: bool = false,

    fn sink(self: *Recorder) stream_provider.EventSink {
        return .{ .context = self, .emit_fn = emit_event };
    }

    fn emit_event(context: *anyopaque, event: stream_provider.Event) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.kinds.print(self.alloc, "{s};", .{@tagName(event)}) catch {
            self.failed = true;
        };
        self.record(event) catch {
            self.failed = true;
        };
    }

    fn record(self: *Recorder, event: stream_provider.Event) !void {
        switch (event) {
            .content_delta => |text| try self.content.appendSlice(self.alloc, text),
            .reasoning_delta => |text| try self.reasoning.appendSlice(self.alloc, text),
            .tool_input_delta => |text| try self.tool_input.appendSlice(self.alloc, text),
            .tool_started => |tool| try self.started.print(self.alloc, "{s}:{s};", .{ tool.id, tool.name }),
            .tool_input_progress, .provider_tool_result, .reasoning_started => {},
        }
    }

    fn deinit(self: *Recorder) void {
        self.content.deinit(self.alloc);
        self.reasoning.deinit(self.alloc);
        self.tool_input.deinit(self.alloc);
        self.started.deinit(self.alloc);
        self.kinds.deinit(self.alloc);
    }
};

fn expect_keys(fields: std.json.ObjectMap, expected: []const []const u8) !void {
    const keys = fields.keys();
    try std.testing.expectEqual(expected.len, keys.len);
    for (expected, keys) |key, actual| try std.testing.expectEqualStrings(key, actual);
}

const ParsedBody = struct {
    alloc: Allocator,
    bytes: []u8,
    parsed: std.json.Parsed(std.json.Value),

    fn deinit(self: *ParsedBody) void {
        self.parsed.deinit();
        self.alloc.free(self.bytes);
    }
};

fn build_parsed(alloc: Allocator, request: stream_provider.RequestData, options: Options) !ParsedBody {
    const bytes = try build_request(alloc, request, options);
    errdefer alloc.free(bytes);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{ .duplicate_field_behavior = .@"error" });
    return .{ .alloc = alloc, .bytes = bytes, .parsed = parsed };
}

test "gemini interactions exact body for a plain user message" {
    const alloc = std.testing.allocator;
    const body = try build_request(alloc, test_request(), .{ .provider = .google });
    defer alloc.free(body);
    try std.testing.expectEqualStrings(
        \\{"model":"gemini-4-hydrogen","store":false,"stream":true,"input":[{"type":"user_input","content":[{"type":"text","text":"hi"}]}],"generation_config":{"thinking_summaries":"auto"}}
    , body);
}

test "gemini interactions joins system instructions and omits when empty" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.instructions = &.{
        .{ .role = .system, .content = "first" },
        .{ .role = .system, .content = "" },
        .{ .role = .system, .content = "second" },
    };
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    try std.testing.expectEqualStrings("first\n\nsecond", body.parsed.value.object.get("system_instruction").?.string);

    request.instructions = &.{.{ .role = .system, .content = "" }};
    const empty_body = try build_request(alloc, request, .{ .provider = .google });
    defer alloc.free(empty_body);
    try std.testing.expect(std.mem.find(u8, empty_body, "system_instruction") == null);
}

test "gemini interactions writes tools and tool_choice inside generation_config" {
    const alloc = std.testing.allocator;
    for ([_]struct { choice: types.ToolChoice, expected_tools: bool, expected_wire: ?[]const u8 }{
        .{ .choice = .auto, .expected_tools = true, .expected_wire = "auto" },
        .{ .choice = .required, .expected_tools = true, .expected_wire = "any" },
        .{ .choice = .none, .expected_tools = false, .expected_wire = null },
    }) |case| {
        var request = test_tool_request();
        request.tool_choice = case.choice;
        var body = try build_parsed(alloc, request, .{ .provider = .google });
        defer body.deinit();
        const root = body.parsed.value.object;
        try std.testing.expect(root.get("tool_choice") == null);
        if (case.expected_tools) {
            const tools = root.get("tools").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), tools.len);
            try expect_keys(tools[0].object, &.{ "type", "name", "description", "parameters" });
            try std.testing.expectEqualStrings("function", tools[0].object.get("type").?.string);
            try std.testing.expectEqualStrings("read_file", tools[0].object.get("name").?.string);
            try std.testing.expectEqualStrings("object", tools[0].object.get("parameters").?.object.get("type").?.string);
            const cfg = root.get("generation_config").?.object;
            try std.testing.expectEqualStrings(case.expected_wire.?, cfg.get("tool_choice").?.string);
        } else {
            try std.testing.expect(root.get("tools") == null);
            try std.testing.expect(root.get("generation_config").?.object.get("tool_choice") == null);
        }
    }
    var missing = test_request();
    missing.tool_choice = .required;
    try std.testing.expectError(error.RequiredToolMissing, build_request(alloc, missing, .{ .provider = .google }));
}

test "gemini interactions puts the skip signature before function calls Gemini did not sign" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "run pwd" },
        .{
            .role = .assistant,
            .tool_calls = &.{
                .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
                .{ .id = "call_2", .name = "shell", .arguments_json = "{\"request\":{\"command\":\"pwd\"}}" },
            },
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "file text", .tool_result_status = .success },
        .{ .role = .tool, .tool_call_id = "call_2", .tool_name = "shell", .content = "/tmp", .tool_result_status = .success },
    };
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    const steps = body.parsed.value.object.get("input").?.array.items;
    const want = [_][]const u8{ "user_input", "thought", "function_call", "function_call", "function_result", "function_result" };
    try std.testing.expectEqual(want.len, steps.len);
    for (want, steps) |kind, step| try std.testing.expectEqualStrings(kind, step.object.get("type").?.string);
    try std.testing.expectEqualStrings("skip_thought_signature_validator", steps[1].object.get("signature").?.string);
    try std.testing.expectEqual(@as(usize, 2), steps[1].object.count());
}

test "gemini interactions adds no thought step to a text-only turn without replay" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "hi" },
        .{ .role = .assistant, .content = "Hello." },
        .{ .role = .user, .content = "again" },
    };
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    const steps = body.parsed.value.object.get("input").?.array.items;
    const want = [_][]const u8{ "user_input", "model_output", "user_input" };
    try std.testing.expectEqual(want.len, steps.len);
    for (want, steps) |kind, step| try std.testing.expectEqualStrings(kind, step.object.get("type").?.string);
}

test "gemini interactions drops another model's replay and puts the skip signature between its prose and calls" {
    const alloc = std.testing.allocator;
    var request = test_tool_request();
    // A turn another model wrote before the session switched to Gemini: its
    // replay cannot go to Google, so its calls have no signature.
    const other_model_state = "[{\"type\":\"thought\",\"signature\":\"sig-from-other-model\"}]";
    request.messages = &.{
        .{ .role = .user, .content = "read a" },
        .{
            .role = .assistant,
            .content = "Reading a first.",
            .provider_replay = .{ .source = .{ .provider = .google, .model = "gemini-3.5-flash-lite" }, .parts_json = other_model_state },
            .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }},
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "file text", .tool_result_status = .success },
    };
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    try std.testing.expect(std.mem.find(u8, body.bytes, "sig-from-other-model") == null);
    const steps = body.parsed.value.object.get("input").?.array.items;
    const want = [_][]const u8{ "user_input", "model_output", "thought", "function_call", "function_result" };
    try std.testing.expectEqual(want.len, steps.len);
    for (want, steps) |kind, step| try std.testing.expectEqualStrings(kind, step.object.get("type").?.string);
    try std.testing.expectEqualStrings("Reading a first.", steps[1].object.get("content").?.array.items[0].object.get("text").?.string);
    try expect_keys(steps[2].object, &.{ "type", "signature" });
    try std.testing.expectEqualStrings("skip_thought_signature_validator", steps[2].object.get("signature").?.string);
    try std.testing.expectEqualStrings("call_1", steps[3].object.get("id").?.string);
}

test "gemini interactions serializes replay thoughts, model_output, function_call, and function_result in order" {
    const alloc = std.testing.allocator;
    const provider: model_provider.ProviderId = .google;
    const thought_state = "[{\"type\":\"thought\",\"signature\":\"sig-1\",\"summary\":[{\"type\":\"text\",\"text\":\"Inspecting files.\"}]}]";
    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "read a and run pwd" },
        .{
            .role = .assistant,
            .content = "Reading.",
            .provider_replay = .{ .source = .{ .provider = provider, .model = request.model }, .parts_json = thought_state },
            .tool_calls = &.{
                .{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
                .{ .id = "functions/shell:0", .name = "shell", .arguments_json = "{\"request\":{\"command\":\"pwd\"}}" },
            },
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "file text", .tool_result_status = .success },
        .{ .role = .tool, .tool_call_id = "functions/shell:0", .content = "boom", .tool_result_status = .failure },
    };
    var body = try build_parsed(alloc, request, .{ .provider = provider });
    defer body.deinit();
    const steps = body.parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 7), steps.len);

    try std.testing.expectEqualStrings("user_input", steps[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("thought", steps[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("sig-1", steps[1].object.get("signature").?.string);
    try std.testing.expectEqualStrings("Inspecting files.", steps[1].object.get("summary").?.array.items[0].object.get("text").?.string);

    try std.testing.expectEqualStrings("model_output", steps[2].object.get("type").?.string);
    try std.testing.expectEqualStrings("Reading.", steps[2].object.get("content").?.array.items[0].object.get("text").?.string);

    try std.testing.expectEqualStrings("function_call", steps[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("call_1", steps[3].object.get("id").?.string);
    try std.testing.expectEqualStrings("read_file", steps[3].object.get("name").?.string);
    try std.testing.expectEqualStrings("a", steps[3].object.get("arguments").?.object.get("path").?.string);

    try std.testing.expectEqualStrings("function_call", steps[4].object.get("type").?.string);
    try std.testing.expectEqualStrings("functions/shell:0", steps[4].object.get("id").?.string);
    try std.testing.expectEqualStrings("shell", steps[4].object.get("name").?.string);
    try std.testing.expectEqualStrings("pwd", steps[4].object.get("arguments").?.object.get("request").?.object.get("command").?.string);

    try std.testing.expectEqualStrings("function_result", steps[5].object.get("type").?.string);
    try std.testing.expectEqualStrings("call_1", steps[5].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("read_file", steps[5].object.get("name").?.string);
    try std.testing.expectEqualStrings("file text", steps[5].object.get("result").?.object.get("content").?.string);
    try std.testing.expect(!steps[5].object.get("is_error").?.bool);

    try std.testing.expectEqualStrings("function_result", steps[6].object.get("type").?.string);
    try std.testing.expectEqualStrings("functions/shell:0", steps[6].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("shell", steps[6].object.get("name").?.string);
    try std.testing.expectEqualStrings("boom", steps[6].object.get("result").?.object.get("content").?.string);
    try std.testing.expect(steps[6].object.get("is_error").?.bool);
}

test "gemini interactions serializes user images and verified snapshots" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    const png = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(png_b64));
    defer alloc.free(png);
    try std.base64.standard.Decoder.decode(png, png_b64);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "pixel.png", .data = png });
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const abs = try io_mod.dirRealpathAlloc(arena, tmp.dir, "pixel.png");
    var attachment: types.ImageAttachment = .{
        .id = 1,
        .path = try arena.dupe(u8, abs),
        .media_type = try arena.dupe(u8, "image/png"),
    };
    try image_attachments.captureImageSnapshot(arena, &attachment, std.Io.Dir.path.dirname(abs).?);

    var request = test_request();
    request.messages = &.{.{ .role = .user, .content = "describe", .images = &.{attachment} }};
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    const content = body.parsed.value.object.get("input").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), content.len);
    try std.testing.expectEqualStrings("text", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("describe", content[0].object.get("text").?.string);
    try expect_keys(content[1].object, &.{ "type", "mime_type", "data" });
    try std.testing.expectEqualStrings("image", content[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("image/png", content[1].object.get("mime_type").?.string);
    try std.testing.expectEqualStrings(png_b64, content[1].object.get("data").?.string);
}

test "gemini interactions writes thinking_level and thinking_summaries in generation_config" {
    const alloc = std.testing.allocator;
    for ([_]ThinkingLevel{ .minimal, .low, .medium, .high, .xhigh }) |level| {
        var body = try build_parsed(alloc, test_request(), .{ .provider = .google, .thinking_level = level });
        defer body.deinit();
        const cfg = body.parsed.value.object.get("generation_config").?.object;
        try std.testing.expectEqualStrings(@tagName(level), cfg.get("thinking_level").?.string);
        try std.testing.expectEqualStrings("auto", cfg.get("thinking_summaries").?.string);
    }
    var unset_body = try build_parsed(alloc, test_request(), .{ .provider = .google });
    defer unset_body.deinit();
    const cfg = unset_body.parsed.value.object.get("generation_config").?.object;
    try std.testing.expect(cfg.get("thinking_level") == null);
    try std.testing.expectEqualStrings("auto", cfg.get("thinking_summaries").?.string);
}

test "gemini interactions writes response_format as TextResponseFormat" {
    const alloc = std.testing.allocator;
    var schema = try std.json.parseFromSlice(std.json.Value, alloc, "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}},\"required\":[\"ok\"]}", .{});
    defer schema.deinit();
    var pixels = [_]u8{ 1, 2, 3 };
    const snapshots = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    var request = test_request();
    request.response_format = .{ .name = "answer", .description = "Answer schema", .schema = schema.value };
    request.verified_images = &snapshots;
    var body = try build_parsed(alloc, request, .{ .provider = .google });
    defer body.deinit();
    const root = body.parsed.value.object;
    const format = root.get("response_format").?.object;
    try expect_keys(format, &.{ "type", "mime_type", "schema" });
    try std.testing.expectEqualStrings("text", format.get("type").?.string);
    try std.testing.expectEqualStrings("application/json", format.get("mime_type").?.string);
    try std.testing.expectEqualStrings("boolean", format.get("schema").?.object.get("properties").?.object.get("ok").?.object.get("type").?.string);
    const parts = root.get("input").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("AQID", parts[1].object.get("data").?.string);

    request.response_format = .{ .name = "bad", .description = "", .schema = .null };
    try std.testing.expectError(error.UnsupportedResponseFormat, build_request(alloc, request, .{ .provider = .google }));
}

test "gemini interactions always sends store false and never sends temperature or disallowed fields" {
    const alloc = std.testing.allocator;
    var body = try build_parsed(alloc, test_request(), .{ .provider = .google, .thinking_level = .high });
    defer body.deinit();
    const root = body.parsed.value.object;
    try std.testing.expect(!root.get("store").?.bool);
    try std.testing.expect(root.get("stream").?.bool);
    for ([_][]const u8{ "temperature", "top_p", "previous_interaction_id", "background" }) |forbidden| {
        try std.testing.expect(std.mem.find(u8, body.bytes, forbidden) == null);
    }
    try std.testing.expect(root.get("generation_config").?.object.get("max_output_tokens") == null);

    var capped = test_request();
    capped.max_output_tokens = 65536;
    var capped_body = try build_parsed(alloc, capped, .{ .provider = .google });
    defer capped_body.deinit();
    try std.testing.expectEqual(@as(i64, 65536), capped_body.parsed.value.object.get("generation_config").?.object.get("max_output_tokens").?.integer);

    capped.max_output_tokens = 0;
    try std.testing.expectError(error.InvalidOutputLimit, build_request(alloc, capped, .{ .provider = .google }));
}

test "gemini interactions parse_replay rejects non-array, missing signature, and unknown type" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{}",
        "123",
        "\"text\"",
        "[]",
        "[{\"type\":\"thought\",\"summary\":[]}]",
        "[{\"type\":\"thinking\",\"signature\":\"sig\"}]",
        "[{\"type\":\"thought\",\"signature\":123}]",
        "[{\"type\":\"thought\",\"signature\":\"sig\",\"extra\":1}]",
        "[{\"type\":\"thought\",\"signature\":\"sig\",\"summary\":[{\"type\":\"image\",\"data\":\"x\"}]}]",
    }) |raw| {
        try std.testing.expectError(error.InvalidProviderState, parse_replay(alloc, raw));
    }
    const valid = "[{\"type\":\"thought\",\"signature\":\"sig-1\",\"summary\":[{\"type\":\"text\",\"text\":\"ok\"}]}]";
    const replay: types.ProviderReplay = .{ .source = .{ .provider = .google, .model = "gemini-4-hydrogen" }, .parts_json = valid };
    try std.testing.expect((try project_replay(alloc, replay, &.{}, false, false)).?.parts_json.ptr == valid.ptr);
    try std.testing.expect((try project_replay(alloc, replay, &.{}, true, true)).?.parts_json.ptr == valid.ptr);
    try std.testing.expect(try project_replay(alloc, null, &.{}, true, true) == null);
}

test "gemini interactions consume_stream streams text deltas and maps usage" {
    const alloc = std.testing.allocator;
    const wire = sse_wire(&.{
        test_created,
        test_text_start,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Hel"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"lo!"}}
        ,
        test_stop_0,
        test_completed,
        test_done,
    });
    for ([_]usize{ 1, 3, 17, 1024 }) |size| {
        const buffer = try alloc.alloc(u8, size);
        defer alloc.free(buffer);
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer);
        var recorder: Recorder = .{ .alloc = alloc };
        defer recorder.deinit();
        const cancelled = std.atomic.Value(bool).init(false);
        var result = try consume_stream(alloc, &source.interface, test_request(), .{}, recorder.sink(), &cancelled, null);
        defer result.deinit(alloc);
        const completion = result.completed.completion;
        try std.testing.expectEqualStrings("Hello!", completion.content.?);
        try std.testing.expectEqualStrings("Hello!", recorder.content.items);
        try std.testing.expectEqualStrings("int_1", completion.generation_id.?);
        try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
        try std.testing.expectEqualStrings("completed", completion.finish_reason_raw.slice());
        try std.testing.expect(completion.provider_state_json == null);
        try std.testing.expectEqual(@as(?u64, 11), completion.usage.input_tokens);
        try std.testing.expectEqual(@as(?u64, 27), completion.usage.output_tokens);
        try std.testing.expectEqual(@as(?u64, 4), completion.usage.cache_read_tokens);
        try std.testing.expectEqual(@as(?u64, null), completion.usage.cache_write_tokens);
        try std.testing.expectEqual(@as(?u64, 20), completion.usage.reasoning_tokens);
    }
}

test "gemini interactions usage counts thought tokens once in the output, across step.stop and the final count" {
    const alloc = std.testing.allocator;
    const Case = struct { name: []const u8, stop: []const u8, completed: []const u8, output: ?u64, reasoning: ?u64 };
    const cases = [_]Case{
        .{ .name = "output and thoughts", .stop = test_stop_0, .completed = test_completed, .output = 27, .reasoning = 20 },
        .{
            .name = "thoughts only",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_input_tokens":5,"total_thought_tokens":20}}}
            ,
            .output = 20,
            .reasoning = 20,
        },
        .{
            .name = "output only",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_input_tokens":5,"total_output_tokens":7}}}
            ,
            .output = 7,
            .reasoning = null,
        },
        .{
            .name = "no output or thought count",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_input_tokens":5}}}
            ,
            .output = null,
            .reasoning = null,
        },
        .{
            .name = "a negative thought count",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7,"total_thought_tokens":-3}}}
            ,
            .output = 7,
            .reasoning = null,
        },
        .{
            .name = "a thought count that is a string",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7,"total_thought_tokens":"many"}}}
            ,
            .output = 7,
            .reasoning = null,
        },
        .{
            .name = "thoughts on step.stop, output on the final count",
            .stop =
            \\{"event_type":"step.stop","index":0,"usage":{"total_thought_tokens":5}}
            ,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7}}}
            ,
            .output = 12,
            .reasoning = 5,
        },
        .{
            .name = "the same thought count on both events",
            .stop =
            \\{"event_type":"step.stop","index":0,"usage":{"total_thought_tokens":5}}
            ,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7,"total_thought_tokens":5}}}
            ,
            .output = 12,
            .reasoning = 5,
        },
        .{
            .name = "step.stop with output and thoughts",
            .stop =
            \\{"event_type":"step.stop","index":0,"usage":{"total_output_tokens":3,"total_thought_tokens":5}}
            ,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7}}}
            ,
            .output = 12,
            .reasoning = 5,
        },
        .{
            .name = "a null thought count",
            .stop = test_stop_0,
            .completed =
            \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"completed","usage":{"total_output_tokens":7,"total_thought_tokens":null}}}
            ,
            .output = 7,
            .reasoning = null,
        },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(alloc);
        for ([_][]const u8{ test_created, test_text_start, test_text_delta, case.stop, case.completed, test_done }) |event| {
            try wire.appendSlice(alloc, "data: ");
            try wire.appendSlice(alloc, event);
            try wire.appendSlice(alloc, "\n\n");
        }
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(wire.items);
        var source = fixed.limited(.unlimited, &buffer);
        var recorder: Recorder = .{ .alloc = alloc };
        defer recorder.deinit();
        const cancelled = std.atomic.Value(bool).init(false);
        var result = try consume_stream(alloc, &source.interface, test_request(), .{}, recorder.sink(), &cancelled, null);
        defer result.deinit(alloc);
        const usage = result.completed.completion.usage;
        try std.testing.expectEqual(case.output, usage.output_tokens);
        try std.testing.expectEqual(case.reasoning, usage.reasoning_tokens);
    }
}

test "gemini interactions consume_stream accepts the empty id of an interaction Google does not store" {
    const alloc = std.testing.allocator;
    // The first event Google sent for a store:false request on the plan route.
    const wire = sse_wire(&.{
        \\{"interaction":{"id":"","status":"in_progress","object":"interaction","model":"gemini-4-hydrogen"},"event_type":"interaction.created"}
        ,
        test_text_start,
        test_text_delta,
        test_stop_0,
        \\{"event_type":"interaction.completed","interaction":{"id":"","status":"completed"}}
        ,
        test_done,
    });
    var result = try test_consume(alloc, wire, test_request(), null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("hello", completion.content.?);
    try std.testing.expect(completion.generation_id == null);
}

test "gemini interactions consume_stream saves thought steps in order and round-trips replay" {
    const alloc = std.testing.allocator;
    const provider: model_provider.ProviderId = .google;
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"thought"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Step 1 "}}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"done."}}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"sig-0"}}
        ,
        test_stop_0,
        \\{"event_type":"step.start","index":1,"step":{"type":"thought"}}
        ,
        \\{"event_type":"step.delta","index":1,"delta":{"type":"thought_signature","signature":"sig-1"}}
        ,
        \\{"event_type":"step.stop","index":1}
        ,
        \\{"event_type":"step.start","index":2,"step":{"type":"model_output"}}
        ,
        \\{"event_type":"step.delta","index":2,"delta":{"type":"text","text":"Answer."}}
        ,
        \\{"event_type":"step.stop","index":2}
        ,
        test_completed,
        test_done,
    });
    var recorder: Recorder = .{ .alloc = alloc };
    defer recorder.deinit();
    var result = try test_consume(alloc, wire, test_request(), recorder.sink());
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqualStrings("Step 1 done.", recorder.reasoning.items);
    try std.testing.expectEqualStrings("Answer.", completion.content.?);
    const expected_state =
        \\[{"type":"thought","signature":"sig-0","summary":[{"type":"text","text":"Step 1 done."}]},{"type":"thought","signature":"sig-1","summary":[]}]
    ;
    try std.testing.expectEqualStrings(expected_state, completion.provider_state_json.?);

    const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = "gemini-4-hydrogen" }, .parts_json = completion.provider_state_json.? };
    var request = test_request();
    request.messages = &.{
        .{ .role = .user, .content = "ask" },
        .{ .role = .assistant, .content = completion.content, .provider_replay = replay },
        .{ .role = .user, .content = "follow up" },
    };
    var body = try build_parsed(alloc, request, .{ .provider = provider });
    defer body.deinit();
    const steps = body.parsed.value.object.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), steps.len);
    const sent_thoughts = try std.json.Stringify.valueAlloc(alloc, steps[1..3], .{});
    defer alloc.free(sent_thoughts);
    try std.testing.expectEqualStrings(expected_state, sent_thoughts);
    try std.testing.expectEqualStrings("model_output", steps[3].object.get("type").?.string);
}

test "gemini interactions reasoning start: a thought step with only a signature says so before the answer" {
    const alloc = std.testing.allocator;
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"thought"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"sig-0"}}
        ,
        test_stop_0,
        \\{"event_type":"step.start","index":1,"step":{"type":"model_output"}}
        ,
        \\{"event_type":"step.delta","index":1,"delta":{"type":"text","text":"Answer."}}
        ,
        \\{"event_type":"step.stop","index":1}
        ,
        test_completed,
        test_done,
    });
    var recorder: Recorder = .{ .alloc = alloc };
    defer recorder.deinit();
    var result = try test_consume(alloc, wire, test_request(), recorder.sink());
    defer result.deinit(alloc);
    try std.testing.expect(!recorder.failed);
    try std.testing.expectEqualStrings("reasoning_started;content_delta;", recorder.kinds.items);
    try std.testing.expectEqualStrings("", recorder.reasoning.items);
}

test "gemini interactions reasoning start: a cancel before a thought step's start ends the stream with no start" {
    const alloc = std.testing.allocator;
    // The start checks the cancel flag before it reaches the sink, as every event does.
    {
        var recorder: Recorder = .{ .alloc = alloc };
        defer recorder.deinit();
        var cancelled = std.atomic.Value(bool).init(true);
        try std.testing.expectError(error.Cancelled, emit(recorder.sink(), .{ .reasoning_started = true }, &cancelled));
        try std.testing.expectEqualStrings("", recorder.kinds.items);
    }
    const Canceller = struct {
        recorder: *Recorder,
        flag: *std.atomic.Value(bool),
        fn emit_event(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            Recorder.emit_event(self.recorder, event);
            if (event == .content_delta) self.flag.store(true, .seq_cst);
        }
    };
    var recorder: Recorder = .{ .alloc = alloc };
    defer recorder.deinit();
    var flag = std.atomic.Value(bool).init(false);
    var canceller: Canceller = .{ .recorder = &recorder, .flag = &flag };
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"model_output"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"text","text":"Answer."}}
        ,
        test_stop_0,
        \\{"event_type":"step.start","index":1,"step":{"type":"thought"}}
        ,
    });
    var source = std.Io.Reader.fixed(wire);
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, .{ .context = &canceller, .emit_fn = Canceller.emit_event }, &flag, null));
    try std.testing.expectEqualStrings("content_delta;", recorder.kinds.items);
}

test "gemini interactions consume_stream assembles function call from arguments_delta and requires_action" {
    const alloc = std.testing.allocator;
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_9","name":"read_file","arguments":{}}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":"{\"path\":"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":"\"src/a.zig\"}"}}
        ,
        test_stop_0,
        \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"requires_action","usage":{"total_input_tokens":5,"total_output_tokens":3}}}
        ,
        test_done,
    });
    var recorder: Recorder = .{ .alloc = alloc };
    defer recorder.deinit();
    var result = try test_consume(alloc, wire, test_tool_request(), recorder.sink());
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
    try std.testing.expectEqualStrings("requires_action", completion.finish_reason_raw.slice());
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    try std.testing.expectEqualStrings("call_9", completion.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"src/a.zig\"}", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, completion.tool_calls[0].argument_integrity);
    try std.testing.expectEqualStrings("call_9:read_file;", recorder.started.items);
    try std.testing.expectEqualStrings("{\"path\":\"src/a.zig\"}", recorder.tool_input.items);
}

test "gemini interactions consume_stream handles incomplete status" {
    const alloc = std.testing.allocator;
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"function_call","id":"call_cut","name":"read_file","arguments":{}}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"arguments_delta","arguments":"{\"pa"}}
        ,
        \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"incomplete"}}
        ,
        test_done,
    });
    var result = try test_consume(alloc, wire, test_tool_request(), null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(types.ProviderFinishReason.length, completion.finish_reason.?);
    try std.testing.expectEqualStrings("incomplete", completion.finish_reason_raw.slice());
    try std.testing.expectEqualStrings("{\"pa", completion.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.malformed_json, completion.tool_calls[0].argument_integrity);
}

test "gemini interactions consume_stream fails on error event or failed status without partial output" {
    const alloc = std.testing.allocator;
    for ([_]struct { name: []const u8, event: []const u8, kind: stream_provider.FailureKind }{
        .{ .name = "a gateway timeout", .event = "{\"event_type\":\"error\",\"error\":{\"code\":\"gateway_timeout\",\"message\":\"Timeout\"}}", .kind = .gateway_timeout },
        .{ .name = "a rate limit", .event = "{\"event_type\":\"error\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"Slow\"}}", .kind = .rate_limited },
        .{ .name = "a missing model", .event = "{\"event_type\":\"error\",\"error\":{\"code\":\"not_found\",\"message\":\"Missing\"}}", .kind = .provider_error },
        .{ .name = "a failed status", .event = "{\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_1\",\"status\":\"failed\"}}", .kind = .provider_error },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const wire = try test_wire(alloc, &.{ test_created, test_text_start, test_text_delta, case.event, test_done });
        defer alloc.free(wire);
        var result = try test_consume(alloc, wire, test_request(), null);
        defer result.deinit(alloc);
        try std.testing.expect(result == .failed);
        try std.testing.expectEqual(case.kind, result.failed.kind);
        try std.testing.expectEqualStrings(case.event, result.failed.detail.?);
    }
}

test "gemini interactions consume_stream wipes the frame and parse of an error event that quotes the key, read in small pieces" {
    // Read a few bytes at a time, the event's lines grow in the framing's
    // buffers, and each block a growth gives back holds part of the key.
    const quoting_error = "event: error\ndata: {\"event_type\":\"error\",\"error\":{\"message\":\"refused SECRET_MARK\",\ndata: \"code\":\"unauthenticated\"}}\n\n";
    const wire = comptime sse_wire(&.{test_created}) ++ quoting_error;
    for ([_]usize{ 1, 7, 64 }) |size| {
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var buffer: [64]u8 = undefined;
        var fixed = std.Io.Reader.fixed(wire);
        var source = fixed.limited(.unlimited, buffer[0..size]);
        const cancelled = std.atomic.Value(bool).init(false);
        var result = try consume_stream(scan.allocator(), &source.interface, test_request(), .{}, null, &cancelled, null);
        try std.testing.expectEqual(stream_provider.FailureKind.unauthorized, result.failed.kind);
        // The caller masks the detail and gives it back wiped (`google_gemini.zig` finishConsumedStream).
        secret.zeroAndFree(scan.allocator(), result.failed.detail.?);
        result.failed.detail = null;
        result.deinit(scan.allocator());
        try scan.expectWiped();
    }
}

test "gemini interactions reducer wipes the unmasked detail of an error that a late cancel drops" {
    // A cancel between the failing event and `finish` leaves the detail,
    // the event as sent, for `deinit` to give back.
    for ([_]struct { name: []const u8, event: []const u8 }{
        .{ .name = "an error event", .event = "{\"event_type\":\"error\",\"error\":{\"code\":\"unauthenticated\",\"message\":\"refused SECRET_MARK\"}}" },
        .{ .name = "a failed status", .event = "{\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_1\",\"status\":\"failed\",\"error\":{\"message\":\"refused SECRET_MARK\"}}}" },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const event = case.event;
        var scan: testing_allocator.ReleaseScan = .{ .needle = "SECRET_MARK" };
        var reducer = try Reducer.init(scan.allocator(), test_request(), .{});
        try test_accept(&reducer, test_created);
        try test_accept(&reducer, event);
        try std.testing.expectError(error.Cancelled, reducer.finish(true));
        reducer.deinit();
        try scan.expectWiped();
    }
}

test "gemini interactions consume_stream rejects closed or incomplete stream and stops at DONE" {
    const alloc = std.testing.allocator;
    for ([_]struct { name: []const u8, events: []const []const u8 }{
        .{ .name = "no events", .events = &.{} },
        .{ .name = "created only", .events = &.{test_created} },
        .{ .name = "a step and no completion", .events = &.{ test_created, test_text_start, test_text_delta, test_stop_0 } },
        .{ .name = "created, then DONE", .events = &.{ test_created, test_done } },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const wire = try test_wire(alloc, case.events);
        defer alloc.free(wire);
        try std.testing.expectError(error.IncompleteStream, test_consume(alloc, wire, test_request(), null));
    }
    const truncated = sse_wire(&.{ test_created, test_text_start, test_text_delta });
    try std.testing.expectError(error.IncompleteStream, test_consume(alloc, truncated[0 .. truncated.len - 1], test_request(), null));

    const trailing_garbage = comptime sse_wire(&.{ test_created, test_text_start, test_text_delta, test_stop_0, test_completed, test_done }) ++ "data: not json\n\n";
    var result = try test_consume(alloc, trailing_garbage, test_request(), null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
}

test "gemini interactions consume_stream rejects delta before step.start and out-of-range index" {
    const alloc = std.testing.allocator;
    for ([_]struct { name: []const u8, events: []const []const u8, failure: Error }{
        .{ .name = "not JSON", .events = &.{"not json"}, .failure = error.MalformedInteractionsEvent },
        .{ .name = "a JSON array", .events = &.{"[]"}, .failure = error.InvalidEvent },
        .{ .name = "a step before the interaction", .events = &.{test_text_start}, .failure = error.InvalidEvent },
        .{ .name = "the interaction created twice", .events = &.{ test_created, test_created }, .failure = error.InvalidEvent },
        .{ .name = "a delta before any step", .events = &.{ test_created, test_text_delta }, .failure = error.InvalidEvent },
        .{ .name = "a step that skips an index", .events = &.{ test_created, "{\"event_type\":\"step.start\",\"index\":1,\"step\":{\"type\":\"model_output\"}}" }, .failure = error.InvalidEvent },
        .{ .name = "a delta for a step that never started", .events = &.{ test_created, test_text_start, "{\"event_type\":\"step.delta\",\"index\":1,\"delta\":{\"type\":\"text\",\"text\":\"x\"}}" }, .failure = error.InvalidEvent },
        .{ .name = "a delta after its step stopped", .events = &.{ test_created, test_text_start, test_stop_0, test_text_delta }, .failure = error.InvalidEvent },
        .{ .name = "a text delta in a function call step", .events = &.{ test_created, "{\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"c1\",\"name\":\"read_file\"}}", test_text_delta }, .failure = error.InvalidEvent },
        .{ .name = "the interaction completed twice", .events = &.{ test_created, test_completed, test_completed }, .failure = error.InvalidEvent },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const wire = try test_wire(alloc, case.events);
        defer alloc.free(wire);
        try std.testing.expectError(case.failure, test_consume(alloc, wire, test_tool_request(), null));
    }
}

test "gemini interactions consume_stream ignores keep-alive comments and unknown event types" {
    const alloc = std.testing.allocator;
    const wire =
        ": keep-alive\n\n" ++
        "event: interaction.created\n" ++
        "data: " ++ test_created ++ "\n\n" ++
        ": keep-alive\n\n" ++
        "event: interaction.status_update\n" ++
        "data: {\"event_type\":\"interaction.status_update\",\"status\":\"in_progress\"}\n\n" ++
        "event: future.event\n" ++
        "data: {\"event_type\":\"future.event\",\"x\":1}\n\n" ++
        "data: " ++ test_text_start ++ "\n\n" ++
        "data: " ++ test_text_delta ++ "\n\n" ++
        "data: " ++ test_stop_0 ++ "\n\n" ++
        ": keep-alive\n\n" ++
        "data: " ++ test_completed ++ "\n\n" ++
        "data: [DONE]\n\n";
    var result = try test_consume(alloc, wire, test_request(), null);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("hello", result.completed.completion.content.?);
}

test "gemini interactions consume_stream enforces each limit just over its bound" {
    const alloc = std.testing.allocator;
    const thought_start = "{\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"thought\",\"summary\":[{\"type\":\"text\",\"text\":\"long thought\"}]}}";
    const call_start = "{\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"call_1\",\"name\":\"read_file\",\"arguments\":{}}}";
    const call_delta = "{\"event_type\":\"step.delta\",\"index\":0,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"{\\\"path\\\":\\\"x\\\"}\"}}";
    for ([_]struct { limits: Limits, events: []const []const u8, failure: Error }{
        .{ .limits = .{ .event_bytes = 8 }, .events = &.{test_created}, .failure = error.EventTooLarge },
        .{ .limits = .{ .total_wire_bytes = 8 }, .events = &.{test_created}, .failure = error.StreamTooLarge },
        .{ .limits = .{ .events = 1 }, .events = &.{ test_created, test_text_start }, .failure = error.TooManyEvents },
        .{ .limits = .{ .identity_bytes = 2 }, .events = &.{test_created}, .failure = error.IdentityTooLarge },
        .{ .limits = .{ .content_bytes = 4 }, .events = &.{ test_created, test_text_start, test_text_delta }, .failure = error.ContentTooLarge },
        .{ .limits = .{ .arguments_bytes = 4 }, .events = &.{ test_created, call_start, call_delta }, .failure = error.ArgumentsTooLarge },
        .{ .limits = .{ .tool_calls = 0 }, .events = &.{ test_created, call_start }, .failure = error.TooManyTools },
        .{ .limits = .{ .steps = 0 }, .events = &.{ test_created, test_text_start }, .failure = error.TooManySteps },
        .{ .limits = .{ .reasoning_bytes = 4 }, .events = &.{ test_created, thought_start }, .failure = error.ReplayTooLarge },
        .{ .limits = .{}, .events = &.{text_utils.repeat("[", 65) ++ text_utils.repeat("]", 65)}, .failure = error.JsonTooDeep },
    }) |case| {
        const wire = try test_wire(alloc, case.events);
        defer alloc.free(wire);
        var source = std.Io.Reader.fixed(wire);
        const cancelled = std.atomic.Value(bool).init(false);
        try std.testing.expectError(case.failure, consume_stream(alloc, &source, test_tool_request(), case.limits, null, &cancelled, null));
    }

    const ok_wire = sse_wire(&.{ test_created, test_text_start, test_text_delta, test_stop_0, test_completed, test_done });
    var source = std.Io.Reader.fixed(ok_wire);
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, test_request(), .{ .total_wire_bytes = ok_wire.len, .events = 7, .content_bytes = 5, .steps = 1 }, null, &cancelled, null);
    defer result.deinit(alloc);
}

test "gemini interactions cancellation poisons reducer and stops stream" {
    const alloc = std.testing.allocator;
    var reducer = try Reducer.init(alloc, test_tool_request(), .{});
    defer reducer.deinit();
    try test_accept(&reducer, test_created);
    try test_accept(&reducer, test_text_start);
    try std.testing.expectError(error.Cancelled, reducer.accept(test_text_delta, true));
    try std.testing.expectError(error.StreamClosed, reducer.finish(false));

    var cancelled = std.atomic.Value(bool).init(true);
    const wire = sse_wire(&.{ test_created, test_text_start, test_text_delta, test_stop_0, test_completed, test_done });
    var source = std.Io.Reader.fixed(wire);
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, null, &cancelled, null));

    const Observer = struct {
        flag: *std.atomic.Value(bool),
        count: usize = 0,
        fn emit_event(context: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (event == .content_delta) self.count += 1;
            self.flag.store(true, .seq_cst);
        }
    };
    var observer = Observer{ .flag = &cancelled };
    cancelled.store(false, .seq_cst);
    const twice = sse_wire(&.{ test_created, test_text_start, test_text_delta, test_text_delta, test_stop_0, test_completed, test_done });
    source = std.Io.Reader.fixed(twice);
    try std.testing.expectError(error.Cancelled, consume_stream(alloc, &source, test_request(), .{}, .{ .context = &observer, .emit_fn = Observer.emit_event }, &cancelled, null));
    try std.testing.expectEqual(@as(usize, 1), observer.count);
}

fn test_build_allocations(alloc: Allocator) !void {
    const provider: model_provider.ProviderId = .google;
    const thought_state = "[{\"type\":\"thought\",\"signature\":\"sig-1\",\"summary\":[{\"type\":\"text\",\"text\":\"Inspect.\"}]}]";
    var request = test_tool_request();
    request.tool_choice = .required;
    request.instructions = &.{.{ .role = .system, .content = "be concise" }};
    request.messages = &.{
        .{ .role = .user, .content = "read it" },
        .{
            .role = .assistant,
            .content = "Reading.",
            .tool_calls = &.{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"x\"}" }},
            .provider_replay = .{ .source = .{ .provider = provider, .model = "gemini-4-hydrogen" }, .parts_json = thought_state },
        },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "result", .tool_result_status = .success },
        .{ .role = .user, .content = "continue" },
    };
    const body = try build_request(alloc, request, .{ .provider = provider, .thinking_level = .high });
    defer alloc.free(body);

    var pixels = [_]u8{ 1, 2, 3 };
    const snapshots = [_]image_attachments.VerifiedSnapshot{.{ .bytes = &pixels, .media_type = "image/png" }};
    var structured = test_request();
    structured.tool_choice = .none;
    structured.response_format = .{ .name = "vision_result", .description = "Records.", .schema = .{ .object = .empty } };
    structured.verified_images = &snapshots;
    const structured_body = try build_request(alloc, structured, .{ .provider = provider });
    defer alloc.free(structured_body);
}

test "gemini interactions allocation failures release every partial request" {
    try test_build_allocations(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_build_allocations, .{});
}

fn test_consume_allocations(alloc: Allocator) !void {
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"thought"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_summary","content":{"type":"text","text":"Think"}}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"thought_signature","signature":"sig-1"}}
        ,
        test_stop_0,
        \\{"event_type":"step.start","index":1,"step":{"type":"function_call","id":"call_1","name":"read_file","arguments":{}}}
        ,
        \\{"event_type":"step.delta","index":1,"delta":{"type":"arguments_delta","arguments":"{\"path\":\"x\"}"}}
        ,
        \\{"event_type":"step.stop","index":1}
        ,
        \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"requires_action","usage":{"total_input_tokens":5,"total_output_tokens":3}}}
        ,
        test_done,
    });
    var reply = try test_consume(alloc, wire, test_tool_request(), null);
    defer reply.deinit(alloc);

    const search_wire = test_google_search_wire;
    var search_reply = try test_consume(alloc, search_wire, test_search_request(), null);
    defer search_reply.deinit(alloc);

    const err_wire = sse_wire(&.{
        test_created,
        test_text_start,
        test_text_delta,
        \\{"event_type":"error","error":{"code":"internal_error","message":"oops"}}
        ,
    });
    var failure = try test_consume(alloc, err_wire, test_request(), null);
    defer failure.deinit(alloc);
}

test "gemini interactions allocation failures release every partial reply" {
    try test_consume_allocations(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, test_consume_allocations, .{});
}

/// The most bytes of an input that `fuzzConsumeStream` reads. A saved input past it
/// reads as empty.
const gemini_interactions_stream_buffer_bytes = 8192;

fn fuzzConsumeStream(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [gemini_interactions_stream_buffer_bytes]u8 = undefined;
    const len = smith.slice(&input_buf);
    const bytes = input_buf[0..len];
    var read_buf: [64]u8 = undefined;
    const buf_len: usize = @intCast(smith.valueRangeAtMost(u8, 1, @intCast(read_buf.len)));
    var fixed = std.Io.Reader.fixed(bytes);
    var source = fixed.limited(.unlimited, read_buf[0..buf_len]);
    const cancelled = std.atomic.Value(bool).init(false);
    const alloc = std.testing.allocator;
    const limits: Limits = .{
        .event_bytes = 4096,
        .total_wire_bytes = 8192,
        .events = 64,
        .steps = 16,
        .tool_calls = 8,
        .identity_bytes = 256,
        .arguments_bytes = 4096,
        .content_bytes = 4096,
        .reasoning_bytes = 4096,
    };
    var result = consume_stream(alloc, &source.interface, test_search_request(), limits, null, &cancelled, null) catch return;
    defer result.deinit(alloc);
    switch (result) {
        .completed => |completed| {
            const completion = completed.completion;
            if (completion.content) |text| try std.testing.expect(text.len <= limits.content_bytes);
            if (completion.usage.reasoning_tokens) |reasoning| try std.testing.expect(completion.usage.output_tokens.? >= reasoning);
            if (completion.provider_state_json) |state| {
                var parsed = try parse_replay(alloc, state);
                parsed.deinit();
            }
            for (completion.tool_calls) |call| {
                try std.testing.expect(call.id.len > 0);
                try std.testing.expect(call.name.len > 0);
            }
        },
        .failed => {},
    }
}

test "gemini interactions consume_stream parses or refuses fuzzed SSE bytes cleanly" {
    // Each stream read a byte at a time, 7 bytes at a time, and 64 bytes at a time.
    const tails: []const []const @import("fuzz_seed").Read = &.{ &.{}, &.{.{ .int = 7 }}, &.{.{ .int = 64 }} };
    const seeds = @import("fuzz_seed").slicesThen(.{ "", "data: [DONE]\n\n", "data: {\"event_type\":\"error\"}\n\n", test_google_search_wire }, tails);
    try @import("fuzz_seed").expectSeedsReadWhole({}, fuzzConsumeStream, &seeds);
    try std.testing.fuzz({}, fuzzConsumeStream, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gemini_interactions_stream.*) });
}

test "every saved input of the gemini_interactions_stream fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gemini_interactions_stream, gemini_interactions_stream_buffer_bytes);
}

test "gemini interactions reports complete function_call steps and argument progress once per request before completion" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        alloc: Allocator,
        started: std.ArrayList(u8) = .empty,
        progress: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.started.deinit(self.alloc);
            self.progress.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .tool_started => |tool| self.started.print(self.alloc, "{s}:{s}:{s};", .{ tool.id, tool.name, tool.arguments_json orelse "" }) catch @panic("test oom"),
                .tool_input_progress => |p| self.progress.print(self.alloc, "{s}={s};", .{ p.id, p.arguments }) catch @panic("test oom"),
                else => {},
            }
        }
    };

    const wire = sse_wire(&.{
        test_created,
        // Call 0: complete arguments on step.start.
        "{\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"c1\",\"name\":\"write_file\",\"arguments\":{\"path\":\"a.txt\"}}}",
        "{\"event_type\":\"step.stop\",\"index\":0}",
        // Call 1: empty start followed by partial argument deltas.
        "{\"event_type\":\"step.start\",\"index\":1,\"step\":{\"type\":\"function_call\",\"id\":\"c2\",\"name\":\"read_file\"}}",
        "{\"event_type\":\"step.delta\",\"index\":1,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"{\\\"path\\\":\"}}",
        "{\"event_type\":\"step.delta\",\"index\":1,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"\\\"b.txt\\\"}\"}}",
        "{\"event_type\":\"step.stop\",\"index\":1}",
        // Call 2: repeated id gets distinct fx id.
        "{\"event_type\":\"step.start\",\"index\":2,\"step\":{\"type\":\"function_call\",\"id\":\"c1\",\"name\":\"grep_files\",\"arguments\":{\"pattern\":\"x\"}}}",
        "{\"event_type\":\"step.stop\",\"index\":2}",
        "{\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_1\",\"status\":\"requires_action\"}}",
        test_done,
    });

    var sink: Sink = .{ .alloc = alloc };
    defer sink.deinit();
    var source = std.Io.Reader.fixed(wire);
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, test_tool_request(), .{}, .{ .context = &sink, .emit_fn = Sink.emit }, &cancelled, null);
    defer result.deinit(alloc);

    try std.testing.expectEqualStrings(
        "c1:write_file:{\"path\":\"a.txt\"};c2:read_file:;fx_call_1:grep_files:{\"pattern\":\"x\"};",
        sink.started.items,
    );
    try std.testing.expectEqualStrings(
        "c2={\"path\":;c2={\"path\":\"b.txt\"};",
        sink.progress.items,
    );

    // Empty tool name never emits a guessed start before finish rejects it.
    var empty_sink: Sink = .{ .alloc = alloc };
    defer empty_sink.deinit();
    const empty_wire = sse_wire(&.{
        test_created,
        "{\"event_type\":\"step.start\",\"index\":0,\"step\":{\"type\":\"function_call\",\"id\":\"c0\",\"name\":\"\"}}",
        "{\"event_type\":\"step.stop\",\"index\":0}",
        "{\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"int_1\",\"status\":\"requires_action\"}}",
        test_done,
    });
    var empty_source = std.Io.Reader.fixed(empty_wire);
    try std.testing.expectError(error.InvalidToolName, consume_stream(alloc, &empty_source, test_tool_request(), .{}, .{ .context = &empty_sink, .emit_fn = Sink.emit }, &cancelled, null));
    try std.testing.expectEqualStrings("", empty_sink.started.items);
}

fn mockGoogleSearchDecode(_: @import("../core/tooling/tool_dispatch.zig").DispatchContext, _: []const u8) @import("../core/tooling/tool_dispatch.zig").DispatchError!@import("../core/tooling/tool_dispatch.zig").DecodeResult {
    unreachable;
}

fn mockGoogleSearchCall(_: @import("../core/tooling/tool_dispatch.zig").DispatchContext, _: @import("../core/tooling/tool_dispatch.zig").ToolInput) @import("../core/tooling/tool_dispatch.zig").DispatchError!@import("../core/tooling/tool_dispatch.zig").ToolResult {
    unreachable;
}

fn mockGoogleSearchReadsOnly(_: @import("../core/tooling/tool_dispatch.zig").ToolInput) bool {
    return true;
}

fn mockGoogleSearchIrreversible(_: @import("../core/tooling/tool_dispatch.zig").ToolInput) bool {
    return false;
}

const test_web_search_registry_tools = [_]@import("../core/tooling/tool_dispatch.zig").Tool{
    .{
        .name = "web_search",
        .description = "Search the web.",
        .model_schema = .{ .name = "web_search", .description = "Search the web." },
        .provider_executed = true,
        .executor_kind = .web_search,
        .decode = mockGoogleSearchDecode,
        .call = mockGoogleSearchCall,
        .reads_only_fn = mockGoogleSearchReadsOnly,
        .irreversible_fn = mockGoogleSearchIrreversible,
    },
    .{
        .name = "vision",
        .description = "Inspect an image.",
        .model_schema = .{ .name = "vision", .description = "Inspect an image." },
        .decode = mockGoogleSearchDecode,
        .call = mockGoogleSearchCall,
        .reads_only_fn = mockGoogleSearchReadsOnly,
        .irreversible_fn = mockGoogleSearchIrreversible,
    },
};

fn test_search_request() stream_provider.RequestData {
    var request = test_request();
    request.tools = .{
        .registry = .{ .tools = &test_web_search_registry_tools },
        .advertised_names = &.{ "read_file", "shell", "web_search" },
        .advertised_functions = &test_functions,
    };
    return request;
}

const test_google_search_wire = sse_wire(&.{
    test_created,
    \\{"event_type":"step.start","index":0,"step":{"type":"google_search_call","id":"call_gs_1","search_type":"web_search"}}
    ,
    \\{"event_type":"step.delta","index":0,"delta":{"type":"google_search_call","arguments":{"queries":["zig releases","latest zig"]},"signature":"sig-1"}}
    ,
    test_stop_0,
    \\{"event_type":"step.start","index":1,"step":{"type":"google_search_result","call_id":"call_gs_1"}}
    ,
    \\{"event_type":"step.delta","index":1,"delta":{"type":"google_search_result","result":[{"search_suggestions":"<style>.chip{}</style>"}],"signature":"sig-2"}}
    ,
    \\{"event_type":"step.stop","index":1}
    ,
    \\{"event_type":"step.start","index":2,"step":{"type":"model_output"}}
    ,
    \\{"event_type":"step.delta","index":2,"delta":{"type":"text","text":"Zig 0.17.1."}}
    ,
    \\{"event_type":"step.stop","index":2}
    ,
    test_completed,
    test_done,
});

test "gemini interactions advertises google_search alongside function tools and respects tool_choice and vision_mode" {
    const alloc = std.testing.allocator;
    var request = test_request();
    request.tools = .{
        .registry = .{ .tools = &test_web_search_registry_tools },
        .advertised_names = &.{ "read_file", "web_search" },
        .advertised_functions = test_functions[0..1],
    };

    var combined = try build_parsed(alloc, request, .{ .provider = .google });
    defer combined.deinit();
    const tools = combined.parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), tools.len);
    try std.testing.expectEqualStrings("function", tools[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("read_file", tools[0].object.get("name").?.string);
    try expect_keys(tools[1].object, &.{"type"});
    try std.testing.expectEqualStrings("google_search", tools[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("auto", combined.parsed.value.object.get("generation_config").?.object.get("tool_choice").?.string);

    // vision_mode = .required omits google_search.
    var vision_req = request;
    vision_req.vision_mode = .required;
    var vision_only = try build_parsed(alloc, vision_req, .{ .provider = .google });
    defer vision_only.deinit();
    const vision_tools = vision_only.parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), vision_tools.len);
    try std.testing.expectEqualStrings("function", vision_tools[0].object.get("type").?.string);

    // google_search alone satisfies tool_choice = .required.
    request.tools = .{
        .registry = .{ .tools = &test_web_search_registry_tools },
        .advertised_names = &.{"web_search"},
    };
    request.tool_choice = .required;
    var search_only = try build_parsed(alloc, request, .{ .provider = .google });
    defer search_only.deinit();
    const only_tools = search_only.parsed.value.object.get("tools").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), only_tools.len);
    try std.testing.expectEqualStrings("google_search", only_tools[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("any", search_only.parsed.value.object.get("generation_config").?.object.get("tool_choice").?.string);

    // tool_choice = .none omits google_search.
    request.tool_choice = .none;
    var no_tools = try build_parsed(alloc, request, .{ .provider = .google });
    defer no_tools.deinit();
    try std.testing.expect(no_tools.parsed.value.object.get("tools") == null);
}

test "gemini interactions skips provider_executed tool calls and results on stateless replay" {
    const alloc = std.testing.allocator;
    const provider: model_provider.ProviderId = .google;
    const thought_state = "[{\"type\":\"thought\",\"signature\":\"sig-1\",\"summary\":[{\"type\":\"text\",\"text\":\"Verified.\"}]}]";
    const replay: types.ProviderReplay = .{ .source = .{ .provider = provider, .model = "gemini-4-hydrogen" }, .parts_json = thought_state };

    const provider_only = [_]types.ToolCall{.{
        .id = "gs_1",
        .name = "google_search",
        .arguments_json = "{\"queries\":[\"zig\"]}",
        .provider_result = "{\"status\":\"completed\"}",
        .provenance = .provider_executed,
    }};
    const mixed = [_]types.ToolCall{
        provider_only[0],
        .{ .id = "call_read_1", .name = "read_file", .arguments_json = "{\"path\":\"a.zig\"}" },
    };
    try std.testing.expect(try project_replay(alloc, replay, &provider_only, false, true) == null);
    try std.testing.expect((try project_replay(alloc, replay, &.{}, true, false)).?.parts_json.ptr == thought_state.ptr);
    try std.testing.expect((try project_replay(alloc, replay, &mixed, false, true)).?.parts_json.ptr == thought_state.ptr);

    var request = test_tool_request();
    request.messages = &.{
        .{ .role = .user, .content = "search and read" },
        .{ .role = .assistant, .tool_calls = &mixed, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "gs_1", .tool_name = "google_search", .content = "{\"status\":\"completed\"}", .tool_result_status = .success },
        .{ .role = .tool, .tool_call_id = "call_read_1", .tool_name = "read_file", .content = "const x = 1;", .tool_result_status = .success },
    };
    var body = try build_parsed(alloc, request, .{ .provider = provider });
    defer body.deinit();
    const steps = body.parsed.value.object.get("input").?.array.items;
    const want = [_][]const u8{ "user_input", "thought", "function_call", "function_result" };
    try std.testing.expectEqual(want.len, steps.len);
    for (want, steps) |kind, step| try std.testing.expectEqualStrings(kind, step.object.get("type").?.string);
    try std.testing.expectEqualStrings("call_read_1", steps[2].object.get("id").?.string);
    try std.testing.expectEqualStrings("call_read_1", steps[3].object.get("call_id").?.string);
}

test "gemini interactions consume_stream reduces google_search_call and google_search_result and rejects unadvertised searches" {
    const alloc = std.testing.allocator;
    const Sink = struct {
        alloc: Allocator,
        started: std.ArrayList(u8) = .empty,
        results: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            self.started.deinit(self.alloc);
            self.results.deinit(self.alloc);
        }

        fn emit(raw: *anyopaque, event: stream_provider.Event) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            switch (event) {
                .tool_started => |tool| self.started.print(self.alloc, "{s}:{s}:{s}:{s};", .{
                    tool.id,
                    tool.name,
                    tool.arguments_json orelse "",
                    if (tool.early_request) "early" else "direct",
                }) catch @panic("test oom"),
                .provider_tool_result => |call| self.results.print(self.alloc, "{s}:{s}:{s};", .{
                    call.id,
                    call.name,
                    call.provider_result orelse "",
                }) catch @panic("test oom"),
                else => {},
            }
        }
    };

    // Unadvertised google_search_call fails closed.
    try std.testing.expectError(error.UnexpectedToolCall, test_consume(alloc, test_google_search_wire, test_tool_request(), null));

    var sink: Sink = .{ .alloc = alloc };
    defer sink.deinit();
    var source = std.Io.Reader.fixed(test_google_search_wire);
    const cancelled = std.atomic.Value(bool).init(false);
    var result = try consume_stream(alloc, &source, test_search_request(), .{}, .{ .context = &sink, .emit_fn = Sink.emit }, &cancelled, null);
    defer result.deinit(alloc);

    const completion = result.completed.completion;
    try std.testing.expectEqual(types.ProviderFinishReason.stop, completion.finish_reason.?);
    try std.testing.expectEqualStrings("Zig 0.17.1.", completion.content.?);
    try std.testing.expectEqual(@as(usize, 1), completion.tool_calls.len);
    const call = completion.tool_calls[0];
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, call.provenance);
    try std.testing.expectEqualStrings("call_gs_1", call.id);
    try std.testing.expectEqualStrings("google_search", call.name);
    try std.testing.expectEqualStrings("{\"queries\":[\"zig releases\",\"latest zig\"]}", call.arguments_json);
    try std.testing.expectEqualStrings("{\"status\":\"completed\"}", call.provider_result.?);
    try std.testing.expectEqualStrings(
        "call_gs_1:google_search:{\"queries\":[\"zig releases\",\"latest zig\"]}:early;",
        sink.started.items,
    );
    try std.testing.expectEqualStrings(
        "call_gs_1:google_search:{\"status\":\"completed\"};",
        sink.results.items,
    );
}

test "gemini interactions consume_stream handles multi-search, error results, and mixed function_call on requires_action" {
    const alloc = std.testing.allocator;
    const wire = sse_wire(&.{
        test_created,
        \\{"event_type":"step.start","index":0,"step":{"type":"google_search_call","id":"call_gs_1","search_type":"web_search"}}
        ,
        \\{"event_type":"step.delta","index":0,"delta":{"type":"google_search_call","arguments":{"queries":["first query"]}}}
        ,
        test_stop_0,
        \\{"event_type":"step.start","index":1,"step":{"type":"google_search_result","call_id":"call_gs_1"}}
        ,
        \\{"event_type":"step.delta","index":1,"delta":{"type":"google_search_result","is_error":true,"result":[]}}
        ,
        \\{"event_type":"step.stop","index":1}
        ,
        \\{"event_type":"step.start","index":2,"step":{"type":"google_search_call","id":"call_gs_2","search_type":"web_search"}}
        ,
        \\{"event_type":"step.delta","index":2,"delta":{"type":"google_search_call","arguments":{"queries":["second query"]}}}
        ,
        \\{"event_type":"step.stop","index":2}
        ,
        \\{"event_type":"step.start","index":3,"step":{"type":"google_search_result","call_id":"call_gs_2"}}
        ,
        \\{"event_type":"step.stop","index":3}
        ,
        \\{"event_type":"step.start","index":4,"step":{"type":"function_call","id":"call_read_1","name":"read_file","arguments":{}}}
        ,
        \\{"event_type":"step.delta","index":4,"delta":{"type":"arguments_delta","arguments":"{\"path\":\"a.zig\"}"}}
        ,
        \\{"event_type":"step.stop","index":4}
        ,
        \\{"event_type":"interaction.completed","interaction":{"id":"int_1","status":"requires_action"}}
        ,
        test_done,
    });
    var result = try test_consume(alloc, wire, test_search_request(), null);
    defer result.deinit(alloc);
    const completion = result.completed.completion;
    try std.testing.expectEqual(types.ProviderFinishReason.tool_calls, completion.finish_reason.?);
    try std.testing.expectEqual(@as(usize, 3), completion.tool_calls.len);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, completion.tool_calls[0].provenance);
    try std.testing.expect(@import("../core/tooling/tool_result_errors.zig").isToolOutputError(completion.tool_calls[0].provider_result.?));
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, completion.tool_calls[1].provenance);
    try std.testing.expectEqualStrings("{\"status\":\"completed\"}", completion.tool_calls[1].provider_result.?);
    try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, completion.tool_calls[2].provenance);
    try std.testing.expectEqualStrings("read_file", completion.tool_calls[2].name);
}
