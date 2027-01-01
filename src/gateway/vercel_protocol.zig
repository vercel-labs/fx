const std = @import("std");
const builtin = @import("builtin");
const collections = @import("../core/shared/collections.zig");
const fmt_rt = @import("../core/shared/fmt_rt.zig");
const gateway_error_format = @import("../core/shared/gateway_error_format.zig");
const json_depth = @import("../core/shared/json_depth.zig");
const text_utils = @import("../core/shared/text_utils.zig");
const testing_allocator = @import("../core/shared/testing_allocator.zig");
const stream_provider = @import("../core/agent/stream_provider.zig");
const image_attachments = @import("../core/images/image_attachments.zig");
const io_mod = @import("../core/shared/io.zig");
const model_capabilities = @import("../core/config/model_capabilities.zig");
const tool_result_errors = @import("../core/tooling/tool_result_errors.zig");
const types = @import("../core/shared/types.zig");
const tool_call_ids = @import("tool_call_ids.zig");
const vercel_model_policy = @import("vercel_model_policy.zig");

const ChatRole = types.ChatRole;
const ChatMessage = types.ChatMessage;
const ToolCall = types.ToolCall;

pub const StructuredResponseFormat = stream_provider.StructuredResponseFormat;

const pending_tool_review_result_text = "Tool call has not executed; it is pending permission review.";

// GatewayReplayBuilder adds one outer array wrapper over the depth-64 SSE event.
const max_replay_depth = json_depth.max_depth + 1;

/// Marks a system message as the end of a cacheable prefix. AI Gateway passes
/// it to the provider alongside its own `caching: "auto"` markers; Anthropic
/// accepts at most four markers per request, and fx adds at most two.
const anthropic_cache_breakpoint = ",\"providerOptions\":{\"anthropic\":{\"cacheControl\":{\"type\":\"ephemeral\"}}}";

/// The same mark for OpenAI GPT-5.6 and later: an explicit breakpoint beside
/// the implicit one. A request makes at most four cache writes, the implicit
/// breakpoint takes one, and fx adds at most two.
const openai_cache_breakpoint = ",\"providerOptions\":{\"openai\":{\"promptCacheBreakpoint\":{\"mode\":\"explicit\"}}}";

/// The same mark for Amazon Nova, as a Bedrock cache point. Nova caches only
/// behind an explicit point: its implicit caching is not billed or reported as
/// cache reads. A request takes at most four, and fx adds at most two.
const bedrock_cache_breakpoint = ",\"providerOptions\":{\"bedrock\":{\"cachePoint\":{\"type\":\"default\"}}}";

fn roleName(role: ChatRole) []const u8 {
    return switch (role) {
        .system => "system",
        .user => "user",
        .assistant => "assistant",
        .tool => "tool",
    };
}

pub fn buildGatewayRequestBodyWithOptionsAndOutputLimit(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    tool_choice: types.ToolChoice,
    max_output_tokens: ?u32,
) ![]u8 {
    return buildGatewayRequestBodyWithSettings(
        alloc,
        tools_json,
        messages,
        options,
        tool_choice.label(),
        max_output_tokens,
    );
}

pub fn buildGatewayRequestBodyWithOptionsAndBudget(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    tool_choice: types.ToolChoice,
    max_output_tokens: ?u32,
    budget: BuildBudget,
) ![]u8 {
    try validateToolMessageHistory(alloc, messages);
    return buildGatewayRequestBodyValidated(
        alloc,
        tools_json,
        messages,
        options,
        tool_choice.label(),
        max_output_tokens,
        budget,
        null,
        null,
    );
}

pub fn buildGatewayRequestBodyWithVerifiedImagesAndBudget(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    verified_images: []const image_attachments.VerifiedSnapshot,
    options: model_capabilities.ResolvedProviderOptions,
    tool_choice: types.ToolChoice,
    response_format: StructuredResponseFormat,
    budget: BuildBudget,
) ![]u8 {
    if (messages.len == 0 or messages[messages.len - 1].role != .user) {
        return error.InvalidGatewayHistory;
    }
    if (messages[messages.len - 1].images.len != 0) {
        return error.InvalidGatewayHistory;
    }
    try validateToolMessageHistory(alloc, messages);
    return buildGatewayRequestBodyValidated(
        alloc,
        tools_json,
        messages,
        options,
        tool_choice.label(),
        null,
        budget,
        response_format,
        .{
            .message_index = messages.len - 1,
            .images = verified_images,
        },
    );
}

pub fn buildGatewayRequiredToolRequestBodyWithOptionsAndOutputLimit(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    max_output_tokens: ?u32,
) ![]u8 {
    return buildGatewayRequestBodyWithSettings(
        alloc,
        tools_json,
        messages,
        options,
        "required",
        max_output_tokens,
    );
}

pub fn buildGatewayRequiredToolRequestBodyWithOptionsAndBudget(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    max_output_tokens: ?u32,
    budget: BuildBudget,
) ![]u8 {
    try validateToolMessageHistory(alloc, messages);
    return buildGatewayRequestBodyValidated(
        alloc,
        tools_json,
        messages,
        options,
        "required",
        max_output_tokens,
        budget,
        null,
        null,
    );
}

/// `follow_up` holds the reviewer's own read turns. They follow the placeholder
/// results for the pending call, and the whole history must still validate.
pub fn buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    instructions: []const ChatMessage,
    messages: []const ChatMessage,
    follow_up: []const ChatMessage,
    target_call_id: []const u8,
    options: model_capabilities.ResolvedProviderOptions,
    max_output_tokens: u32,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]u8 {
    const budget = BuildBudget{ .deadline = deadline, .cancel_flag = cancel_flag };
    stream_provider.validate_prompt_lanes(instructions, messages) catch
        return error.InvalidGatewayHistory;
    const expanded = try expandPendingToolReviewMessages(
        alloc,
        messages,
        target_call_id,
        deadline,
        cancel_flag,
    );
    defer alloc.free(expanded);

    const expanded_end = try std.math.add(usize, instructions.len, expanded.len);
    const prompt_len = try std.math.add(usize, expanded_end, follow_up.len);
    const prompt = try alloc.alloc(ChatMessage, prompt_len);
    defer alloc.free(prompt);
    @memcpy(prompt[0..instructions.len], instructions);
    @memcpy(prompt[instructions.len..expanded_end], expanded);
    @memcpy(prompt[expanded_end..], follow_up);
    try validateToolMessageHistory(alloc, prompt);

    return buildGatewayRequestBodyValidated(
        alloc,
        tools_json,
        prompt,
        options,
        "required",
        max_output_tokens,
        budget,
        null,
        null,
    );
}

/// Returns an owned message slice that closes the pending tool call. Message
/// contents remain borrowed from `messages`.
pub fn expandPendingToolReviewMessages(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]ChatMessage {
    const budget = BuildBudget{ .deadline = deadline, .cancel_flag = cancel_flag };
    try budget.check();
    try validatePendingToolReviewMessages(alloc, messages, target_call_id, budget);
    try budget.check();

    const pending_index = messages.len - 1;
    const pending = messages[pending_index];
    const expanded_len = try std.math.add(usize, messages.len, pending.tool_calls.len);
    const expanded = try alloc.alloc(ChatMessage, expanded_len);
    errdefer alloc.free(expanded);

    @memcpy(expanded[0..messages.len], messages);
    for (pending.tool_calls, 0..) |call, i| {
        try budget.check();
        expanded[messages.len + i] = .{
            .role = .tool,
            .content = pending_tool_review_result_text,
            .tool_call_id = call.id,
            .tool_name = call.name,
        };
    }
    try budget.check();
    try validateToolMessageHistory(alloc, expanded);
    try budget.check();
    return expanded;
}

/// Returns the review messages without the pending assistant call, after the
/// checks `expandPendingToolReviewMessages` runs. The result borrows
/// `messages`. The exact action and its call ID still reach the reviewer as
/// text in the user message.
pub fn pendingToolReviewContext(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    target_call_id: []const u8,
    deadline: std.Io.Clock.Timestamp,
    cancel_flag: *std.atomic.Value(bool),
) ![]const ChatMessage {
    const budget = BuildBudget{ .deadline = deadline, .cancel_flag = cancel_flag };
    try validatePendingToolReviewMessages(alloc, messages, target_call_id, budget);
    try budget.check();
    return messages[0 .. messages.len - 1];
}

fn buildGatewayRequestBodyWithSettings(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    tool_choice: []const u8,
    max_output_tokens: ?u32,
) ![]u8 {
    try validateToolMessageHistory(alloc, messages);
    return buildGatewayRequestBodyValidated(
        alloc,
        tools_json,
        messages,
        options,
        tool_choice,
        max_output_tokens,
        null,
        null,
        null,
    );
}

pub const BuildBudget = struct {
    deadline: ?std.Io.Clock.Timestamp = null,
    cancel_flag: ?*std.atomic.Value(bool) = null,

    pub fn check(self: BuildBudget) error{ Cancelled, TimedOut }!void {
        if (self.cancel_flag) |flag| {
            if (flag.load(.seq_cst)) return error.Cancelled;
        }
        if (self.deadline) |deadline| {
            const now = std.Io.Clock.Timestamp.now(io_mod.getIo(), deadline.clock);
            if (now.raw.nanoseconds >= deadline.raw.nanoseconds) return error.TimedOut;
        }
    }
};

/// Writes the leading system messages as one, in order and joined by a blank
/// line, for a model that takes a single system message. Returns how many
/// messages it wrote, 0 when the prompt starts with another role. Such a model
/// takes no cache markers, so none is lost.
fn writeJoinedLeadingSystem(alloc: std.mem.Allocator, writer: *std.Io.Writer, messages: []const ChatMessage) !usize {
    var end: usize = 0;
    while (end < messages.len and messages[end].role == .system and !messages[end].context_note) end += 1;
    if (end == 0) return 0;
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(alloc);
    for (messages[0..end]) |message| {
        const content = message.content orelse continue;
        if (content.len > 0) try parts.append(alloc, content);
    }
    const joined = try std.mem.join(alloc, "\n\n", parts.items);
    defer alloc.free(joined);
    try writer.writeAll("{\"role\":\"system\",\"content\":");
    try text_utils.writeJsonCompact(joined, writer);
    try writer.writeByte('}');
    return end;
}

/// OpenAI refuses an on-demand compaction request whose output limit is set
/// below this: "'compaction_trigger' requires 'max_output_tokens' to be at
/// least 20000 when specified" (AI Gateway, December 2026). A refused
/// request costs the session its provider block.
const openai_compaction_min_output_tokens: u32 = 20_000;

fn buildGatewayRequestBodyValidated(
    alloc: std.mem.Allocator,
    tools_json: []const u8,
    messages: []const ChatMessage,
    options: model_capabilities.ResolvedProviderOptions,
    tool_choice: []const u8,
    max_output_tokens: ?u32,
    budget: ?BuildBudget,
    response_format: ?StructuredResponseFormat,
    verified_image_override: ?VerifiedImageOverride,
) ![]u8 {
    if (budget) |active| try active.check();
    var saw_conversation = false;
    for (messages) |message| {
        if (message.role == .system) {
            // Only a context note follows the conversation's start (D93).
            if (saw_conversation and !message.context_note) return error.InvalidGatewayHistory;
        } else {
            saw_conversation = true;
        }
    }

    var ids = try tool_call_ids.Projection.init(alloc, messages);
    defer ids.deinit(alloc);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try out.writer.writeAll("{\"prompt\":[");
    var i: usize = 0;
    if (options.single_system_message) i = try writeJoinedLeadingSystem(alloc, &out.writer, messages);
    var wrote_prompt = i > 0;
    while (i < messages.len) {
        const message = messages[i];
        if (budget) |active| try active.check();
        // Each turn decided its update once, from saved data, so every
        // request prints it the same way; a value the model does not list is
        // left out, as the turn-start decision leaves it out
        // (`model_capabilities.EffortUpdates.sends`).
        if (options.effort_updates) |*updates| if (message.effort_update) |*update| {
            if (updates.sends(update.*)) {
                if (wrote_prompt) try out.writer.writeByte(',');
                try writeEffortUpdate(&out.writer, update);
                wrote_prompt = true;
            }
        };
        if (message.role == .assistant) if (message.provider_replay) |replay| {
            const results = tool_result_prefix(messages[i + 1 ..]);
            if (!options.tool_history_as_text or (message.tool_calls.len == 0 and results.len == 0)) {
                const scratch = if (builtin.is_test) alloc else std.heap.c_allocator;
                const text_openai = vercel_model_policy.openAITextMetadataForSend(replay.source.model, options);
                try writeReplayMessages(scratch, &out.writer, message, replay, results, &ids, budget, text_openai, &wrote_prompt);
                i += 1 + results.len;
                continue;
            }
        };
        if (message.role == .assistant and (message.content == null or message.content.?.len == 0) and message.tool_calls.len == 0) {
            if (message.replay_fallback) |text| if (text.len > 0) try writeReplayFallback(&out.writer, text, &wrote_prompt);
            i += 1;
            continue;
        }
        if (wrote_prompt) try out.writer.writeByte(',');
        if (message.role == .tool) {
            const results = tool_result_prefix(messages[i..]);
            if (options.tool_history_as_text)
                try writeToolResultsAsText(alloc, &out.writer, results, budget)
            else
                try write_tool_result_group(alloc, &out.writer, results, budget, &ids);
            wrote_prompt = true;
            i += results.len;
            if (budget) |active| try active.check();
            continue;
        }
        const verified_images = if (verified_image_override) |override|
            if (override.message_index == i) override.images else null
        else
            null;
        const calls_as_text = options.tool_history_as_text and message.role == .assistant and message.tool_calls.len > 0;
        const calls_text = if (calls_as_text) try toolCallsAsText(alloc, message) else null;
        defer if (calls_text) |text| alloc.free(text);
        var sent = message;
        if (calls_text) |text| {
            sent.content = text;
            sent.tool_calls = &.{};
        }
        try writeChatMessageJsonInner(
            std.heap.c_allocator,
            &out.writer,
            sent,
            budget,
            verified_images,
            &ids,
            // A marker belongs only to a request that asks for caching
            // (Gateway auto caching or explicit prefix-only caching); helpers
            // on provider defaults send none. A context note never carries one.
            if ((options.prompt_caching or options.explicit_prefix_caching) and !message.context_note) options.cache_markers else .none,
        );
        wrote_prompt = true;
        if (budget) |active| try active.check();
        i += 1;
    }
    try out.writer.writeAll("],\"tools\":");
    try out.writer.writeAll(tools_json);
    try out.writer.writeAll(",\"toolChoice\":{\"type\":");
    try text_utils.writeJsonCompact(tool_choice, &out.writer);
    try out.writer.writeByte('}');

    if (response_format) |format| {
        try writeStructuredResponseFormat(&out.writer, format);
    }

    if (max_output_tokens) |value| {
        const sent = if (options.compaction == .openai) @max(value, openai_compaction_min_output_tokens) else value;
        try fmt_rt.print(&out.writer, ",\"maxOutputTokens\":{d}", .{sent});
    }

    if (options.reasoning) |*reasoning| if (reasoning.gatewayValue()) |value| {
        try out.writer.writeAll(",\"reasoning\":");
        try text_utils.writeJsonCompact(value, &out.writer);
    };
    try writeProviderOptions(&out.writer, options);

    try out.writer.writeByte('}');
    if (budget) |active| try active.check();
    return try out.toOwnedSlice();
}

/// An effort change as the AI SDK takes it without touching the cached
/// prefix: an empty system message with no cache marker, right before the
/// turn's own message. Two are never adjacent: each precedes a user message.
fn writeEffortUpdate(writer: *std.Io.Writer, effort: *const types.ReasoningEffort) !void {
    try writer.writeAll("{\"role\":\"system\",\"content\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEffortUpdate\":");
    try text_utils.writeJsonCompact(effort.label(), writer);
    try writer.writeAll("}}}");
}

/// Returns a new request body with the provider-visible user agent added.
/// The caller retains ownership of `body` and owns the returned slice.
pub fn withRequestUserAgent(
    alloc: std.mem.Allocator,
    body: []const u8,
    user_agent: []const u8,
) ![]u8 {
    if (body.len == 0 or body[body.len - 1] != '}') return error.InvalidGatewayRequestBody;

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try out.writer.writeAll(body[0 .. body.len - 1]);
    try out.writer.writeAll(",\"headers\":{\"user-agent\":");
    try text_utils.writeJsonCompact(user_agent, &out.writer);
    try out.writer.writeAll("}}");
    return try out.toOwnedSlice();
}

fn writeStructuredResponseFormat(
    writer: *std.Io.Writer,
    format: StructuredResponseFormat,
) !void {
    if (format.schema != .object) return error.InvalidStructuredResponseSchema;

    try writer.writeAll(",\"responseFormat\":{\"type\":\"json\",\"name\":");
    try text_utils.writeJsonCompact(format.name, writer);
    try writer.writeAll(",\"description\":");
    try text_utils.writeJsonCompact(format.description, writer);
    try writer.writeAll(",\"schema\":");
    try text_utils.writeJsonCompact(format.schema, writer);
    try writer.writeByte('}');
}

const VerifiedImageOverride = struct {
    message_index: usize,
    images: []const image_attachments.VerifiedSnapshot,
};

fn validatePendingToolReviewMessages(
    alloc: std.mem.Allocator,
    messages: []const ChatMessage,
    target_call_id: []const u8,
    budget: BuildBudget,
) !void {
    try budget.check();
    if (messages.len < 1 or target_call_id.len == 0) return error.InvalidGatewayHistory;
    const pending = messages[messages.len - 1];
    if (pending.role != .assistant or pending.tool_calls.len == 0) return error.InvalidGatewayHistory;
    try validateToolMessageHistory(alloc, messages[0 .. messages.len - 1]);
    try budget.check();
    var index = try validateAssistantToolCalls(alloc, pending.tool_calls);
    defer index.deinit(alloc);
    try budget.check();

    var target_matches: usize = 0;
    for (pending.tool_calls) |call| {
        try budget.check();
        if (std.mem.eql(u8, call.id, target_call_id)) target_matches += 1;
    }
    if (target_matches != 1) return error.InvalidGatewayHistory;
}

fn writeProviderOptions(writer: *std.Io.Writer, options: model_capabilities.ResolvedProviderOptions) !void {
    const routing = options.provider_order.len > 0;
    const target = vercel_model_policy.gatewayProviderTarget(options);
    if (options.ultrafast and options.provider_strict and routing) {
        var allows_openai = false;
        for (options.provider_order) |provider| {
            if (std.mem.eql(u8, provider, "openai")) allows_openai = true;
        }
        if (!allows_openai) return error.UltrafastProviderRestricted;
    }
    const gateway_options = options.fast or options.ultrafast or options.prompt_caching or routing;
    const openai_compaction = options.compaction == .openai;
    const anthropic_compaction = options.compaction == .anthropic;
    const anthropic_options = anthropic_compaction or options.progress_updates;
    const openai_explicit_cache = options.explicit_prefix_caching and options.cache_markers == .openai;
    const openai_options = options.ultrafast or openai_explicit_cache or openai_compaction or options.omit_reasoning_summary;
    if (!gateway_options and !openai_options and !anthropic_options and options.parallel_tool_calls == null and !options.omit_gemini_thoughts) return;

    try writer.writeAll(",\"providerOptions\":{");
    if (gateway_options) {
        try writer.writeAll("\"gateway\":{");
        var needs_comma = false;
        if (options.fast and !options.ultrafast) {
            try writer.writeAll("\"speed\":\"fast\"");
            needs_comma = true;
        }
        if (options.prompt_caching) {
            if (needs_comma) try writer.writeByte(',');
            try writer.writeAll("\"caching\":\"auto\"");
            needs_comma = true;
        }
        if (target == .only_openai) {
            if (needs_comma) try writer.writeByte(',');
            try writer.writeAll("\"only\":[\"openai\"]");
        } else if (routing) {
            if (needs_comma) try writer.writeByte(',');
            try writer.writeAll(if (target == .unrestricted) "\"order\":[" else "\"only\":[");
            for (options.provider_order, 0..) |slug, index| {
                if (index > 0) try writer.writeByte(',');
                try text_utils.writeJsonCompact(slug, writer);
            }
            try writer.writeByte(']');
        }
        try writer.writeByte('}');
    }
    if (openai_options) {
        if (gateway_options) try writer.writeByte(',');
        try writer.writeAll("\"openai\":{");
        if (options.ultrafast) try writer.writeAll("\"serviceTier\":\"ultrafast\"");
        if (openai_explicit_cache) {
            if (options.ultrafast) try writer.writeByte(',');
            try writer.writeAll("\"promptCacheOptions\":{\"mode\":\"explicit\"}");
        }
        if (openai_compaction) {
            if (options.ultrafast or openai_explicit_cache) try writer.writeByte(',');
            try writer.writeAll("\"compactionTrigger\":true");
        }
        if (options.omit_reasoning_summary) {
            if (options.ultrafast or openai_explicit_cache or openai_compaction) try writer.writeByte(',');
            try writer.writeAll("\"reasoningSummary\":null");
        }
        try writer.writeByte('}');
    }
    if (anthropic_options) {
        if (gateway_options or openai_options) try writer.writeByte(',');
        try writer.writeAll("\"anthropic\":{");
        if (anthropic_compaction) try writer.writeAll("\"compaction\":{\"type\":\"summarize\"}");
        if (options.progress_updates) {
            if (anthropic_compaction) try writer.writeByte(',');
            try writer.writeAll("\"thinking\":{\"type\":\"adaptive\",\"display\":\"updates\"}");
        }
        try writer.writeByte('}');
    }
    if (options.parallel_tool_calls) |parallel_tool_calls| {
        if (gateway_options or openai_options or anthropic_options) try writer.writeByte(',');
        try writer.writeAll("\"xai\":{\"parallelToolCalls\":");
        try writer.writeAll(if (parallel_tool_calls) "true" else "false");
        try writer.writeByte('}');
    }
    if (options.omit_gemini_thoughts) {
        if (gateway_options or openai_options or anthropic_options or options.parallel_tool_calls != null) try writer.writeByte(',');
        try writer.writeAll("\"google\":{\"thinkingConfig\":{\"includeThoughts\":false}}");
    }
    try writer.writeByte('}');
}

test "a compaction request asks the provider for its own compaction block" {
    var anthropic: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer anthropic.deinit();
    try writeProviderOptions(&anthropic.writer, .{ .compaction = .anthropic });
    try std.testing.expectEqualStrings(",\"providerOptions\":{\"anthropic\":{\"compaction\":{\"type\":\"summarize\"}}}", anthropic.written());

    var openai: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer openai.deinit();
    try writeProviderOptions(&openai.writer, .{ .compaction = .openai, .explicit_prefix_caching = true, .cache_markers = .openai, .prompt_caching = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, openai.written()[",\"providerOptions\":".len..], .{});
    defer parsed.deinit();
    const options = parsed.value.object.get("openai").?.object;
    try std.testing.expect(options.get("compactionTrigger").?.bool);
    try std.testing.expectEqualStrings("explicit", options.get("promptCacheOptions").?.object.get("mode").?.string);
    try std.testing.expect(parsed.value.object.get("gateway") != null);
    try std.testing.expect(parsed.value.object.get("anthropic") == null);
}

test "an OpenAI compaction request asks for at least the output limit OpenAI takes, and every other request for its own" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const messages = [_]ChatMessage{.{ .role = .user, .content = "hi" }};
    const Case = struct { compaction: ?model_capabilities.ProviderCompaction, limit: ?u32, sent: ?[]const u8 };
    for ([_]Case{
        .{ .compaction = .openai, .limit = 8192, .sent = "\"maxOutputTokens\":20000" },
        .{ .compaction = .openai, .limit = 19_999, .sent = "\"maxOutputTokens\":20000" },
        .{ .compaction = .openai, .limit = 128_000, .sent = "\"maxOutputTokens\":128000" },
        .{ .compaction = .openai, .limit = null, .sent = null },
        .{ .compaction = .anthropic, .limit = 8192, .sent = "\"maxOutputTokens\":8192" },
        .{ .compaction = null, .limit = 8192, .sent = "\"maxOutputTokens\":8192" },
    }) |case| {
        const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(arena, "[]", &messages, .{ .compaction = case.compaction }, .auto, case.limit);
        if (case.sent) |sent| {
            try std.testing.expect(std.mem.find(u8, body, sent) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, body, "maxOutputTokens") == null);
        }
    }
}

test "a request for progress updates asks Anthropic for them beside its other options" {
    var alone: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer alone.deinit();
    try writeProviderOptions(&alone.writer, .{ .progress_updates = true });
    try std.testing.expectEqualStrings(",\"providerOptions\":{\"anthropic\":{\"thinking\":{\"type\":\"adaptive\",\"display\":\"updates\"}}}", alone.written());

    var compacting: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer compacting.deinit();
    try writeProviderOptions(&compacting.writer, .{ .progress_updates = true, .compaction = .anthropic, .prompt_caching = true });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, compacting.written()[",\"providerOptions\":".len..], .{});
    defer parsed.deinit();
    const anthropic = parsed.value.object.get("anthropic").?.object;
    try std.testing.expectEqualStrings("summarize", anthropic.get("compaction").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("updates", anthropic.get("thinking").?.object.get("display").?.string);
    try std.testing.expect(parsed.value.object.get("gateway") != null);
}

test "explicit prefix caching asks OpenAI for explicit mode and leaves other families without gateway auto caching" {
    var alone: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer alone.deinit();
    try writeProviderOptions(&alone.writer, .{ .explicit_prefix_caching = true, .cache_markers = .openai });
    try std.testing.expectEqualStrings(",\"providerOptions\":{\"openai\":{\"promptCacheOptions\":{\"mode\":\"explicit\"}}}", alone.written());

    var anthropic: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer anthropic.deinit();
    try writeProviderOptions(&anthropic.writer, .{ .explicit_prefix_caching = true, .cache_markers = .anthropic });
    try std.testing.expectEqualStrings("", anthropic.written());

    var combined: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer combined.deinit();
    try writeProviderOptions(&combined.writer, .{ .ultrafast = true, .explicit_prefix_caching = true, .cache_markers = .openai, .parallel_tool_calls = false });
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, combined.written()[",\"providerOptions\":".len..], .{});
    defer parsed.deinit();
    const openai = parsed.value.object.get("openai").?.object;
    try std.testing.expectEqualStrings("ultrafast", openai.get("serviceTier").?.string);
    try std.testing.expectEqualStrings("explicit", openai.get("promptCacheOptions").?.object.get("mode").?.string);
    try std.testing.expect(parsed.value.object.get("xai") != null);
}

test "Ultrafast serializes only the OpenAI tier and strict OpenAI routing" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeProviderOptions(&out.writer, .{ .ultrafast = true, .fast = true, .prompt_caching = true });
    try std.testing.expect(std.mem.find(u8, out.written(), "\"openai\":{\"serviceTier\":\"ultrafast\"}") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"only\":[\"openai\"]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "\"speed\"") == null);
    try std.testing.expectError(error.UltrafastProviderRestricted, writeProviderOptions(&out.writer, .{ .ultrafast = true, .provider_strict = true, .provider_order = &.{"azure"} }));
}

test "omit reasoning summary serializes null inside openai provider options" {
    const alloc = std.testing.allocator;

    var off: std.Io.Writer.Allocating = .init(alloc);
    defer off.deinit();
    try writeProviderOptions(&off.writer, .{ .omit_reasoning_summary = false });
    try std.testing.expectEqualStrings("", off.written());

    var alone: std.Io.Writer.Allocating = .init(alloc);
    defer alone.deinit();
    try writeProviderOptions(&alone.writer, .{ .omit_reasoning_summary = true });
    try std.testing.expectEqualStrings(",\"providerOptions\":{\"openai\":{\"reasoningSummary\":null}}", alone.written());

    const simple = [_]ChatMessage{.{ .role = .user, .content = "hello" }};
    const combined_openai = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &simple, .{
        .omit_reasoning_summary = true,
        .ultrafast = true,
        .explicit_prefix_caching = true,
        .cache_markers = .openai,
        .compaction = .openai,
        .progress_updates = true,
        .parallel_tool_calls = true,
        .reasoning = types.ReasoningEffort.literal("high"),
    }, .auto, null);
    defer alloc.free(combined_openai);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, combined_openai, .{});
        defer parsed.deinit();
        try std.testing.expectEqualStrings("high", parsed.value.object.get("reasoning").?.string);
        const po = parsed.value.object.get("providerOptions").?.object;
        const openai = po.get("openai").?.object;
        try std.testing.expectEqualStrings("ultrafast", openai.get("serviceTier").?.string);
        try std.testing.expectEqualStrings("explicit", openai.get("promptCacheOptions").?.object.get("mode").?.string);
        try std.testing.expect(openai.get("compactionTrigger").?.bool);
        try std.testing.expect(openai.get("reasoningSummary").? == .null);
        try std.testing.expectEqualStrings("updates", po.get("anthropic").?.object.get("thinking").?.object.get("display").?.string);
        try std.testing.expect(po.get("xai").?.object.get("parallelToolCalls").?.bool);
    }

    const combined_anthropic = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &simple, .{
        .omit_reasoning_summary = true,
        .ultrafast = true,
        .explicit_prefix_caching = true,
        .cache_markers = .openai,
        .compaction = .anthropic,
        .progress_updates = true,
        .parallel_tool_calls = true,
        .reasoning = types.ReasoningEffort.literal("high"),
    }, .auto, null);
    defer alloc.free(combined_anthropic);
    {
        const parsed = try std.json.parseFromSlice(std.json.Value, alloc, combined_anthropic, .{});
        defer parsed.deinit();
        const po = parsed.value.object.get("providerOptions").?.object;
        try std.testing.expect(po.get("openai").?.object.get("reasoningSummary").? == .null);
        try std.testing.expectEqualStrings("summarize", po.get("anthropic").?.object.get("compaction").?.object.get("type").?.string);
        try std.testing.expectEqualStrings("updates", po.get("anthropic").?.object.get("thinking").?.object.get("display").?.string);
        try std.testing.expect(po.get("xai").?.object.get("parallelToolCalls").?.bool);
    }

    const calls = [_]ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" }};
    const replay = [_]ChatMessage{
        .{ .role = .assistant, .content = "visible", .tool_calls = &calls, .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" },
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque-token\"}}},{\"type\":\"text\",\"offset\":0,\"length\":7},{\"type\":\"tool-call\",\"toolCallId\":\"call-1\"}]",
        } },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "result" },
    };
    const replay_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &replay, .{
        .omit_reasoning_summary = true,
        .reasoning = types.ReasoningEffort.literal("high"),
    }, .auto, null);
    defer alloc.free(replay_body);
    const parsed_replay = try std.json.parseFromSlice(std.json.Value, alloc, replay_body, .{});
    defer parsed_replay.deinit();
    try std.testing.expect(parsed_replay.value.object.get("providerOptions").?.object.get("openai").?.object.get("reasoningSummary").? == .null);
    const part0 = parsed_replay.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items[0].object;
    try std.testing.expectEqualStrings("reasoning", part0.get("type").?.string);
    try std.testing.expectEqualStrings("", part0.get("text").?.string);
    try std.testing.expectEqualStrings("opaque-token", part0.get("providerOptions").?.object.get("openai").?.object.get("reasoningEncryptedContent").?.string);
}

test "fuzz reasoning summary provider options combinations stay valid" {
    const alloc = std.testing.allocator;
    const seed: u64 = 0x5a3c9e17;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();

    const cache_choices = [_]model_capabilities.CacheMarkers{ .none, .anthropic, .openai, .bedrock };
    const compaction_choices = [_]?model_capabilities.ProviderCompaction{ null, .anthropic, .openai };
    const parallel_choices = [_]?bool{ null, false, true };
    const reasoning_choices = [_]?types.ReasoningEffort{
        null,
        types.ReasoningEffort.auto,
        types.ReasoningEffort.literal("low"),
        types.ReasoningEffort.literal("high"),
    };
    const order_openai = [_][]const u8{"openai"};
    const order_azure = [_][]const u8{"azure"};
    const order_anthropic = [_][]const u8{"anthropic"};
    const order_azure_openai = [_][]const u8{ "azure", "openai" };
    const order_azure_anthropic = [_][]const u8{ "azure", "anthropic" };
    const order_choices = [_][]const []const u8{
        &.{},
        &order_openai,
        &order_azure,
        &order_anthropic,
        &order_azure_openai,
        &order_azure_anthropic,
    };
    const prefixes = [_][]const u8{
        "openai/gpt-",
        "openai/chatgpt-",
        "openai/codex-",
        "openai/o",
        "openai/O",
        "openai/gpt-oss-",
        "openai/GPT-",
        "OpenAI/gpt-",
        "azure/gpt-",
        "anthropic/claude-",
        "google/gemini-",
        "provider/",
        "",
    };
    const alphabet = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-._/";
    const replay_messages = [_]ChatMessage{
        .{ .role = .system, .content = "sys", .cache_breakpoint = true },
        .{ .role = .user, .content = "question" },
        .{ .role = .assistant, .content = "visible", .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" },
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque-replay\"}}},{\"type\":\"text\",\"offset\":0,\"length\":7}]",
        } },
        .{ .role = .user, .content = "follow up" },
    };
    const Helper = struct {
        fn hasOpenAI(order: []const []const u8) bool {
            for (order) |slug| {
                if (std.mem.eql(u8, slug, "openai")) return true;
            }
            return false;
        }
        fn refOpenAIServed(model: []const u8) bool {
            if (!std.mem.startsWith(u8, model, "openai/")) return false;
            const rest = model["openai/".len..];
            if (std.mem.startsWith(u8, rest, "gpt-")) return rest.len > 4 and std.ascii.isDigit(rest[4]);
            if (std.mem.startsWith(u8, rest, "chatgpt-")) return true;
            if (std.mem.startsWith(u8, rest, "codex-")) return true;
            return rest.len >= 2 and (rest[0] == 'o' or rest[0] == 'O') and std.ascii.isDigit(rest[1]);
        }
    };

    var model_buf: [64]u8 = undefined;
    var model_true: usize = 0;
    var model_false: usize = 0;
    var restricted_count: usize = 0;

    for (0..1000) |iter| {
        const prefix = prefixes[rng.uintLessThan(usize, prefixes.len)];
        const suffix_len = rng.uintLessThan(usize, 20);
        @memcpy(model_buf[0..prefix.len], prefix);
        for (0..suffix_len) |k| {
            model_buf[prefix.len + k] = alphabet[rng.uintLessThan(usize, alphabet.len)];
        }
        const model = model_buf[0 .. prefix.len + suffix_len];

        const base: model_capabilities.ResolvedProviderOptions = .{
            .reasoning = reasoning_choices[rng.uintLessThan(usize, reasoning_choices.len)],
            .fast = rng.boolean(),
            .ultrafast = rng.boolean(),
            .parallel_tool_calls = parallel_choices[rng.uintLessThan(usize, parallel_choices.len)],
            .prompt_caching = rng.boolean(),
            .cache_markers = cache_choices[rng.uintLessThan(usize, cache_choices.len)],
            .explicit_prefix_caching = rng.boolean(),
            .single_system_message = rng.boolean(),
            .compaction = compaction_choices[rng.uintLessThan(usize, compaction_choices.len)],
            .provider_order = order_choices[rng.uintLessThan(usize, order_choices.len)],
            .provider_strict = rng.boolean(),
            .progress_updates = rng.boolean(),
            .tool_history_as_text = rng.boolean(),
            .omit_reasoning_summary = false,
        };
        errdefer std.debug.print("fuzz reasoning summary failed: seed=0x{x} iter={d} model={s} options={any}\n", .{ seed, iter, model, base });

        const served = vercel_model_policy.isOpenAIServedGatewayModel(model);
        try std.testing.expectEqual(Helper.refOpenAIServed(model), served);
        if (served) model_true += 1 else model_false += 1;

        var with_omit = base;
        with_omit.omit_reasoning_summary = true;

        const expect_restricted = base.ultrafast and base.provider_strict and base.provider_order.len > 0 and !Helper.hasOpenAI(base.provider_order);
        if (expect_restricted) {
            restricted_count += 1;
            try std.testing.expectError(error.UltrafastProviderRestricted, buildGatewayRequestBodyValidated(alloc, "[]", &replay_messages, base, "auto", null, null, null, null));
            try std.testing.expectError(error.UltrafastProviderRestricted, buildGatewayRequestBodyValidated(alloc, "[]", &replay_messages, with_omit, "auto", null, null, null, null));
            continue;
        }

        const body_without = try buildGatewayRequestBodyValidated(alloc, "[]", &replay_messages, base, "auto", null, null, null, null);
        defer alloc.free(body_without);
        const body_with = try buildGatewayRequestBodyValidated(alloc, "[]", &replay_messages, with_omit, "auto", null, null, null, null);
        defer alloc.free(body_with);

        const parsed_without = try std.json.parseFromSlice(std.json.Value, alloc, body_without, .{});
        defer parsed_without.deinit();
        const parsed_with = try std.json.parseFromSlice(std.json.Value, alloc, body_with, .{});
        defer parsed_with.deinit();

        const other_openai = base.ultrafast or (base.explicit_prefix_caching and base.cache_markers == .openai) or base.compaction == .openai;
        const cases = [_]struct { omit: bool, root: std.json.ObjectMap }{
            .{ .omit = false, .root = parsed_without.value.object },
            .{ .omit = true, .root = parsed_with.value.object },
        };
        for (cases) |c| {
            const expect_openai = other_openai or c.omit;
            const openai = if (c.root.get("providerOptions")) |po| po.object.get("openai") else null;
            try std.testing.expectEqual(expect_openai, openai != null);
            if (openai) |obj| {
                const summary = obj.object.get("reasoningSummary");
                try std.testing.expectEqual(c.omit, summary != null);
                if (summary) |val| try std.testing.expect(val == .null);
            }
        }

        const r_without = parsed_without.value.object.get("reasoning");
        const r_with = parsed_with.value.object.get("reasoning");
        try std.testing.expectEqual(r_without != null, r_with != null);
        if (r_without) |rv| try std.testing.expectEqualStrings(rv.string, r_with.?.string);

        var replay_without: std.Io.Writer.Allocating = .init(alloc);
        defer replay_without.deinit();
        var replay_with: std.Io.Writer.Allocating = .init(alloc);
        defer replay_with.deinit();
        const part_without = parsed_without.value.object.get("prompt").?.array.items[2].object.get("content").?.array.items[0];
        const part_with = parsed_with.value.object.get("prompt").?.array.items[2].object.get("content").?.array.items[0];
        try text_utils.writeJsonCompact(part_without, &replay_without.writer);
        try text_utils.writeJsonCompact(part_with, &replay_with.writer);
        try std.testing.expectEqualStrings(replay_without.written(), replay_with.written());
        try std.testing.expect(std.mem.find(u8, replay_with.written(), "\"reasoningEncryptedContent\":\"opaque-replay\"") != null);
    }

    try std.testing.expect(model_true > 0);
    try std.testing.expect(model_false > 0);
    try std.testing.expect(restricted_count > 0);
}

fn validateToolMessageHistory(alloc: std.mem.Allocator, messages: []const ChatMessage) !void {
    var i: usize = 0;
    while (i < messages.len) {
        const msg = messages[i];
        if (msg.role == .tool) return error.InvalidGatewayHistory;
        if (msg.role != .assistant or msg.tool_calls.len == 0) {
            i += 1;
            continue;
        }

        var index = try validateAssistantToolCalls(alloc, msg.tool_calls);
        defer index.deinit(alloc);
        const seen = try alloc.alloc(bool, msg.tool_calls.len);
        defer alloc.free(seen);

        i = try validateAssistantToolResultBlock(messages, i + 1, msg.tool_calls, &index, seen);
    }
}

fn validateAssistantToolResultBlock(
    messages: []const ChatMessage,
    start_index: usize,
    calls: []const ToolCall,
    index: *const CallIndex,
    seen: []bool,
) !usize {
    @memset(seen, false);

    var result_count: usize = 0;
    var j = start_index;
    while (result_count < calls.len) : (j += 1) {
        if (j >= messages.len) return error.InvalidGatewayHistory;
        const result = messages[j];
        if (result.role != .tool) return error.InvalidGatewayHistory;
        const tool_call_id = result.tool_call_id orelse return error.InvalidGatewayHistory;
        const tool_name = result.tool_name orelse return error.InvalidGatewayHistory;
        if (result.content == null) return error.InvalidGatewayHistory;

        const matched_index = index.get(tool_call_id) orelse return error.InvalidGatewayHistory;
        if (seen[matched_index]) return error.InvalidGatewayHistory;
        if (!std.mem.eql(u8, calls[matched_index].name, tool_name)) return error.InvalidGatewayHistory;
        seen[matched_index] = true;
        result_count += 1;
    }
    return j;
}

const CallIndex = collections.StringArrayMap(usize);

fn indexToolCalls(alloc: std.mem.Allocator, calls: []const ToolCall) !CallIndex {
    var index: CallIndex = .empty;
    errdefer index.deinit(alloc);
    try index.ensureTotalCapacity(alloc, calls.len);
    for (calls, 0..) |call, i| {
        const entry = index.getOrPutAssumeCapacity(call.id);
        if (entry.found_existing) return error.InvalidGatewayHistory;
        entry.value_ptr.* = i;
    }
    return index;
}

fn validateAssistantToolCalls(alloc: std.mem.Allocator, calls: []const ToolCall) !CallIndex {
    for (calls) |call| {
        if (call.id.len == 0 or call.name.len == 0 or call.arguments_json.len == 0) return error.InvalidGatewayHistory;
        const integrity = if (call.provenance == .provider_executed)
            try types.ToolArgumentIntegrity.classifySerialized(alloc, call.arguments_json)
        else
            try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, call.arguments_json);
        if (integrity != .valid) {
            return error.InvalidGatewayHistory;
        }
    }
    return indexToolCalls(alloc, calls);
}

test "Gateway request projects nonportable call ids without changing source history" {
    const source_id = "functions.read_file:0";
    const second_id = "functions/read_file:0";
    const calls = [_]ToolCall{
        .{ .id = source_id, .name = "read_file", .arguments_json = "{}" },
        .{ .id = second_id, .name = "read_file", .arguments_json = "{}" },
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = second_id, .tool_name = "read_file", .content = "second" },
        .{ .role = .tool, .tool_call_id = source_id, .tool_name = "read_file", .content = "result" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null);
    defer std.testing.allocator.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, body, .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    const call_id = prompt[0].object.get("content").?.array.items[0].object.get("toolCallId").?.string;
    const results = prompt[1].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    const result_id = results[1].object.get("toolCallId").?.string;
    try std.testing.expect(!std.mem.eql(u8, source_id, call_id));
    try std.testing.expect(call_id.len <= 64);
    for (call_id) |byte| try std.testing.expect(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-');
    try std.testing.expectEqualStrings(call_id, result_id);
    const second_call_id = prompt[0].object.get("content").?.array.items[1].object.get("toolCallId").?.string;
    try std.testing.expect(!std.mem.eql(u8, call_id, second_call_id));
    try std.testing.expectEqualStrings(second_call_id, results[0].object.get("toolCallId").?.string);
    try std.testing.expectEqualStrings(source_id, calls[0].id);
    try std.testing.expectEqualStrings(source_id, messages[2].tool_call_id.?);
}

test "Gateway request preserves provider-owned call ids" {
    const calls = [_]ToolCall{.{ .id = "native:0", .name = "native", .arguments_json = "{}", .provenance = .provider_executed, .provider_result = "result" }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "native:0", .tool_name = "native", .content = "result" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"native:0\"") != null);
}

test "non-object provider-owned arguments retain their Gateway representation" {
    const calls = [_]ToolCall{.{ .id = "native", .name = "native_tool", .arguments_json = "[]", .provenance = .provider_executed, .provider_result = "native result" }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "native", .tool_name = "native_tool", .content = "native result" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"input\":[]") != null);
}

test "non-object function arguments cannot enter a Gateway request" {
    for ([_][]const u8{ "[]", "42", "null", "true", "\"text\"" }) |arguments| {
        errdefer std.debug.print("failed case: arguments {s}\n", .{arguments});
        const calls = [_]ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = arguments }};
        const messages = [_]ChatMessage{
            .{ .role = .user, .content = "read" },
            .{ .role = .assistant, .tool_calls = &calls },
            .{ .role = .tool, .tool_call_id = "call", .tool_name = "read_file", .content = "not executed", .tool_result_status = .failure },
        };
        const body = buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null) catch |err| {
            try std.testing.expectEqual(error.InvalidGatewayHistory, err);
            continue;
        };
        defer std.testing.allocator.free(body);
        return error.TestExpectedError;
    }
}

fn findToolCallIndex(calls: []const ToolCall, id: []const u8) ?usize {
    for (calls, 0..) |call, i| {
        if (std.mem.eql(u8, call.id, id)) return i;
    }
    return null;
}

const max_prompt_shape_entries: usize = 12;

fn tool_result_prefix(messages: []const ChatMessage) []const ChatMessage {
    var end: usize = 0;
    while (end < messages.len and messages[end].role == .tool) : (end += 1) {}
    return messages[0..end];
}

fn write_tool_result_group(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    results: []const ChatMessage,
    budget: ?BuildBudget,
    ids: *const tool_call_ids.Projection,
) !void {
    try writer.writeAll("{\"role\":\"tool\",\"content\":[");
    for (results, 0..) |result, index| {
        if (budget) |active| try active.check();
        if (index > 0) try writer.writeByte(',');
        try write_tool_result_part(alloc, writer, result, ids);
    }
    try writer.writeAll("]}");
    try write_tool_image_user_message(writer, results, budget);
}

/// The longest arguments text a call keeps when its history goes as text.
const max_text_call_arguments_bytes: usize = 2_000;

/// An assistant message's text with each of its tool calls after it, for a
/// model that takes no tool calls (`ResolvedProviderOptions.tool_history_as_text`).
/// Caller owns the result.
fn toolCallsAsText(alloc: std.mem.Allocator, message: ChatMessage) ![]u8 {
    var text: std.Io.Writer.Allocating = .init(alloc);
    errdefer text.deinit();
    const writer = &text.writer;
    if (message.content) |content| if (content.len > 0) try writer.writeAll(content);
    for (message.tool_calls) |call| {
        if (text.written().len > 0) try writer.writeByte('\n');
        var cut = @min(call.arguments_json.len, max_text_call_arguments_bytes);
        // Back up to a character boundary so the text stays UTF-8.
        while (cut > 0 and cut < call.arguments_json.len and call.arguments_json[cut] & 0xC0 == 0x80) cut -= 1;
        const marker = if (cut < call.arguments_json.len) " [arguments cut]" else "";
        try writer.print("[called {s} {s}{s}]", .{ call.name, call.arguments_json[0..cut], marker });
    }
    return text.toOwnedSlice();
}

/// A run of tool results as one user text message, each named by its tool,
/// for a model that takes no tool results. Their images follow in the same
/// user message as for any model (`write_tool_image_user_message`).
fn writeToolResultsAsText(alloc: std.mem.Allocator, writer: *std.Io.Writer, results: []const ChatMessage, budget: ?BuildBudget) !void {
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    for (results, 0..) |result, index| {
        if (budget) |active| try active.check();
        if (index > 0) try text.writer.writeAll("\n\n");
        const output = result.content orelse "";
        try text.writer.print("[result of {s}]\n{s}", .{ result.tool_name orelse "tool", if (output.len > 0) output else "(no output)" });
    }
    try writer.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try text_utils.writeJsonCompact(text.written(), writer);
    try writer.writeAll("}]}");
    try write_tool_image_user_message(writer, results, budget);
}

const tool_image_followup_text = "Attached image(s) from the tool result.";

// Retained tool images ride in a user message following the contiguous tool
// run: user-position file parts are the one image position every gateway
// provider route renders as vision input, while tool-result-position images
// are ignored by several routes (and the legacy "image-data" part type was
// removed from the gateway spec). Writes nothing when the run has no images.
fn write_tool_image_user_message(writer: *std.Io.Writer, results: []const ChatMessage, budget: ?BuildBudget) !void {
    var has_images = false;
    for (results) |result| {
        const memory = result.tool_result_memory orelse continue;
        if (memory.tool_images.len == 0) continue;
        const failed = if (result.tool_result_status) |status| status == .failure else false;
        if (failed and tool_result_errors.toolPermissionDenialReason(result.content orelse "") != null) continue;
        has_images = true;
        break;
    }
    if (!has_images) return;
    try writer.writeAll(",{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try text_utils.writeJsonCompact(tool_image_followup_text, writer);
    try writer.writeByte('}');
    for (results) |result| {
        // Mirror the tool-result gate: images from permission-denied results
        // never leave the process.
        const failed = if (result.tool_result_status) |status| status == .failure else false;
        if (failed and tool_result_errors.toolPermissionDenialReason(result.content orelse "") != null) continue;
        const memory = result.tool_result_memory orelse continue;
        for (memory.tool_images) |image| {
            if (budget) |active| try active.check();
            try writer.writeAll(",{\"type\":\"file\",\"mediaType\":");
            try text_utils.writeJsonCompact(image.mime_type, writer);
            try writer.writeAll(",\"data\":{\"type\":\"data\",\"data\":");
            try text_utils.writeJsonCompact(image.data, writer);
            try writer.writeAll("}}");
        }
    }
    try writer.writeAll("]}");
}

fn write_tool_result_part(scratch_alloc: std.mem.Allocator, writer: *std.Io.Writer, message: ChatMessage, ids: *const tool_call_ids.Projection) !void {
    try writer.writeAll("{\"type\":\"tool-result\",\"toolCallId\":");
    try text_utils.writeJsonCompact(ids.resolve(message.tool_call_id orelse ""), writer);
    try writer.writeAll(",\"toolName\":");
    try text_utils.writeJsonCompact(message.tool_name orelse "unknown", writer);
    const content = message.content orelse "";
    const failed = if (message.tool_result_status) |status|
        status == .failure
    else
        false;
    const denied = failed and tool_result_errors.toolPermissionDenialReason(content) != null;
    const tool_images = if (message.tool_result_memory) |memory| memory.tool_images else &.{};
    if (tool_images.len > 0 and !denied) {
        // Retained tool images are delivered in a follow-up user message (see
        // write_tool_image_user_message). Tool-result-position image parts are
        // ignored by several gateway provider routes, so only the text
        // acknowledgment stays here.
        try writer.writeAll(",\"output\":{\"type\":\"content\",\"value\":[");
        const text = if (failed) try scratch_alloc.print("Tool error: {s}", .{content}) else content;
        defer if (failed) scratch_alloc.free(text);
        try writer.writeAll("{\"type\":\"text\",\"text\":");
        try text_utils.writeJsonCompact(text, writer);
        try writer.writeAll("}]}}");
        return;
    }
    if (denied) {
        try writer.writeAll(",\"output\":{\"type\":\"execution-denied\",\"reason\":");
    } else if (failed) {
        try writer.writeAll(",\"output\":{\"type\":\"error-text\",\"value\":");
    } else {
        try writer.writeAll(",\"output\":{\"type\":\"text\",\"value\":");
    }
    try text_utils.writeJsonCompact(content, writer);
    try writer.writeAll("}}");
}

fn writeChatMessageJsonInner(
    scratch_alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    message: ChatMessage,
    budget: ?BuildBudget,
    verified_images: ?[]const image_attachments.VerifiedSnapshot,
    ids: *const tool_call_ids.Projection,
    cache_markers: model_capabilities.CacheMarkers,
) !void {
    try writer.writeAll("{\"role\":");
    try text_utils.writeJsonCompact(roleName(message.role), writer);

    switch (message.role) {
        .system => {
            try writer.writeAll(",\"content\":");
            if (message.content) |content| {
                try text_utils.writeJsonCompact(content, writer);
            } else {
                try writer.writeAll("\"\"");
            }
            if (message.cache_breakpoint) try writer.writeAll(switch (cache_markers) {
                .none => "",
                .anthropic => anthropic_cache_breakpoint,
                .openai => openai_cache_breakpoint,
                .bedrock => bedrock_cache_breakpoint,
            });
        },
        .user => {
            try writer.writeAll(",\"content\":[");
            var wrote_part = false;
            if (message.content) |content| {
                if (content.len > 0) {
                    try writer.writeAll("{\"type\":\"text\",\"text\":");
                    try text_utils.writeJsonCompact(content, writer);
                    try writer.writeByte('}');
                    wrote_part = true;
                }
            }
            if (verified_images) |snapshots| {
                for (snapshots) |snapshot| {
                    if (wrote_part) try writer.writeByte(',');
                    try image_attachments.writeVerifiedImageFilePartJsonWithBudget(
                        writer,
                        snapshot,
                        .{
                            .deadline = if (budget) |active| active.deadline else null,
                            .cancel_flag = if (budget) |active| active.cancel_flag else null,
                        },
                    );
                    wrote_part = true;
                }
            } else {
                for (message.images) |image| {
                    if (wrote_part) try writer.writeByte(',');
                    if (budget) |active| {
                        try image_attachments.writeImageFilePartJsonWithBudget(
                            scratch_alloc,
                            writer,
                            image,
                            .{
                                .deadline = active.deadline,
                                .cancel_flag = active.cancel_flag,
                            },
                        );
                    } else {
                        try image_attachments.writeImageFilePartJson(scratch_alloc, writer, image);
                    }
                    wrote_part = true;
                }
            }
            try writer.writeByte(']');
        },
        .assistant => {
            try writer.writeAll(",\"content\":[");
            var wrote_part = false;
            if (message.content) |content| {
                if (content.len > 0) {
                    try writer.writeAll("{\"type\":\"text\",\"text\":");
                    try text_utils.writeJsonCompact(content, writer);
                    try writer.writeByte('}');
                    wrote_part = true;
                }
            }
            for (message.tool_calls) |tool_call| {
                if (wrote_part) try writer.writeByte(',');
                try writeToolCallPart(writer, tool_call, null, ids);
                wrote_part = true;
            }
            try writer.writeByte(']');
        },
        .tool => {
            try writer.writeAll(",\"content\":[");
            try write_tool_result_part(scratch_alloc, writer, message, ids);
            try writer.writeByte(']');
        },
    }

    try writer.writeAll("}");
}

fn writeToolCallPart(writer: *std.Io.Writer, call: ToolCall, metadata: ?std.json.Value, ids: *const tool_call_ids.Projection) !void {
    try writer.writeAll("{\"type\":\"tool-call\",\"toolCallId\":");
    try text_utils.writeJsonCompact(ids.resolve(call.id), writer);
    try writer.writeAll(",\"toolName\":");
    try text_utils.writeJsonCompact(call.name, writer);
    try writer.writeAll(",\"input\":");
    try writer.writeAll(call.arguments_json);
    try writeReplayMetadata(writer, metadata, .tool_call, .keep);
    try writer.writeByte('}');
}

pub const ReplayPartKind = enum { text, reasoning, tool_call, custom };

fn keepsMetadataField(kind: ReplayPartKind, text_openai: vercel_model_policy.OpenAITextMetadata, namespace: []const u8, key: []const u8) bool {
    if (kind != .text or text_openai != .strip or !std.mem.eql(u8, namespace, "openai")) return true;
    return !std.mem.eql(u8, key, "itemId") and !std.mem.eql(u8, key, "phase");
}

fn validateReplayMetadata(raw: std.json.Value) error{InvalidProviderState}!void {
    if (raw != .object) return error.InvalidProviderState;
    for (raw.object.values()) |options| if (options != .object) return error.InvalidProviderState;
}

pub fn hasReplayMetadata(raw: std.json.Value, kind: ReplayPartKind, text_openai: vercel_model_policy.OpenAITextMetadata) error{InvalidProviderState}!bool {
    try validateReplayMetadata(raw);
    var namespaces = raw.object.iterator();
    while (namespaces.next()) |ns| {
        if (std.mem.eql(u8, ns.key_ptr.*, "gateway")) continue;
        for (ns.value_ptr.object.keys()) |key| if (keepsMetadataField(kind, text_openai, ns.key_ptr.*, key)) return true;
    }
    return false;
}

fn writeReplayMetadataValue(writer: *std.Io.Writer, raw: std.json.Value, kind: ReplayPartKind, text_openai: vercel_model_policy.OpenAITextMetadata) !bool {
    if (!try hasReplayMetadata(raw, kind, text_openai)) return false;
    try writer.writeByte('{');
    var wrote_ns = false;
    var namespaces = raw.object.iterator();
    while (namespaces.next()) |ns| {
        const ns_key = ns.key_ptr.*;
        if (std.mem.eql(u8, ns_key, "gateway")) continue;
        var wrote_field = false;
        var fields = ns.value_ptr.object.iterator();
        while (fields.next()) |field| {
            if (!keepsMetadataField(kind, text_openai, ns_key, field.key_ptr.*)) continue;
            if (!wrote_field) {
                if (wrote_ns) try writer.writeByte(',');
                try text_utils.writeJsonCompact(ns_key, writer);
                try writer.writeAll(":{");
                wrote_ns = true;
                wrote_field = true;
            } else try writer.writeByte(',');
            try text_utils.writeJsonCompact(field.key_ptr.*, writer);
            try writer.writeByte(':');
            try text_utils.writeJsonCompact(field.value_ptr.*, writer);
        }
        if (wrote_field) try writer.writeByte('}');
    }
    try writer.writeByte('}');
    return true;
}

/// Returns caller-owned compact JSON for kept metadata, or null when empty.
pub fn sanitizeReplayMetadata(alloc: std.mem.Allocator, raw: std.json.Value, kind: ReplayPartKind, text_openai: vercel_model_policy.OpenAITextMetadata) !?[]u8 {
    if (!try hasReplayMetadata(raw, kind, text_openai)) return null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    _ = writeReplayMetadataValue(&out.writer, raw, kind, text_openai) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return try out.toOwnedSlice();
}

fn writeReplayMetadata(writer: *std.Io.Writer, metadata: ?std.json.Value, kind: ReplayPartKind, text_openai: vercel_model_policy.OpenAITextMetadata) !void {
    const value = metadata orelse return;
    if (!try hasReplayMetadata(value, kind, text_openai)) return;
    try writer.writeAll(",\"providerOptions\":");
    _ = try writeReplayMetadataValue(writer, value, kind, text_openai);
}

/// Split at the last search, not the first text. The reply keeps any
/// reasoning after the search, with offsets relative to its own text.
pub fn splitTerminalReplay(arena: std.mem.Allocator, replay: types.ProviderReplay, content: []const u8) !?stream_provider.TerminalReplay {
    if (replay.parts_json.len > types.ProviderReplay.max_bytes) return error.ProviderStateTooLarge;
    if (json_depth.exceedsDepth(replay.parts_json, max_replay_depth)) return error.InvalidProviderState;
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, replay.parts_json, .{});
    if (parsed != .array) return error.InvalidProviderState;
    const parts = parsed.array.items;
    var split: usize = 0;
    var end: usize = 0;
    var step_end: usize = 0;
    for (parts, 0..) |part, i| {
        if (part != .object) return error.InvalidProviderState;
        const kind = part.object.get("type") orelse return error.InvalidProviderState;
        if (kind != .string) return error.InvalidProviderState;
        if (std.mem.eql(u8, kind.string, "tool-call")) {
            split = i + 1;
            step_end = end;
        }
        if (try replayTextSpan(part)) |span| {
            if (span.offset > content.len or span.length > content.len - span.offset) return error.InvalidProviderState;
            if (span.offset != end and !separatesReplayText(content, end, span.offset)) return error.InvalidProviderState;
            end = span.offset + span.length;
        }
    }
    if (split == 0) return null;
    if (split == parts.len and step_end == content.len) {
        return .{ .step = replay, .step_end = step_end, .reply_start = step_end };
    }
    var reply_start: ?usize = null;
    for (parts[split..]) |*part| {
        const span = try replayTextSpan(part.*) orelse continue;
        if (reply_start == null) reply_start = span.offset;
        part.object.getPtr("offset").?.* = .{ .integer = @intCast(span.offset - reply_start.?) };
    }
    const start = reply_start orelse return null;
    var step: std.Io.Writer.Allocating = .init(arena);
    var reply: std.Io.Writer.Allocating = .init(arena);
    try text_utils.writeJsonCompact(parts[0..split], &step.writer);
    try text_utils.writeJsonCompact(parts[split..], &reply.writer);
    return .{
        .step = .{ .source = replay.source, .parts_json = step.written() },
        .reply = .{ .source = replay.source, .parts_json = reply.written() },
        .step_end = step_end,
        .reply_start = start,
    };
}

/// Borrows unchanged replay; otherwise the caller owns the returned
/// `parts_json`, allocated with `alloc`. Selects metadata for the assistant
/// unit after core splits a provider-executed reply.
pub fn selectReplayParts(
    alloc: std.mem.Allocator,
    replay: ?types.ProviderReplay,
    calls: []const ToolCall,
    include_text: bool,
    include_reasoning: bool,
) !?types.ProviderReplay {
    const source = replay orelse return null;
    if (source.source.provider != .gateway) return error.InvalidProviderState;
    if (source.parts_json.len > types.ProviderReplay.max_bytes) return error.ProviderStateTooLarge;
    if (json_depth.exceedsDepth(source.parts_json, max_replay_depth)) return error.InvalidProviderState;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, source.parts_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidProviderState,
    };
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidProviderState;
    var selected: std.ArrayList(std.json.Value) = .empty;
    defer selected.deinit(alloc);
    // A rewritten part lives as long as the parts it came from, which
    // `parsed.deinit` frees even when `alloc` is not an arena.
    const rewrite_arena = parsed.arena.allocator();
    // A part rewritten below makes the selection differ even at the same count.
    var changed = false;
    for (parsed.value.array.items) |part| {
        if (part != .object) return error.InvalidProviderState;
        const kind = part.object.get("type") orelse return error.InvalidProviderState;
        if (kind != .string) return error.InvalidProviderState;
        // A custom part is a whole provider item, such as a compaction
        // block, and goes wherever its message goes.
        const keep = if (std.mem.eql(u8, kind.string, "custom")) blk: {
            const metadata = part.object.get("providerOptions") orelse break :blk true;
            if (!try hasReplayMetadata(metadata, .custom, .keep)) {
                changed = true;
                break :blk false;
            }
            break :blk true;
        } else if (std.mem.eql(u8, kind.string, "text")) include_text else if (std.mem.eql(u8, kind.string, "reasoning")) include_reasoning else if (std.mem.eql(u8, kind.string, "tool-call")) blk: {
            const id = part.object.get("toolCallId") orelse return error.InvalidProviderState;
            if (id != .string) return error.InvalidProviderState;
            break :blk findToolCallIndex(calls, id.string) != null;
        } else return error.InvalidProviderState;
        const shows_text = std.mem.eql(u8, kind.string, "reasoning") and (try replayTextSpan(part)) != null;
        if (keep and shows_text and !include_text) {
            try selected.append(alloc, try withoutTextSpan(rewrite_arena, part));
            changed = true;
        } else if (keep) {
            try selected.append(alloc, part);
        } else if (shows_text and include_text) {
            // A progress update without its signed block is the reply's own words.
            try selected.append(alloc, try textPartFor(rewrite_arena, (try replayTextSpan(part)).?));
            changed = true;
        }
    }
    if (selected.items.len == 0) return null;
    if (!changed and selected.items.len == parsed.value.array.items.len) return source;
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try text_utils.writeJsonCompact(selected.items, &out.writer);
    return .{ .source = source.source, .parts_json = try out.toOwnedSlice() };
}

/// A copy of a reasoning part without the span of text it showed, for a unit
/// that sends no text. Allocates the copy in `arena`.
fn withoutTextSpan(arena: std.mem.Allocator, part: std.json.Value) !std.json.Value {
    var copy = try part.object.clone(arena);
    _ = copy.orderedRemove("offset");
    _ = copy.orderedRemove("length");
    return .{ .object = copy };
}

/// A text part over `span` of the message's content, in `arena`.
fn textPartFor(arena: std.mem.Allocator, span: ReplayTextSpan) !std.json.Value {
    var part: std.json.ObjectMap = .empty;
    try part.put(arena, "type", .{ .string = "text" });
    try part.put(arena, "offset", .{ .integer = std.math.cast(i64, span.offset) orelse return error.ProviderStateTooLarge });
    try part.put(arena, "length", .{ .integer = std.math.cast(i64, span.length) orelse return error.ProviderStateTooLarge });
    return .{ .object = part };
}

test "split provider completion retains metadata with each canonical assistant unit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"reason\"},{\"type\":\"tool-call\",\"toolCallId\":\"call\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"signed\"}}},{\"type\":\"text\",\"offset\":0,\"length\":4,\"providerOptions\":{\"openai\":{\"itemId\":\"text\"}}}]" };
    const calls = [_]ToolCall{.{ .id = "call", .name = "search", .arguments_json = "{}", .provenance = .provider_executed }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls, .provider_replay = try selectReplayParts(alloc, replay, &calls, false, true) },
        .{ .role = .tool, .tool_call_id = "call", .tool_name = "search", .content = "result" },
        .{ .role = .assistant, .content = "done", .provider_replay = try selectReplayParts(alloc, replay, &.{}, true, false) },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), prompt[0].object.get("content").?.array.items.len);
    try std.testing.expectEqualStrings("signed", prompt[0].object.get("content").?.array.items[1].object.get("providerOptions").?.object.get("vertex").?.object.get("thoughtSignature").?.string);
    try std.testing.expectEqual(@as(usize, 1), prompt[2].object.get("content").?.array.items.len);
    try std.testing.expectEqualStrings("text", prompt[2].object.get("content").?.array.items[0].object.get("providerOptions").?.object.get("openai").?.object.get("itemId").?.string);
}

/// The parts hold one compaction block of the `expected` provider, whole, and
/// nothing else, so it goes back to that provider as it came: an Anthropic
/// text part marked `compaction` with its signature over all of `text`,
/// which holds more than blanks, or an OpenAI `openai.compaction` item with
/// its ID and its sealed content. Anything else, such as the other
/// provider's block or a reply that answered instead of compacting, is not
/// a block.
pub fn holdsCompactionBlock(alloc: std.mem.Allocator, expected: model_capabilities.ProviderCompaction, parts_json: []const u8, text: []const u8) bool {
    if (parts_json.len > types.ProviderReplay.max_bytes or json_depth.exceedsDepth(parts_json, max_replay_depth)) return false;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), parts_json, .{}) catch return false;
    if (parsed != .array or parsed.array.items.len != 1) return false;
    const part = parsed.array.items[0];
    if (part != .object) return false;
    const kind = part.object.get("type") orelse return false;
    const options = part.object.get("providerOptions") orelse return false;
    if (kind != .string or options != .object) return false;
    // A replay refuses any provider's options that are not an object
    // (`writeReplayMetadata`).
    for (options.object.values()) |provider_options| if (provider_options != .object) return false;
    switch (expected) {
        .anthropic => {
            if (!std.mem.eql(u8, kind.string, "text")) return false;
            const span = (replayTextSpan(part) catch return false) orelse return false;
            if (span.offset != 0 or span.length != text.len) return false;
            if (std.mem.trim(u8, text, &std.ascii.whitespace).len == 0) return false;
            const anthropic = options.object.get("anthropic") orelse return false;
            return isString(anthropic.object.get("type"), "compaction") and nonEmptyString(anthropic.object.get("signature"));
        },
        .openai => {
            if (!std.mem.eql(u8, kind.string, "custom")) return false;
            if (!isString(part.object.get("kind"), types.ProviderReplay.openai_compaction_kind)) return false;
            const openai = options.object.get("openai") orelse return false;
            return nonEmptyString(openai.object.get("itemId")) and nonEmptyString(openai.object.get("encryptedContent"));
        },
    }
}

fn isString(value: ?std.json.Value, expected: []const u8) bool {
    const present = value orelse return false;
    return present == .string and std.mem.eql(u8, present.string, expected);
}

fn nonEmptyString(value: ?std.json.Value) bool {
    const present = value orelse return false;
    return present == .string and present.string.len > 0;
}

const anthropic_block_for_test = "[{\"type\":\"text\",\"offset\":0,\"length\":4,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\"}}}]";
const openai_block_for_test = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"x\"}}}]";

test "only one provider compaction block counts as a block" {
    try std.testing.expect(holdsCompactionBlock(std.testing.allocator, .anthropic, anthropic_block_for_test, "PLUM"));
    try std.testing.expect(holdsCompactionBlock(std.testing.allocator, .openai, openai_block_for_test, ""));
    for ([_][]const u8{
        "[]",
        "not json",
        "[{\"type\":\"text\",\"offset\":0,\"length\":4}]",
        "[{\"type\":\"text\",\"offset\":0,\"length\":4,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"\"}}}]",
        "[{\"type\":\"reasoning\",\"text\":\"r\",\"providerOptions\":{\"anthropic\":{\"signature\":\"s\"}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.other\",\"providerOptions\":{\"openai\":{\"itemId\":\"x\",\"encryptedContent\":\"x\"}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"a\",\"encryptedContent\":\"x\"}}},{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"b\",\"encryptedContent\":\"x\"}}}]",
    }) |parts| {
        errdefer std.debug.print("failed case: {s}\n", .{parts});
        try std.testing.expect(!holdsCompactionBlock(std.testing.allocator, .anthropic, parts, "PLUM"));
        try std.testing.expect(!holdsCompactionBlock(std.testing.allocator, .openai, parts, "PLUM"));
    }
}

test "a compaction block that its own model cannot read back whole is not a block" {
    const alloc = std.testing.allocator;
    // The other provider's block.
    try std.testing.expect(!holdsCompactionBlock(alloc, .openai, anthropic_block_for_test, "PLUM"));
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, openai_block_for_test, ""));
    // An OpenAI block whose sealed content is missing, empty, or not text.
    for ([_][]const u8{
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\"}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"\"}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":null}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"\",\"encryptedContent\":\"x\"}}}]",
        "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"x\"},\"gateway\":\"x\"}}]",
    }) |parts| {
        errdefer std.debug.print("failed case: {s}\n", .{parts});
        try std.testing.expect(!holdsCompactionBlock(alloc, .openai, parts, ""));
    }
    // An Anthropic block whose signed text is blank, or that signs only part
    // of the text, or more than it.
    for ([_][]const u8{ "", "   ", "\n\t " }) |blank| {
        const parts = try alloc.print("[{{\"type\":\"text\",\"offset\":0,\"length\":{d},\"providerOptions\":{{\"anthropic\":{{\"type\":\"compaction\",\"signature\":\"sig\"}}}}}}]", .{blank.len});
        defer alloc.free(parts);
        try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, parts, blank));
    }
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, anthropic_block_for_test, "PLUMS"));
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, anthropic_block_for_test, "PLU"));
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, "[{\"type\":\"text\",\"offset\":1,\"length\":3,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\"}}}]", "PLUM"));
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, "[{\"type\":\"text\",\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\"}}}]", "PLUM"));
}

test "a provider compaction block fx accepts goes back whole on fuzzed parts" {
    try std.testing.fuzz({}, fuzzCompactionBlock, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "[{\"type\":\"text\",\"offset\":0,\"length\":12,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\"}}}]",
            "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"type\":\"compaction\",\"itemId\":\"cmp_1\",\"encryptedContent\":\"x\"}}}]",
            "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"gateway\":{\"generationId\":\"g\"},\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"x\"}}}]",
            "[{\"type\":\"text\",\"offset\":4,\"length\":40,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"s\"}}}]",
            "[{\"type\":\"reasoning\",\"text\":\"r\",\"providerOptions\":{\"anthropic\":{\"signature\":\"s\"}}}]",
            "[]",
            "\xff{",
        }) ++ @import("fuzz_corpus").provider_compaction_block.*),
    });
}

test "every saved input of the provider_compaction_block fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").provider_compaction_block, provider_compaction_block_buffer_bytes);
}

/// The most bytes of an input that `fuzzCompactionBlock` reads. A saved input past it
/// reads as empty.
const provider_compaction_block_buffer_bytes = 2048;

/// A reply fx takes for a block goes back to its provider as that block,
/// with the identity the provider gave it: never a request without the
/// block, and never a replay that fx refuses, which would fail every later
/// request of the session.
fn fuzzCompactionBlock(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [provider_compaction_block_buffer_bytes]u8 = undefined;
    const parts = buffer[0..@intCast(smith.slice(&buffer))];
    const text = "summary text";
    const expected: model_capabilities.ProviderCompaction = for ([_]model_capabilities.ProviderCompaction{ .anthropic, .openai }) |kind| {
        if (holdsCompactionBlock(arena, kind, parts, if (kind == .anthropic) text else "")) break kind;
    } else return;
    const block = (try std.json.parseFromSliceLeaky(std.json.Value, arena, parts, .{})).array.items[0].object;
    const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "fixture/model" }, .parts_json = parts };
    const selected = try selectReplayParts(arena, replay, &.{}, true, false);
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = if (expected == .anthropic) text else "", .provider_replay = selected },
        .{ .role = .user, .content = "next" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(arena, "[]", &messages, .{}, .auto, null);
    const sent = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const content = sent.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    const kind = block.get("type").?.string;
    const provider_key = @tagName(expected);
    const id_key = if (expected == .openai) "itemId" else "signature";
    const id = block.get("providerOptions").?.object.get(provider_key).?.object.get(id_key).?.string;
    for (content) |part| {
        if (part != .object) continue;
        const part_kind = part.object.get("type") orelse continue;
        if (part_kind != .string or !std.mem.eql(u8, part_kind.string, kind)) continue;
        const options = part.object.get("providerOptions") orelse continue;
        if (options != .object) continue;
        const provider = options.object.get(provider_key) orelse continue;
        if (provider != .object) continue;
        const sent_id = provider.object.get(id_key) orelse continue;
        if (sent_id == .string and std.mem.eql(u8, sent_id.string, id)) {
            try std.testing.expect(options.object.get("gateway") == null);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "a progress update replays as its signed block once, and as plain text when its reasoning is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const parts_json =
        "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"anthropic\":{\"signature\":\"sig-think\"}}}," ++
        "{\"type\":\"reasoning\",\"text\":\"The build is green.\\n\\n\",\"offset\":0,\"length\":21,\"providerOptions\":{\"anthropic\":{\"signature\":\"sig-note\"}}}," ++
        "{\"type\":\"text\",\"offset\":21,\"length\":11}," ++
        "{\"type\":\"tool-call\",\"toolCallId\":\"toolu_1\"}]";
    const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "anthropic/claude-opus-5.5" }, .parts_json = parts_json };
    const calls = [_]ToolCall{.{ .id = "toolu_1", .name = "ask_user_question", .arguments_json = "{}" }};
    const content = "The build is green.\n\nWhich next?";

    const Sent = struct {
        fn parts(arena_alloc: std.mem.Allocator, message: ChatMessage) ![]std.json.Value {
            const messages = [_]ChatMessage{
                .{ .role = .user, .content = "go" },
                message,
                .{ .role = .tool, .tool_call_id = "toolu_1", .tool_name = "ask_user_question", .content = "answer" },
            };
            const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(arena_alloc, "[]", &messages, .{}, .auto, null);
            const sent = try std.json.parseFromSliceLeaky(std.json.Value, arena_alloc, body, .{});
            return sent.object.get("prompt").?.array.items[1].object.get("content").?.array.items;
        }

        fn text(parts_sent: []const std.json.Value) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (parts_sent) |part| {
                if (std.mem.eql(u8, part.object.get("type").?.string, "text")) try out.appendSlice(std.testing.allocator, part.object.get("text").?.string);
            }
            return out.toOwnedSlice(std.testing.allocator);
        }
    };

    // Whole: the note goes back as its signed block, and only the text after it as text.
    const whole = try Sent.parts(alloc, .{ .role = .assistant, .content = content, .tool_calls = &calls, .provider_replay = replay });
    try std.testing.expectEqual(@as(usize, 4), whole.len);
    try std.testing.expectEqualStrings("reasoning", whole[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("sig-note", whole[1].object.get("providerOptions").?.object.get("anthropic").?.object.get("signature").?.string);
    try std.testing.expect(whole[1].object.get("offset") == null);
    const whole_text = try Sent.text(whole);
    defer std.testing.allocator.free(whole_text);
    try std.testing.expectEqualStrings("Which next?", whole_text);

    // Without its reasoning, the note is the reply's own words.
    const without_reasoning = try selectReplayParts(alloc, replay, &calls, true, false);
    const plain = try Sent.parts(alloc, .{ .role = .assistant, .content = content, .tool_calls = &calls, .provider_replay = without_reasoning });
    const plain_text = try Sent.text(plain);
    defer std.testing.allocator.free(plain_text);
    try std.testing.expectEqualStrings(content, plain_text);
    for (plain) |part| try std.testing.expect(!std.mem.eql(u8, part.object.get("type").?.string, "reasoning"));

    // Without its text, the signed blocks go back with no span into text the unit lacks.
    const without_text = try selectReplayParts(alloc, replay, &calls, false, true);
    const blocks = try Sent.parts(alloc, .{ .role = .assistant, .tool_calls = &calls, .provider_replay = without_text });
    try std.testing.expectEqual(@as(usize, 3), blocks.len);
    try std.testing.expectEqualStrings("sig-note", blocks[1].object.get("providerOptions").?.object.get("anthropic").?.object.get("signature").?.string);
}

test "selecting a progress update's replay parts frees each part it rewrote, also when an allocation fails" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, selectProgressUpdatePartsEachWay, .{});
}

fn selectProgressUpdatePartsEachWay(alloc: std.mem.Allocator) !void {
    const replay = types.ProviderReplay{
        .source = .{ .provider = .gateway, .model = "anthropic/claude-opus-5.5" },
        .parts_json = "[{\"type\":\"reasoning\",\"text\":\"Note.\",\"offset\":0,\"length\":5,\"providerOptions\":{\"anthropic\":{\"signature\":\"sig\"}}},{\"type\":\"text\",\"offset\":5,\"length\":4}]",
    };
    for ([_]struct { text: bool, reasoning: bool }{ .{ .text = false, .reasoning = true }, .{ .text = true, .reasoning = false } }) |include| {
        const maybe_selected = selectReplayParts(alloc, replay, &.{}, include.text, include.reasoning) catch |err| switch (err) {
            // The allocating writer reports a refused allocation as a failed write.
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        const selected = maybe_selected orelse return error.TestExpectedReplay;
        alloc.free(selected.parts_json);
    }
}

test "a progress update whose saved span is malformed, out of bounds, or out of order is refused, never sent" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const content = "Note.Done";
    const note = "{\"type\":\"reasoning\",\"text\":\"Note.\",\"providerOptions\":{\"anthropic\":{\"signature\":\"sig\"}}";
    for ([_]struct { parts: []const u8, bad_shape: bool }{
        .{ .parts = "[" ++ note ++ ",\"offset\":0}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"length\":5}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":-1,\"length\":5}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":0,\"length\":-5}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":0.5,\"length\":5}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":\"0\",\"length\":5}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":0,\"length\":100000000000000000000}]", .bad_shape = true },
        .{ .parts = "[" ++ note ++ ",\"offset\":0,\"length\":10}]", .bad_shape = false },
        .{ .parts = "[" ++ note ++ ",\"offset\":10,\"length\":0}]", .bad_shape = false },
        .{ .parts = "[" ++ note ++ ",\"offset\":9223372036854775807,\"length\":9223372036854775807}]", .bad_shape = false },
        // A gap before the note, and a note over text already sent.
        .{ .parts = "[" ++ note ++ ",\"offset\":2,\"length\":3}]", .bad_shape = false },
        .{ .parts = "[{\"type\":\"text\",\"offset\":0,\"length\":5}," ++ note ++ ",\"offset\":3,\"length\":6}]", .bad_shape = false },
        .{ .parts = "[" ++ note ++ ",\"offset\":0,\"length\":5}," ++ note ++ ",\"offset\":0,\"length\":5}]", .bad_shape = false },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.parts});
        const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "anthropic/claude-opus-5.5" }, .parts_json = case.parts };
        const whole = [_]ChatMessage{.{ .role = .assistant, .content = content, .provider_replay = replay }};
        try std.testing.expectError(error.InvalidProviderState, buildGatewayRequestBodyWithOptionsAndOutputLimit(arena, "[]", &whole, .{}, .auto, null));
        if (case.bad_shape) {
            try std.testing.expectError(error.InvalidProviderState, selectReplayParts(arena, replay, &.{}, true, false));
            try std.testing.expectError(error.InvalidProviderState, selectReplayParts(arena, replay, &.{}, false, true));
            continue;
        }
        // Without its signed block, the note's span still has to fit the text.
        const as_text = [_]ChatMessage{.{ .role = .assistant, .content = content, .provider_replay = try selectReplayParts(arena, replay, &.{}, true, false) }};
        try std.testing.expectError(error.InvalidProviderState, buildGatewayRequestBodyWithOptionsAndOutputLimit(arena, "[]", &as_text, .{}, .auto, null));
    }
}

test "an OpenAI compaction block replays as the custom part it came as" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const replay = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"type\":\"compaction\",\"itemId\":\"cmp_1\",\"encryptedContent\":\"sealed\"}}}]" };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "", .provider_replay = try selectReplayParts(alloc, replay, &.{}, true, false) },
        .{ .role = .user, .content = "next" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    const content = parsed.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), content.len);
    try std.testing.expectEqualStrings("custom", content[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("openai.compaction", content[0].object.get("kind").?.string);
    const options = content[0].object.get("providerOptions").?.object.get("openai").?.object;
    try std.testing.expectEqualStrings("cmp_1", options.get("itemId").?.string);
    try std.testing.expectEqualStrings("sealed", options.get("encryptedContent").?.string);
}

fn writeReplayMessages(
    alloc: std.mem.Allocator,
    writer: *std.Io.Writer,
    message: ChatMessage,
    replay: types.ProviderReplay,
    results: []const ChatMessage,
    ids: *const tool_call_ids.Projection,
    budget: ?BuildBudget,
    text_openai: vercel_model_policy.OpenAITextMetadata,
    wrote_prompt: *bool,
) !void {
    if (replay.source.provider != .gateway) return error.InvalidProviderState;
    if (replay.parts_json.len > types.ProviderReplay.max_bytes) return error.ProviderStateTooLarge;
    if (json_depth.exceedsDepth(replay.parts_json, max_replay_depth)) return error.InvalidProviderState;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, replay.parts_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidProviderState,
    };
    defer parsed.deinit();
    if (parsed.value != .array) return error.InvalidProviderState;
    var calls = try indexToolCalls(alloc, message.tool_calls);
    defer calls.deinit(alloc);
    const Entry = struct { seen: bool = false, result: ?*const ChatMessage = null };
    const entries = try alloc.alloc(Entry, message.tool_calls.len);
    defer alloc.free(entries);
    @memset(entries, .{});
    for (results) |*result| {
        const index = calls.get(result.tool_call_id orelse return error.InvalidGatewayHistory) orelse return error.InvalidGatewayHistory;
        entries[index].result = result;
    }
    const content = message.content orelse "";
    var text_end: usize = 0;
    var opened = false;
    var wrote_part = false;
    var omitted_empty_custom = false;
    const assistant_start = "{\"role\":\"assistant\",\"content\":[";
    const openPart = struct {
        fn call(w: *std.Io.Writer, is_opened: *bool, has_part: *bool, has_prompt: *bool) !void {
            if (!is_opened.*) {
                if (has_prompt.*) try w.writeByte(',');
                try w.writeAll(assistant_start);
                is_opened.* = true;
                has_prompt.* = true;
            } else if (has_part.*) try w.writeByte(',');
            has_part.* = true;
        }
    }.call;
    var batch: std.ArrayList(ChatMessage) = .empty;
    defer batch.deinit(alloc);
    var sent: usize = 0;
    var local_call = false;
    for (parsed.value.array.items) |part| {
        if (budget) |active| try active.check();
        if (part != .object) return error.InvalidProviderState;
        const kind = part.object.get("type") orelse return error.InvalidProviderState;
        if (kind != .string) return error.InvalidProviderState;
        const metadata = part.object.get("providerOptions");
        const custom_kind = if (std.mem.eql(u8, kind.string, "custom")) blk: {
            const value = part.object.get("kind") orelse return error.InvalidProviderState;
            if (value != .string or metadata == null) return error.InvalidProviderState;
            if (!try hasReplayMetadata(metadata.?, .custom, text_openai)) {
                omitted_empty_custom = true;
                continue;
            }
            break :blk value.string;
        } else null;
        const call_index = if (std.mem.eql(u8, kind.string, "tool-call")) blk: {
            const id = part.object.get("toolCallId") orelse return error.InvalidProviderState;
            if (id != .string) return error.InvalidProviderState;
            break :blk calls.get(id.string) orelse return error.InvalidProviderState;
        } else null;
        // A local call starts a new message even without intervening text.
        // Saved calls keep provider_result when provenance defaults to fx_local.
        const provider_call = if (call_index) |i| message.tool_calls[i].provider_result != null else false;
        if (!provider_call and !local_call and batch.items.len != 0 and sent + batch.items.len < results.len) {
            try writer.writeAll("]},");
            try write_tool_result_group(alloc, writer, batch.items, budget, ids);
            sent += batch.items.len;
            batch.clearRetainingCapacity();
            opened = false;
            wrote_part = false;
        }
        try openPart(writer, &opened, &wrote_part, wrote_prompt);
        if (std.mem.eql(u8, kind.string, "reasoning")) {
            const text_value = part.object.get("text") orelse return error.InvalidProviderState;
            if (text_value != .string) return error.InvalidProviderState;
            // A progress update the reply showed: its block goes back signed,
            // and the bytes it showed are not sent again as text.
            if (try replayTextSpan(part)) |span| {
                if (span.offset > content.len or span.length > content.len - span.offset) return error.InvalidProviderState;
                if (span.offset != text_end and !separatesReplayText(content, text_end, span.offset)) return error.InvalidProviderState;
                text_end = span.offset + span.length;
            }
            try writer.writeAll("{\"type\":\"reasoning\",\"text\":");
            try text_utils.writeJsonCompact(text_value.string, writer);
            try writeReplayMetadata(writer, metadata, .reasoning, text_openai);
            try writer.writeByte('}');
        } else if (std.mem.eql(u8, kind.string, "text")) {
            const span = try replayTextSpan(part) orelse return error.InvalidProviderState;
            const offset = span.offset;
            const length = span.length;
            if (offset > content.len or length > content.len - offset) return error.InvalidProviderState;
            if (offset != text_end and !separatesReplayText(content, text_end, offset)) return error.InvalidProviderState;
            text_end = offset + length;
            try writer.writeAll("{\"type\":\"text\",\"text\":");
            try text_utils.writeJsonCompact(content[offset..text_end], writer);
            try writeReplayMetadata(writer, metadata, .text, text_openai);
            try writer.writeByte('}');
        } else if (custom_kind) |kind_name| {
            // A provider item with no text of its own, such as OpenAI's
            // compaction block, sent back as it came.
            try writer.writeAll("{\"type\":\"custom\",\"kind\":");
            try text_utils.writeJsonCompact(kind_name, writer);
            try writeReplayMetadata(writer, metadata, .custom, text_openai);
            try writer.writeByte('}');
        } else if (call_index) |index| {
            const entry = &entries[index];
            if (entry.seen) return error.InvalidProviderState;
            entry.seen = true;
            try writeToolCallPart(writer, message.tool_calls[index], metadata, ids);
            if (!provider_call) local_call = true;
            if (sent != 0 or (!local_call and results.len > 1)) {
                try batch.append(alloc, (entry.result orelse return error.InvalidGatewayHistory).*);
            }
        } else return error.InvalidProviderState;
    }
    if (text_end < content.len) {
        try openPart(writer, &opened, &wrote_part, wrote_prompt);
        try writer.writeAll("{\"type\":\"text\",\"text\":");
        try text_utils.writeJsonCompact(content[text_end..], writer);
        try writer.writeByte('}');
    }
    for (message.tool_calls, entries) |call, entry| {
        if (entry.seen) continue;
        try openPart(writer, &opened, &wrote_part, wrote_prompt);
        try writeToolCallPart(writer, call, null, ids);
        if (sent != 0) try batch.append(alloc, (entry.result orelse return error.InvalidGatewayHistory).*);
    }
    if (!opened) {
        if (omitted_empty_custom) if (message.replay_fallback) |text| if (text.len > 0) try writeReplayFallback(writer, text, wrote_prompt);
        return;
    }
    try writer.writeAll("]}");
    if (results.len != 0) {
        try writer.writeByte(',');
        try write_tool_result_group(alloc, writer, if (sent == 0) results else batch.items, budget, ids);
    }
}

fn writeReplayFallback(writer: *std.Io.Writer, text: []const u8, wrote_prompt: *bool) !void {
    if (wrote_prompt.*) try writer.writeByte(',');
    try writer.writeAll("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":");
    try text_utils.writeJsonCompact(text, writer);
    try writer.writeAll("}]}");
    wrote_prompt.* = true;
}

const ReplayTextSpan = struct { offset: usize, length: usize };

/// The span of the message's content a replay part covers, from its `offset`
/// and `length`, or null when it names none.
fn replayTextSpan(part: std.json.Value) error{InvalidProviderState}!?ReplayTextSpan {
    const offset_value = part.object.get("offset");
    const length_value = part.object.get("length");
    if (offset_value == null and length_value == null) return null;
    if (offset_value == null or length_value == null) return error.InvalidProviderState;
    if (offset_value.? != .integer or length_value.? != .integer) return error.InvalidProviderState;
    return .{
        .offset = std.math.cast(usize, offset_value.?.integer) orelse return error.InvalidProviderState,
        .length = std.math.cast(usize, length_value.?.integer) orelse return error.InvalidProviderState,
    };
}

/// Separator-joined messages replay as their own text, without the separator.
fn separatesReplayText(content: []const u8, text_end: usize, offset: usize) bool {
    return text_end > 0 and offset > text_end and
        std.mem.eql(u8, content[text_end..offset], types.ProviderReplay.message_separator);
}

pub fn formatGatewayRequestShapeSummary(alloc: std.mem.Allocator, payload: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    try out.writer.print("bytes={d}", .{payload.len});

    // Request body wraps parts_json in {"prompt":[{"role":"assistant","content":...}]} (+3 levels).
    if (json_depth.exceedsDepth(payload, max_replay_depth + 3)) {
        try out.writer.writeAll(" parse_error=JsonTooDeep");
        return try out.toOwnedSlice();
    }

    var parsed = std.json.parseFromSlice(std.json.Value, alloc, payload, .{}) catch |err| {
        try out.writer.print(" parse_error={s}", .{@errorName(err)});
        return try out.toOwnedSlice();
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try out.writer.print(" root={s}", .{gateway_error_format.jsonKindName(parsed.value)});
        return try out.toOwnedSlice();
    }

    if (parsed.value.object.get("prompt")) |prompt| {
        if (prompt == .array) {
            try out.writer.print(" prompt_count={d}", .{prompt.array.items.len});
            const limit = @min(prompt.array.items.len, max_prompt_shape_entries);
            for (prompt.array.items[0..limit], 0..) |entry, i| {
                try out.writer.print(" prompt.{d}", .{i});
                if (entry == .object) {
                    if (entry.object.get("role")) |role_value| {
                        try out.writer.writeAll(" role=");
                        if (role_value == .string) {
                            try appendSafeShapeToken(&out.writer, role_value.string);
                        } else {
                            try out.writer.writeAll(gateway_error_format.jsonKindName(role_value));
                        }
                    } else {
                        try out.writer.writeAll(" role=missing");
                    }
                    if (entry.object.get("content")) |content_value| {
                        try out.writer.print(" content={s}", .{gateway_error_format.jsonKindName(content_value)});
                        if (content_value == .array) try out.writer.print(" parts={d}", .{content_value.array.items.len});
                    } else {
                        try out.writer.writeAll(" content=missing");
                    }
                } else {
                    try out.writer.print(" entry={s}", .{gateway_error_format.jsonKindName(entry)});
                }
            }
            if (prompt.array.items.len > limit) {
                try out.writer.print(" prompt_omitted={d}", .{prompt.array.items.len - limit});
            }
        } else {
            try out.writer.print(" prompt={s}", .{gateway_error_format.jsonKindName(prompt)});
        }
    } else {
        try out.writer.writeAll(" prompt=missing");
    }

    if (parsed.value.object.get("tools")) |tools| {
        try out.writer.print(" tools={s}", .{gateway_error_format.jsonKindName(tools)});
        if (tools == .array) try out.writer.print(" tools_count={d}", .{tools.array.items.len});
    }

    if (parsed.value.object.get("toolChoice")) |tool_choice| {
        if (tool_choice == .object) {
            if (tool_choice.object.get("type")) |type_value| {
                try out.writer.writeAll(" toolChoice=");
                if (type_value == .string) {
                    try appendSafeShapeToken(&out.writer, type_value.string);
                } else {
                    try out.writer.writeAll(gateway_error_format.jsonKindName(type_value));
                }
            } else {
                try out.writer.writeAll(" toolChoice=object");
            }
        } else {
            try out.writer.print(" toolChoice={s}", .{gateway_error_format.jsonKindName(tool_choice)});
        }
    }

    if (parsed.value.object.get("providerOptions")) |provider_options| {
        try out.writer.print(" providerOptions={s}", .{gateway_error_format.jsonKindName(provider_options)});
        if (provider_options == .object) try out.writer.print(" providerOptions_count={d}", .{provider_options.object.count()});
    }

    return try out.toOwnedSlice();
}

fn appendSafeShapeToken(writer: *std.Io.Writer, raw: []const u8) !void {
    var wrote = false;
    var last_was_underscore = false;
    for (raw) |c| {
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', '[', ']' => {
                try writer.writeByte(c);
                wrote = true;
                last_was_underscore = c == '_';
            },
            else => {
                if (!last_was_underscore) {
                    try writer.writeByte('_');
                    wrote = true;
                    last_was_underscore = true;
                }
            },
        }
    }
    if (!wrote) try writer.writeAll("unknown");
}

test "roleName returns exact gateway role strings" {
    try std.testing.expectEqualStrings("system", roleName(.system));
    try std.testing.expectEqualStrings("user", roleName(.user));
    try std.testing.expectEqualStrings("assistant", roleName(.assistant));
    try std.testing.expectEqualStrings("tool", roleName(.tool));
}

test "gateway request serializes an optional structured response format" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{.{ .role = .user, .content = "inspect" }};
    var schema = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"type\":\"object\",\"additionalProperties\":false}",
        .{},
    );
    defer schema.deinit();
    const body = try buildGatewayRequestBodyValidated(
        alloc,
        "[]",
        &messages,
        .{},
        "none",
        null,
        null,
        .{
            .name = "fx_vision_evidence",
            .description = "Evidence \"only\"",
            .schema = schema.value,
        },
        null,
    );
    defer alloc.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const format = parsed.value.object.get("responseFormat").?;
    try std.testing.expectEqualStrings("json", format.object.get("type").?.string);
    try std.testing.expectEqualStrings("fx_vision_evidence", format.object.get("name").?.string);
    try std.testing.expectEqualStrings("Evidence \"only\"", format.object.get("description").?.string);
    try std.testing.expectEqualStrings("object", format.object.get("schema").?.object.get("type").?.string);

    const plain = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(plain);
    var plain_parsed = try std.json.parseFromSlice(std.json.Value, alloc, plain, .{});
    defer plain_parsed.deinit();
    try std.testing.expect(plain_parsed.value.object.get("responseFormat") == null);

    try std.testing.expectError(
        error.InvalidStructuredResponseSchema,
        buildGatewayRequestBodyValidated(
            alloc,
            "[]",
            &messages,
            .{},
            "none",
            null,
            null,
            .{
                .name = "invalid",
                .description = "invalid",
                .schema = .{ .string = "not json" },
            },
            null,
        ),
    );
}

test "writeChatMessageJson serializes user text plus image file parts through core image writer" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    {
        var file = try tmp.dir.createFile(std.testing.io, "image.png", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "\x89PNG\r\n\x1a\nabc");
    }

    const image_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "image.png");
    defer alloc.free(image_path);

    const source = [_]types.ImageAttachment{.{
        .id = 1,
        .path = @constCast(image_path),
        .media_type = @constCast("image/png"),
    }};
    const images = try types.dupeImageAttachmentSlice(alloc, &source);
    defer types.freeImageAttachmentSlice(alloc, images);
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const snapshot_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
    defer alloc.free(snapshot_dir);
    try image_attachments.captureImageSnapshot(alloc, &images[0], snapshot_dir);

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeChatMessageJsonInner(alloc, &out.writer, .{
        .role = .user,
        .content = "look",
        .images = images,
    }, null, null, &.{}, .none);
    const json = out.written();

    try std.testing.expect(std.mem.find(u8, json, "\"type\":\"text\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"text\":\"look\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"type\":\"file\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"mediaType\":\"image/png\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"data\":{\"type\":\"data\",\"data\":\"iVBORw0KGgphYmM=\"}") != null);
}

test "writeChatMessageJson serializes assistant tool call input as raw json" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeChatMessageJsonInner(alloc, &out.writer, .{
        .role = .assistant,
        .content = "I will read it",
        .tool_calls = &calls,
    }, null, null, &.{}, .none);
    const json = out.written();

    try std.testing.expect(std.mem.find(u8, json, "\"type\":\"tool-call\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"toolCallId\":\"call_1\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"toolName\":\"read_file\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"input\":{\"path\":\"src/main.zig\"}") != null);
}

test "writeChatMessageJson serializes tool-result fallbacks and escaped output" {
    const alloc = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();

    try writeChatMessageJsonInner(alloc, &out.writer, .{
        .role = .tool,
        .content = "line\n\ttext",
    }, null, null, &.{}, .none);
    const json = out.written();

    try std.testing.expect(std.mem.find(u8, json, "\"type\":\"tool-result\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"toolCallId\":\"\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"toolName\":\"unknown\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"value\":\"line\\n\\ttext\"") != null);
}

test "writeChatMessageJson maps tool result status to the Vercel output variant" {
    const denial = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"policy_denied\"}}";
    const review_hold = "{\"error\":{\"type\":\"tool_review_held\",\"reason\":\"review_caution\"}}";
    const malformed_denial = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"review_caution\"}}";
    const cases = [_]struct {
        name: []const u8,
        status: ?types.PersistedToolStatus,
        content: []const u8,
        output_type: []const u8,
        content_field: []const u8,
    }{
        .{ .name = "no status", .status = null, .content = "untyped result", .output_type = "text", .content_field = "value" },
        .{ .name = "a success", .status = .success, .content = "successful result", .output_type = "text", .content_field = "value" },
        .{ .name = "an ordinary failure", .status = .failure, .content = "ordinary failure", .output_type = "error-text", .content_field = "value" },
        .{ .name = "a permission denial", .status = .failure, .content = denial, .output_type = "execution-denied", .content_field = "reason" },
        .{ .name = "a review hold", .status = .failure, .content = review_hold, .output_type = "execution-denied", .content_field = "reason" },
        .{ .name = "a denial marked as a success", .status = .success, .content = denial, .output_type = "text", .content_field = "value" },
        .{ .name = "a denial with the wrong error type", .status = .failure, .content = malformed_denial, .output_type = "error-text", .content_field = "value" },
    };

    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();

        try writeChatMessageJsonInner(std.testing.allocator, &out.writer, .{
            .role = .tool,
            .content = case.content,
            .tool_call_id = "call_1",
            .tool_name = "terminal",
            .tool_result_status = case.status,
        }, null, null, &.{}, .none);

        var parsed = try std.json.parseFromSlice(
            std.json.Value,
            std.testing.allocator,
            out.written(),
            .{},
        );
        defer parsed.deinit();
        const result = parsed.value.object.get("content").?.array.items[0].object;
        const output = result.get("output").?.object;

        try std.testing.expectEqualStrings("call_1", result.get("toolCallId").?.string);
        try std.testing.expectEqualStrings("terminal", result.get("toolName").?.string);
        try std.testing.expectEqualStrings(case.output_type, output.get("type").?.string);
        try std.testing.expectEqualStrings(case.content, output.get(case.content_field).?.string);
        const absent_field = if (std.mem.eql(u8, case.content_field, "value")) "reason" else "value";
        try std.testing.expect(output.get(absent_field) == null);
    }
}

test "Gateway request replays reasoning and call metadata without changing canonical input" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "call-1", .name = "read_file", .arguments_json = "{\"path\":\"file\"}" }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "visible", .tool_calls = &calls, .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "test" },
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque\"}}},{\"type\":\"text\",\"offset\":0,\"length\":7},{\"type\":\"tool-call\",\"toolCallId\":\"call-1\",\"providerOptions\":{\"vertex\":{\"thoughtSignature\":\"signature\"}}}]",
        } },
        .{ .role = .tool, .tool_call_id = "call-1", .tool_name = "read_file", .content = "result" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const parts = parsed.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), parts.len);
    try std.testing.expectEqualStrings("reasoning", parts[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("opaque", parts[0].object.get("providerOptions").?.object.get("openai").?.object.get("reasoningEncryptedContent").?.string);
    try std.testing.expectEqualStrings("visible", parts[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("read_file", parts[2].object.get("toolName").?.string);
    try std.testing.expectEqualStrings("file", parts[2].object.get("input").?.object.get("path").?.string);
    try std.testing.expectEqualStrings("signature", parts[2].object.get("providerOptions").?.object.get("vertex").?.object.get("thoughtSignature").?.string);
}

test "Gateway request replays separated messages as their own text" {
    const alloc = std.testing.allocator;
    const parts_json = "[{\"type\":\"text\",\"offset\":0,\"length\":9,\"providerOptions\":{\"openai\":{\"itemId\":\"A\",\"phase\":\"commentary\"}}}," ++
        "{\"type\":\"text\",\"offset\":11,\"length\":5,\"providerOptions\":{\"openai\":{\"itemId\":\"B\",\"phase\":\"final_answer\"}}}]";
    const messages = [_]ChatMessage{.{ .role = .assistant, .content = "Checking.\n\nDone.", .provider_replay = .{
        .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" },
        .parts_json = parts_json,
    } }};
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const parts = parsed.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), parts.len);
    try std.testing.expectEqualStrings("Checking.", parts[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("commentary", parts[0].object.get("providerOptions").?.object.get("openai").?.object.get("phase").?.string);
    try std.testing.expectEqualStrings("Done.", parts[1].object.get("text").?.string);
    try std.testing.expectEqualStrings("final_answer", parts[1].object.get("providerOptions").?.object.get("openai").?.object.get("phase").?.string);

    for ([_]struct { name: []const u8, content: []const u8, parts_json: []const u8 }{
        // Only the exact separator may sit between replayed spans.
        .{ .name = "a one-byte separator", .content = "Checking.\nDone.", .parts_json = "[{\"type\":\"text\",\"offset\":0,\"length\":9},{\"type\":\"text\",\"offset\":10,\"length\":5}]" },
        .{ .name = "a separator that is not the exact one", .content = "Checking.xxDone.", .parts_json = "[{\"type\":\"text\",\"offset\":0,\"length\":9},{\"type\":\"text\",\"offset\":11,\"length\":5}]" },
        // A separator never precedes the first message.
        .{ .name = "a separator before the first message", .content = "\n\nDone.", .parts_json = "[{\"type\":\"text\",\"offset\":2,\"length\":5}]" },
    }) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        const invalid = [_]ChatMessage{.{ .role = .assistant, .content = case.content, .provider_replay = .{
            .source = .{ .provider = .gateway, .model = "test" },
            .parts_json = case.parts_json,
        } }};
        try std.testing.expectError(error.InvalidProviderState, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &invalid, .{}, .auto, null));
    }
}

test "Gateway automatic caching preserves transient context and grouped tool results" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "first", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "second", .name = "read_file", .arguments_json = "{}" },
    };
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "stable instructions" },
        .{ .role = .system, .content = "runtime context" },
        .{ .role = .user, .content = "read both" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "first", .tool_name = "read_file", .content = "A" },
        .{ .role = .tool, .tool_call_id = "second", .tool_name = "read_file", .content = "B" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .prompt_caching = true,
            .fast = true,
            .parallel_tool_calls = false,
        },
        .auto,
        null,
    );
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const options = parsed.value.object.get("providerOptions").?.object;
    const gateway = options.get("gateway").?.object;
    const caching = gateway.get("caching") orelse return error.TestExpectedAutomaticCaching;
    try std.testing.expectEqualStrings("auto", caching.string);
    try std.testing.expectEqualStrings("fast", gateway.get("speed").?.string);
    try std.testing.expect(!options.get("xai").?.object.get("parallelToolCalls").?.bool);
    try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqualStrings("runtime context", prompt[1].object.get("content").?.string);
    const results = prompt[4].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("A", results[0].object.get("output").?.object.get("value").?.string);
    try std.testing.expectEqualStrings("B", results[1].object.get("output").?.object.get("value").?.string);

    const default_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .fast = true,
            .parallel_tool_calls = false,
        },
        .auto,
        null,
    );
    defer alloc.free(default_body);
    const without_cache_option = try std.mem.replaceOwned(u8, alloc, body, ",\"caching\":\"auto\"", "");
    defer alloc.free(without_cache_option);
    try std.testing.expectEqualStrings(default_body, without_cache_option);
}

test "buildGatewayRequestBodyWithOptions keeps Anthropic default silent and named effort provider neutral" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const default_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(default_body);
    var default_parsed = try std.json.parseFromSlice(std.json.Value, alloc, default_body, .{});
    defer default_parsed.deinit();
    try std.testing.expect(default_parsed.value.object.get("reasoning") == null);
    try std.testing.expect(default_parsed.value.object.get("providerOptions") == null);

    const named_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .reasoning = types.ReasoningEffort.literal("future-tier"),
        },
        .auto,
        null,
    );
    defer alloc.free(named_body);
    var named_parsed = try std.json.parseFromSlice(std.json.Value, alloc, named_body, .{});
    defer named_parsed.deinit();
    try std.testing.expectEqualStrings("future-tier", named_parsed.value.object.get("reasoning").?.string);
    try std.testing.expect(named_parsed.value.object.get("providerOptions") == null);
}

test "buildGatewayRequestBodyWithOptions omits reasoning for auto and sends none verbatim" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const omitted = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(omitted);
    const auto_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .reasoning = types.ReasoningEffort.auto,
        },
        .auto,
        null,
    );
    defer alloc.free(auto_body);
    try std.testing.expectEqualStrings(omitted, auto_body);

    const none_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .reasoning = types.ReasoningEffort.literal("none"),
        },
        .auto,
        null,
    );
    defer alloc.free(none_body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, none_body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("none", parsed.value.object.get("reasoning").?.string);
    try std.testing.expect(parsed.value.object.get("providerOptions") == null);
}

test "buildGatewayRequestBodyWithOptions sends max effort unchanged" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .reasoning = types.ReasoningEffort.literal("max"),
        },
        .auto,
        null,
    );
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("max", parsed.value.object.get("reasoning").?.string);
}

/// `body` with an effort update for `label` right before the user message
/// whose text is `user_text`. Caller owns the result.
fn withEffortUpdateBefore(alloc: std.mem.Allocator, body: []const u8, user_text: []const u8, label: []const u8) ![]u8 {
    const user = try alloc.print("{{\"role\":\"user\",\"content\":[{{\"type\":\"text\",\"text\":\"{s}\"", .{user_text});
    defer alloc.free(user);
    const at = std.mem.find(u8, body, user) orelse return error.TestUnexpectedResult;
    const update = try alloc.print("{{\"role\":\"system\",\"content\":\"\",\"providerOptions\":{{\"openai\":{{\"reasoningEffortUpdate\":\"{s}\"}}}}}},", .{label});
    defer alloc.free(update);
    return std.mem.concat(alloc, u8, &.{ body[0..at], update, body[at..] });
}

test "a request prints each turn's saved update right before its message, and nothing else moves" {
    const alloc = std.testing.allocator;
    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("medium"), effort("high"), effort("xhigh") };
    // Turns 2 and 4 saved an update; turns 1 and 3 saved none.
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "instructions", .cache_breakpoint = true },
        .{ .role = .user, .content = "q1" },
        .{ .role = .assistant, .content = "a1" },
        .{ .role = .user, .content = "q2", .effort_update = effort("low") },
        .{ .role = .assistant, .content = "a2" },
        .{ .role = .user, .content = "q3" },
        .{ .role = .assistant, .content = "a3" },
        .{ .role = .user, .content = "q4", .effort_update = effort("medium") },
    };
    const without_updates: model_capabilities.ResolvedProviderOptions = .{ .reasoning = effort("high"), .prompt_caching = true, .cache_markers = .openai };
    var with_updates = without_updates;
    with_updates.effort_updates = .{ .listed = .fromSlice(&listed) };

    const plain = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, without_updates, .auto, null);
    defer alloc.free(plain);
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, with_updates, .auto, null);
    defer alloc.free(body);

    // Byte for byte the request without updates, with each saved update
    // right before its turn's message; fx's cache marker stays where it was.
    const turn_two = try withEffortUpdateBefore(alloc, plain, "q2", "low");
    defer alloc.free(turn_two);
    const expected = try withEffortUpdateBefore(alloc, turn_two, "q4", "medium");
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, body);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":\"high\"") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "promptCacheBreakpoint"));
}

test "a request without effort updates prints none, whatever its turns saved" {
    const alloc = std.testing.allocator;
    const effort = types.ReasoningEffort.literal;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "q1" },
        .{ .role = .assistant, .content = "a1" },
        .{ .role = .user, .content = "q2", .effort_update = effort("low") },
    };
    // A Claude model or GPT-5.5: the request's own effort is the current one.
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .reasoning = effort("low") }, .auto, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "reasoningEffortUpdate") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"system\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":\"low\"") != null);
}

test "a saved update the current model does not list is left out" {
    const alloc = std.testing.allocator;
    const effort = types.ReasoningEffort.literal;
    // Another GPT-6 model with no medium: the provider would reject it.
    const listed = [_]types.ReasoningEffort{ effort("low"), effort("high") };
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "q1", .effort_update = effort("medium") },
        .{ .role = .assistant, .content = "a1" },
        .{ .role = .user, .content = "q2", .effort_update = effort("low") },
    };
    const without_updates: model_capabilities.ResolvedProviderOptions = .{ .reasoning = effort("high") };
    var with_updates = without_updates;
    with_updates.effort_updates = .{ .listed = .fromSlice(&listed) };
    const plain = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, without_updates, .auto, null);
    defer alloc.free(plain);
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, with_updates, .auto, null);
    defer alloc.free(body);
    const expected = try withEffortUpdateBefore(alloc, plain, "q2", "low");
    defer alloc.free(expected);
    try std.testing.expectEqualStrings(expected, body);
}

test "required gateway request serializes required tool choice and max output" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const body = try buildGatewayRequiredToolRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, 4096);
    defer alloc.free(body);

    try std.testing.expectEqualStrings(
        "{\"prompt\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"question\"}]}],\"tools\":[],\"toolChoice\":{\"type\":\"required\"},\"maxOutputTokens\":4096}",
        body,
    );
}

test "required gateway request validates history" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
        .{ .role = .tool, .content = "orphan", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayRequiredToolRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, 4096),
    );
}

test "gateway request rejects system messages after conversation" {
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
        .{ .role = .system, .content = "late instruction" },
    };

    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null),
    );
}

test "pending tool review closes the exact assistant step with synthetic pending results" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]ChatMessage{.{ .role = .system, .content = "Review only install." }};
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Install dependencies." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "install", .name = "run_command", .arguments_json = "{\"command\":\"pnpm install\"}" },
            .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"package.json\"}" },
        } },
    };

    const body = try buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
        std.testing.allocator,
        "[]",
        &instructions,
        &messages,
        &.{},
        "install",
        .{ .reasoning = types.ReasoningEffort.literal("minimal") },
        2048,
        deadline,
        &cancel,
    );
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"install\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"read\"") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "\"role\":\"tool\""));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, body, "\"type\":\"tool-result\""));
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, body, "Tool call has not executed; it is pending permission review."),
    );
    const system_index = std.mem.find(u8, body, "\"role\":\"system\"").?;
    const user_index = std.mem.find(u8, body, "\"role\":\"user\"").?;
    try std.testing.expect(system_index < user_index);
    try std.testing.expect(std.mem.find(u8, body, "\"maxOutputTokens\":2048") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"reasoning\":\"minimal\"") != null);
    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayRequestBodyWithOptionsAndOutputLimit(std.testing.allocator, "[]", &messages, .{}, .auto, null),
    );
}

test "pending tool review puts the reviewer's read turns after the placeholder results" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]ChatMessage{.{ .role = .system, .content = "Review only install." }};
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Install dependencies." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "install", .name = "run_command", .arguments_json = "{\"command\":\"pnpm install\"}" },
        } },
    };
    const read_calls = [_]types.ToolCall{
        .{ .id = "read_1", .name = "read_prior_result", .arguments_json = "{\"handle\":\"answers-1\",\"start_byte\":1,\"byte_count\":100}" },
    };
    const read_turns = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &read_calls },
        .{ .role = .tool, .content = "read-result-marker", .tool_call_id = "read_1", .tool_name = "read_prior_result" },
    };

    const body = try buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
        std.testing.allocator,
        "[]",
        &instructions,
        &messages,
        &read_turns,
        "install",
        .{},
        2048,
        deadline,
        &cancel,
    );
    defer std.testing.allocator.free(body);

    const placeholder = std.mem.find(u8, body, "Tool call has not executed").?;
    const read_call = std.mem.find(u8, body, "read_prior_result").?;
    const read_result = std.mem.find(u8, body, "read-result-marker").?;
    try std.testing.expect(placeholder < read_call);
    try std.testing.expect(read_call < read_result);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "read-result-marker"));

    // A read result without its call breaks the history, so the review fails closed.
    const orphan_result = [_]ChatMessage{read_turns[1]};
    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
            std.testing.allocator,
            "[]",
            &instructions,
            &messages,
            &orphan_result,
            "install",
            .{},
            2048,
            deadline,
            &cancel,
        ),
    );
}

test "pending review and model requests enforce the same prompt lanes" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Read this." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "read", .name = "read_file", .arguments_json = "{}" },
        } },
    };
    const invalid = [_]ChatMessage{
        .{ .role = .user, .content = "not instructions" },
        .{ .role = .system },
        .{ .role = .system, .content = "rules", .provider_replay = .{ .source = .{ .provider = .gateway, .model = "test" }, .parts_json = "{}" } },
        .{ .role = .system, .content = "rules", .permission_feedback = true },
    };
    for (invalid, 0..) |instruction, index| {
        errdefer std.debug.print("failed case: {d}\n", .{index});
        const request = stream_provider.RequestData{
            .model = "review-model",
            .instructions = &.{instruction},
            .messages = &messages,
            .tool_choice = .auto,
            .provider_options = .{},
        };
        try std.testing.expectError(error.InvalidProviderPrompt, request.validatePrompt());
        try std.testing.expectError(
            error.InvalidGatewayHistory,
            buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
                std.testing.allocator,
                "[]",
                &.{instruction},
                &messages,
                &.{},
                "read",
                .{},
                2048,
                deadline,
                &cancel,
            ),
        );
    }
}

test "pending tool review rejects missing or duplicate target ids" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const instructions = [_]ChatMessage{.{ .role = .system, .content = "Review it." }};
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Run this." },
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "duplicate", .name = "run_command", .arguments_json = "{}" },
            .{ .id = "duplicate", .name = "read_file", .arguments_json = "{}" },
        } },
    };

    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
            std.testing.allocator,
            "[]",
            &instructions,
            &messages,
            &.{},
            "duplicate",
            .{},
            2048,
            deadline,
            &cancel,
        ),
    );
    try std.testing.expectError(
        error.InvalidGatewayHistory,
        buildGatewayPendingToolReviewRequestBodyWithMaxOutputTokens(
            std.testing.allocator,
            "[]",
            &instructions,
            &messages,
            &.{},
            "missing",
            .{},
            2048,
            deadline,
            &cancel,
        ),
    );
}

test "pending tool review context leaves out the pending call and keeps its shape checks" {
    var cancel = std.atomic.Value(bool).init(false);
    const deadline = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{
        .clock = .awake,
        .raw = .fromMilliseconds(1000),
    });
    const user = ChatMessage{ .role = .user, .content = "Install dependencies." };
    const messages = [_]ChatMessage{
        user,
        .{ .role = .assistant, .tool_calls = &.{
            .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"package.json\"}" },
            .{ .id = "install", .name = "run_command", .arguments_json = "{\"command\":\"pnpm install\"}" },
        } },
    };
    const context = try pendingToolReviewContext(std.testing.allocator, &messages, "install", deadline, &cancel);
    try std.testing.expectEqual(@as(usize, 1), context.len);
    try std.testing.expectEqual(ChatRole.user, context[0].role);
    try std.testing.expect(context[0].content.?.ptr == user.content.?.ptr);

    const call = [_]ToolCall{.{ .id = "run", .name = "run_command", .arguments_json = "{}" }};
    const no_pending = [_]ChatMessage{ user, .{ .role = .user, .content = "Run it." } };
    const no_calls = [_]ChatMessage{ user, .{ .role = .assistant, .content = "I will run it." } };
    const one_call = [_]ChatMessage{ user, .{ .role = .assistant, .tool_calls = &call } };
    const shared = [_]ChatMessage{ user, .{ .role = .assistant, .tool_calls = &.{
        .{ .id = "run", .name = "run_command", .arguments_json = "{}" },
        .{ .id = "run", .name = "read_file", .arguments_json = "{}" },
    } } };
    const cases = [_]struct { name: []const u8, messages: []const ChatMessage, target: []const u8 }{
        .{ .name = "no messages", .messages = &.{}, .target = "run" },
        .{ .name = "no pending assistant message", .messages = &no_pending, .target = "run" },
        .{ .name = "a pending message with no calls", .messages = &no_calls, .target = "run" },
        .{ .name = "a target call that is not there", .messages = &one_call, .target = "missing" },
        .{ .name = "an empty target id", .messages = &one_call, .target = "" },
        .{ .name = "two calls with the target id", .messages = &shared, .target = "run" },
    };
    for (cases) |case| {
        errdefer std.debug.print("failed case: {s}\n", .{case.name});
        try std.testing.expectError(
            error.InvalidGatewayHistory,
            pendingToolReviewContext(std.testing.allocator, case.messages, case.target, deadline, &cancel),
        );
        try std.testing.expectError(
            error.InvalidGatewayHistory,
            expandPendingToolReviewMessages(std.testing.allocator, case.messages, case.target, deadline, &cancel),
        );
    }
}

test "pending tool review context stops at its deadline and on cancel" {
    var cancel = std.atomic.Value(bool).init(false);
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Run this." },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "run", .name = "run_command", .arguments_json = "{}" }} },
    };
    const ahead = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(60_000) });
    const reached = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(0) });
    try std.testing.expectEqual(@as(usize, 1), (try pendingToolReviewContext(std.testing.allocator, &messages, "run", ahead, &cancel)).len);
    try std.testing.expectError(error.TimedOut, pendingToolReviewContext(std.testing.allocator, &messages, "run", reached, &cancel));
    cancel.store(true, .seq_cst);
    try std.testing.expectError(error.Cancelled, pendingToolReviewContext(std.testing.allocator, &messages, "run", ahead, &cancel));
}

test "buildGatewayRequestBodyWithOptions serializes Gateway Fast provider options" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .reasoning = types.ReasoningEffort.literal("future-tier"),
            .fast = true,
        },
        .auto,
        null,
    );
    defer alloc.free(body);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("future-tier", parsed.value.object.get("reasoning").?.string);
    try std.testing.expect(parsed.value.object.get("fast") == null);
    const provider_options = parsed.value.object.get("providerOptions").?;
    const gateway = provider_options.object.get("gateway").?;
    try std.testing.expectEqualStrings("fast", gateway.object.get("speed").?.string);

    const automatic = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(automatic);
    var parsed_automatic = try std.json.parseFromSlice(std.json.Value, alloc, automatic, .{});
    defer parsed_automatic.deinit();
    try std.testing.expect(parsed_automatic.value.object.get("reasoning") == null);
    try std.testing.expect(parsed_automatic.value.object.get("fast") == null);
    try std.testing.expect(parsed_automatic.value.object.get("providerOptions") == null);
}

test "buildGatewayRequestBodyWithOptions serializes provider routing options" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };
    const order = [_][]const u8{ "azure", "anthropic" };

    const ordered = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .provider_order = &order,
        },
        .auto,
        null,
    );
    defer alloc.free(ordered);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, ordered, .{});
    defer parsed.deinit();
    const gateway = parsed.value.object.get("providerOptions").?.object.get("gateway").?.object;
    try std.testing.expect(gateway.get("only") == null);
    const order_items = gateway.get("order").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), order_items.len);
    try std.testing.expectEqualStrings("azure", order_items[0].string);
    try std.testing.expectEqualStrings("anthropic", order_items[1].string);

    const strict = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .fast = true,
            .provider_order = &order,
            .provider_strict = true,
        },
        .auto,
        null,
    );
    defer alloc.free(strict);
    try std.testing.expect(std.mem.find(u8, strict, "\"gateway\":{\"speed\":\"fast\",\"only\":[\"azure\",\"anthropic\"]}") != null);
}

test "buildGatewayRequestBodyWithOptions combines Gateway Fast and xai options" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "question" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[]",
        &messages,
        .{
            .fast = true,
            .parallel_tool_calls = true,
        },
        .auto,
        null,
    );
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"providerOptions\":{\"gateway\":{\"speed\":\"fast\"},\"xai\":{\"parallelToolCalls\":true}}") != null);
}

test "formatGatewayRequestShapeSummary reports content kinds without request content" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"SECRET_TOOL_ARGUMENT_PATH\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "SECRET_SYSTEM_PROMPT" },
        .{ .role = .user, .content = "SECRET_USER_PROMPT" },
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "SECRET_TOOL_OUTPUT", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(
        alloc,
        "[{\"name\":\"SECRET_TOOL_SCHEMA\"}]",
        &messages,
        .{},
        .auto,
        null,
    );
    defer alloc.free(body);

    const valid_summary = try formatGatewayRequestShapeSummary(alloc, body);
    defer alloc.free(valid_summary);

    try std.testing.expect(std.mem.find(u8, valid_summary, "prompt_count=4") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "prompt.0 role=system content=string") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "prompt.1 role=user content=array") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "prompt.2 role=assistant content=array") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "prompt.3 role=tool content=array") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "tools_count=1") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "toolChoice=auto") != null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "SECRET_SYSTEM_PROMPT") == null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "SECRET_USER_PROMPT") == null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "SECRET_TOOL_ARGUMENT_PATH") == null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "SECRET_TOOL_OUTPUT") == null);
    try std.testing.expect(std.mem.find(u8, valid_summary, "SECRET_TOOL_SCHEMA") == null);

    const mutated =
        \\{"prompt":[{"role":"system","content":[{"type":"text","text":"SECRET_MUTATED_SYSTEM"}]}],"tools":[],"toolChoice":{"type":"auto"}}
    ;
    const mutated_summary = try formatGatewayRequestShapeSummary(alloc, mutated);
    defer alloc.free(mutated_summary);

    try std.testing.expect(std.mem.find(u8, mutated_summary, "prompt.0 role=system content=array") != null);
    try std.testing.expect(std.mem.find(u8, mutated_summary, "SECRET_MUTATED_SYSTEM") == null);
}

test "a model that takes one system message gets the leading instructions joined, in order" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{}" }};
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "stable base" },
        .{ .role = .system, .content = "" },
        .{ .role = .system, .content = "turn context" },
        .{ .role = .user, .content = "hello" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .content = "ok", .tool_call_id = "call_1", .tool_name = "read_file" },
    };
    for ([_]bool{ true, false }) |single| {
        errdefer std.debug.print("failed case: single {}\n", .{single});
        const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .single_system_message = single }, .auto, null);
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const prompt = parsed.value.object.get("prompt").?.array.items;
        var systems: usize = 0;
        for (prompt) |entry| systems += @intFromBool(std.mem.eql(u8, entry.object.get("role").?.string, "system"));
        try std.testing.expectEqual(@as(usize, if (single) 1 else 3), systems);
        if (single) {
            // The stable text comes first, so the cached prefix still holds.
            try std.testing.expectEqualStrings("stable base\n\nturn context", prompt[0].object.get("content").?.string);
            try std.testing.expectEqualStrings("user", prompt[1].object.get("role").?.string);
            try std.testing.expectEqual(@as(usize, 4), prompt.len);
        }
    }
}

test "Gateway request marks flagged system messages in the requested syntax only when it asks for caching" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "stable base", .cache_breakpoint = true },
        .{ .role = .system, .content = "workspace rules" },
        .{ .role = .system, .content = "stable end", .cache_breakpoint = true },
        .{ .role = .system, .content = "turn context" },
        // Only system instructions carry markers; a flag elsewhere is ignored.
        .{ .role = .user, .content = "hello", .cache_breakpoint = true },
    };

    for ([_]model_capabilities.CacheMarkers{ .anthropic, .openai, .bedrock }) |markers| {
        errdefer std.debug.print("failed case: {t}\n", .{markers});
        const cached = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .prompt_caching = true, .cache_markers = markers }, .auto, null);
        defer alloc.free(cached);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, cached, .{});
        defer parsed.deinit();
        const prompt = parsed.value.object.get("prompt").?.array.items;
        try std.testing.expectEqual(@as(usize, messages.len), prompt.len);
        for (prompt, [_]bool{ true, false, true, false, false }) |entry, marked| {
            const options = entry.object.get("providerOptions");
            try std.testing.expectEqual(marked, options != null);
            if (options) |value| {
                try std.testing.expectEqual(@as(usize, 1), value.object.count());
                // A marker in the wrong syntax fails here, not on a null unwrap.
                const marker, const field, const key, const expected = switch (markers) {
                    .anthropic => .{ "anthropic", "cacheControl", "type", "ephemeral" },
                    .openai => .{ "openai", "promptCacheBreakpoint", "mode", "explicit" },
                    .bedrock => .{ "bedrock", "cachePoint", "type", "default" },
                    .none => unreachable,
                };
                const provider = value.object.get(marker) orelse return error.TestExpectedCacheMarkerSyntax;
                const setting = provider.object.get(field) orelse return error.TestExpectedCacheMarkerSyntax;
                const kind = setting.object.get(key) orelse return error.TestExpectedCacheMarkerSyntax;
                try std.testing.expectEqualStrings(expected, kind.string);
            }
        }
        try std.testing.expectEqualStrings("auto", parsed.value.object.get("providerOptions").?.object.get("gateway").?.object.get("caching").?.string);
    }

    // No syntax, or no caching request, writes no marker in any syntax.
    for ([_]model_capabilities.ResolvedProviderOptions{
        .{ .prompt_caching = true },
        .{ .explicit_prefix_caching = true },
        .{ .cache_markers = .anthropic },
        .{ .cache_markers = .openai },
        .{ .cache_markers = .bedrock },
    }, 0..) |options, index| {
        errdefer std.debug.print("failed case: {d}\n", .{index});
        const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, options, .auto, null);
        defer alloc.free(body);
        try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
        try std.testing.expect(std.mem.find(u8, body, "promptCacheBreakpoint") == null);
        try std.testing.expect(std.mem.find(u8, body, "cachePoint") == null);
    }

    // Explicit prefix caching marks flagged system messages without Gateway auto tail caching.
    for ([_]model_capabilities.CacheMarkers{ .anthropic, .openai, .bedrock }) |markers| {
        errdefer std.debug.print("failed case: {t}\n", .{markers});
        const prefix_only = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .explicit_prefix_caching = true, .cache_markers = markers }, .auto, null);
        defer alloc.free(prefix_only);
        try std.testing.expect(std.mem.find(u8, prefix_only, "\"caching\"") == null);
        try std.testing.expectEqual(markers == .openai, std.mem.find(u8, prefix_only, "\"promptCacheOptions\":{\"mode\":\"explicit\"}") != null);
        const needle = switch (markers) {
            .anthropic => "cacheControl",
            .openai => "promptCacheBreakpoint",
            .bedrock => "cachePoint",
            .none => unreachable,
        };
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, prefix_only, needle));
    }
}

test "buildGatewayRequestBodyWithOptions leaves one-shot caching to the provider" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "system prompt" },
        .{ .role = .user, .content = "question" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
    try std.testing.expect(std.mem.find(u8, body, "providerOptions") == null);
}

test "tool result grouping borrows only the leading contiguous results" {
    const messages = [_]ChatMessage{
        .{ .role = .tool, .content = "first" },
        .{ .role = .tool, .content = "second" },
        .{ .role = .user, .content = "boundary" },
        .{ .role = .tool, .content = "later" },
    };
    const group = tool_result_prefix(&messages);
    try std.testing.expectEqual(@as(usize, 2), group.len);
    try std.testing.expect(group.ptr == messages[0..].ptr);
    try std.testing.expectEqual(@as(usize, 0), tool_result_prefix(messages[2..]).len);
    try std.testing.expectEqual(@as(usize, 1), tool_result_prefix(messages[3..]).len);
    try std.testing.expectEqual(@as(usize, 0), tool_result_prefix(&.{}).len);
    try std.testing.expectEqualStrings("boundary", messages[2].content.?);
}

test "Gateway replay pairs each provider batch by id even when results arrive out of order" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "a", .name = "search", .arguments_json = "{}", .provider_result = "raw a" },
        .{ .id = "b", .name = "search", .arguments_json = "{}", .provider_result = "raw b" },
        .{ .id = "c", .name = "read_file", .arguments_json = "{}" },
    };
    const replay: types.ProviderReplay = .{
        .source = .{ .provider = .gateway, .model = "test" },
        .parts_json =
        \\[{"type":"tool-call","toolCallId":"a"},
        \\ {"type":"reasoning","text":"next"},{"type":"tool-call","toolCallId":"b"},
        \\ {"type":"text","offset":0,"length":4}]
        ,
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .content = "read", .tool_calls = &calls, .provider_replay = replay },
        .{ .role = .tool, .tool_call_id = "c", .tool_name = "read_file", .content = "failure", .tool_result_status = .failure },
        .{ .role = .tool, .tool_call_id = "b", .tool_name = "search", .content = "second" },
        .{ .role = .tool, .tool_call_id = "a", .tool_name = "search", .content = "first" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), prompt.len);
    for (calls, 0.., [_][]const u8{ "first", "second", "failure" }) |call, i, expected| {
        const parts = prompt[2 * i].object.get("content").?.array.items;
        const results = prompt[2 * i + 1].object.get("content").?.array.items;
        try std.testing.expectEqualStrings(call.id, parts[parts.len - 1].object.get("toolCallId").?.string);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqualStrings(call.id, results[0].object.get("toolCallId").?.string);
        const output = results[0].object.get("output").?.object;
        try std.testing.expectEqualStrings(if (i == 2) "error-text" else "text", output.get("type").?.string);
        try std.testing.expectEqualStrings(expected, output.get("value").?.string);
    }
}

test "gateway request serialization keeps each tool result group together" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "call_a", .name = "read_a", .arguments_json = "{}" },
        .{ .id = "call_b", .name = "read_b", .arguments_json = "{}" },
        .{ .id = "call_c", .name = "read_c", .arguments_json = "{}" },
    };
    const denial = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"policy_denied\"}}";
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "read all three" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "call_a", .tool_name = "read_a", .content = "A\n\"quoted\"", .tool_result_status = .success },
        .{ .role = .tool, .tool_call_id = "call_b", .tool_name = "read_b", .content = "failed", .tool_result_status = .failure },
        .{ .role = .tool, .tool_call_id = "call_c", .tool_name = "read_c", .content = denial, .tool_result_status = .failure },
        .{ .role = .user, .content = "try again" },
        .{ .role = .assistant, .tool_calls = calls[0..1] },
        .{ .role = .tool, .tool_call_id = "call_a", .tool_name = "read_a", .content = "", .tool_result_status = .success },
        .{ .role = .assistant, .content = "done" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 7), prompt.len);
    const roles = [_][]const u8{ "user", "assistant", "tool", "user", "assistant", "tool", "assistant" };
    for (prompt, roles) |message, role| {
        try std.testing.expectEqualStrings(role, message.object.get("role").?.string);
    }
    const results = prompt[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), results.len);
    const output_types = [_][]const u8{ "text", "error-text", "execution-denied" };
    const output_values = [_][]const u8{ "A\n\"quoted\"", "failed", denial };
    for (results, calls, output_types, output_values) |result, call, output_type, output_value| {
        try std.testing.expectEqualStrings("tool-result", result.object.get("type").?.string);
        try std.testing.expectEqualStrings(call.id, result.object.get("toolCallId").?.string);
        try std.testing.expectEqualStrings(call.name, result.object.get("toolName").?.string);
        const output = result.object.get("output").?.object;
        try std.testing.expectEqualStrings(output_type, output.get("type").?.string);
        const value = output.get("value") orelse output.get("reason").?;
        try std.testing.expectEqualStrings(output_value, value.string);
    }
    const later = prompt[5].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), later.len);
    try std.testing.expectEqualStrings("", later[0].object.get("output").?.object.get("value").?.string);
    const repeated = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(repeated);
    try std.testing.expectEqualStrings(body, repeated);
    try std.testing.expectEqualStrings("A\n\"quoted\"", messages[2].content.?);
    try std.testing.expectEqualStrings(denial, messages[4].content.?);
}

test "a model that refuses tools gets its tool history as text and still sees tool images" {
    const alloc = std.testing.allocator;
    const images = [_]types.ToolImage{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }};
    const denied_images = [_]types.ToolImage{.{ .data = @constCast("c2VjcmV0"), .mime_type = @constCast("image/png") }};
    const calls = [_]ToolCall{
        .{ .id = "call_read", .name = "read_file", .arguments_json = "{\"path\":\"logo.png\"}" },
        .{ .id = "call_shot", .name = "screenshot", .arguments_json = "{}" },
    };
    const denial = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"policy_denied\"}}";
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "Look at the logo" },
        .{ .role = .assistant, .content = "Opening it.", .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "call_read", .tool_name = "read_file", .content = "Read logo.png", .tool_result_status = .success, .tool_result_memory = .{ .tool_images = &images } },
        .{ .role = .tool, .tool_call_id = "call_shot", .tool_name = "screenshot", .content = denial, .tool_result_status = .failure, .tool_result_memory = .{ .tool_images = &denied_images } },
        .{ .role = .assistant, .content = "It is a red square." },
        .{ .role = .user, .content = "What color?" },
    };
    try std.testing.expect(tool_result_errors.toolPermissionDenialReason(denial) != null);

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .tool_history_as_text = true }, .none, null);
    defer alloc.free(body);

    try std.testing.expect(std.mem.find(u8, body, "\"role\":\"tool\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool-call\"") == null);
    try std.testing.expect(std.mem.find(u8, body, "\"tool-result\"") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    // user, assistant text, results text, their image, assistant, user.
    try std.testing.expectEqual(@as(usize, 6), prompt.len);
    const calls_text = prompt[1].object.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expectEqualStrings("Opening it.\n[called read_file {\"path\":\"logo.png\"}]\n[called screenshot {}]", calls_text);
    try std.testing.expectEqualStrings("user", prompt[2].object.get("role").?.string);
    const results_text = prompt[2].object.get("content").?.array.items[0].object.get("text").?.string;
    try std.testing.expectEqualStrings("[result of read_file]\nRead logo.png\n\n[result of screenshot]\n" ++ denial, results_text);
    try std.testing.expectEqualStrings("user", prompt[3].object.get("role").?.string);
    const image_parts = prompt[3].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), image_parts.len);
    try std.testing.expectEqualStrings("cG5n", image_parts[1].object.get("data").?.object.get("data").?.string);
    // The denied result's image never leaves the process.
    try std.testing.expect(std.mem.find(u8, body, "c2VjcmV0") == null);
}

test "a long tool call keeps whole characters when its history goes as text" {
    const alloc = std.testing.allocator;
    var arguments: [max_text_call_arguments_bytes + 8]u8 = undefined;
    @memset(&arguments, 'a');
    // A two-byte character across the cut.
    arguments[max_text_call_arguments_bytes - 1] = 0xC3;
    arguments[max_text_call_arguments_bytes] = 0xA9;
    const calls = [_]ToolCall{.{ .id = "call_write", .name = "write_file", .arguments_json = &arguments }};
    const text = try toolCallsAsText(alloc, .{ .role = .assistant, .tool_calls = &calls });
    defer alloc.free(text);

    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.endsWith(u8, text, " [arguments cut]]"));
    try std.testing.expect(text.len < max_text_call_arguments_bytes + 48);
}

test "grouped tool results retain images and individual error status" {
    const alloc = std.testing.allocator;
    const images = [_]types.ToolImage{.{ .data = @constCast("cG5n"), .mime_type = @constCast("image/png") }};
    const source_id = "functions.capture:0";
    const calls = [_]ToolCall{
        .{ .id = source_id, .name = "capture", .arguments_json = "{}" },
        .{ .id = "labels", .name = "read_labels", .arguments_json = "{}" },
    };
    for ([_]types.PersistedToolStatus{ .success, .failure }) |status| {
        errdefer std.debug.print("failed case: {t}\n", .{status});
        const messages = [_]ChatMessage{
            .{ .role = .assistant, .tool_calls = &calls },
            .{ .role = .tool, .tool_call_id = source_id, .tool_name = "capture", .content = "capture", .tool_result_status = status, .tool_result_memory = .{ .tool_images = &images } },
            .{ .role = .tool, .tool_call_id = "labels", .tool_name = "read_labels", .content = "labels", .tool_result_status = .success },
        };
        const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .prompt_caching = true }, .auto, null);
        defer alloc.free(body);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
        defer parsed.deinit();
        const prompt = parsed.value.object.get("prompt").?.array.items;
        try std.testing.expectEqual(@as(usize, 3), prompt.len);
        const results = prompt[1].object.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), results.len);
        const projected_id = prompt[0].object.get("content").?.array.items[0].object.get("toolCallId").?.string;
        try std.testing.expectEqualStrings("auto", parsed.value.object.get("providerOptions").?.object.get("gateway").?.object.get("caching").?.string);
        try std.testing.expect(std.mem.find(u8, body, "cacheControl") == null);
        try std.testing.expect(!std.mem.eql(u8, source_id, projected_id));
        try std.testing.expectEqualStrings(projected_id, results[0].object.get("toolCallId").?.string);
        try std.testing.expectEqualStrings(source_id, messages[1].tool_call_id.?);
        const media = results[0].object.get("output").?.object;
        try std.testing.expectEqualStrings("content", media.get("type").?.string);
        const parts = media.get("value").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), parts.len);
        try std.testing.expectEqualStrings(if (status == .failure) "Tool error: capture" else "capture", parts[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("labels", results[1].object.get("toolCallId").?.string);
        const plain = results[1].object.get("output").?.object;
        try std.testing.expectEqualStrings("text", plain.get("type").?.string);
        try std.testing.expectEqualStrings("labels", plain.get("value").?.string);
        const followup = prompt[2].object;
        try std.testing.expectEqualStrings("user", followup.get("role").?.string);
        const followup_parts = followup.get("content").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), followup_parts.len);
        try std.testing.expectEqualStrings(tool_image_followup_text, followup_parts[0].object.get("text").?.string);
        const file_part = followup_parts[1].object;
        try std.testing.expectEqualStrings("file", file_part.get("type").?.string);
        try std.testing.expectEqualStrings("image/png", file_part.get("mediaType").?.string);
        const data = file_part.get("data").?.object;
        try std.testing.expectEqualStrings("data", data.get("type").?.string);
        try std.testing.expectEqualStrings(images[0].data, data.get("data").?.string);
    }
}

test "grouped tool results preserve request budgets with automatic caching" {
    const alloc = std.testing.allocator;
    const calls = [_]ToolCall{
        .{ .id = "a", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "b", .name = "read_file", .arguments_json = "{}" },
    };
    const messages = [_]ChatMessage{
        .{ .role = .system, .content = "rules" },
        .{ .role = .user, .content = "read" },
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "a", .tool_name = "read_file", .content = "A" },
        .{ .role = .tool, .tool_call_id = "b", .tool_name = "read_file", .content = "B" },
        .{ .role = .assistant, .content = "summary" },
        .{ .role = .user, .content = "continue" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndBudget(alloc, "[]", &messages, .{ .prompt_caching = true }, .auto, null, .{});
    defer alloc.free(body);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer parsed.deinit();
    const prompt = parsed.value.object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 6), prompt.len);
    try std.testing.expectEqual(@as(usize, 2), prompt[3].object.get("content").?.array.items.len);
    try std.testing.expectEqualStrings("auto", parsed.value.object.get("providerOptions").?.object.get("gateway").?.object.get("caching").?.string);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, buildGatewayRequestBodyWithOptionsAndBudget(alloc, "[]", &messages, .{ .prompt_caching = true }, .auto, null, .{ .cancel_flag = &cancel }));
    const expired = std.Io.Clock.Timestamp.fromNow(io_mod.getIo(), .{ .clock = .awake, .raw = .fromMilliseconds(-1) });
    try std.testing.expectError(error.TimedOut, buildGatewayRequestBodyWithOptionsAndBudget(alloc, "[]", &messages, .{ .prompt_caching = true }, .auto, null, .{ .deadline = expired }));
}

fn check_grouped_request_allocations(alloc: std.mem.Allocator) !void {
    const calls = [_]ToolCall{
        .{ .id = "a", .name = "read_file", .arguments_json = "{}" },
        .{ .id = "b", .name = "read_file", .arguments_json = "{}" },
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls },
        .{ .role = .tool, .tool_call_id = "a", .tool_name = "read_file", .content = "first" },
        .{ .role = .tool, .tool_call_id = "b", .tool_name = "read_file", .content = "second" },
    };
    const body = buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{ .prompt_caching = true }, .auto, null) catch |err| switch (err) {
        // The allocation checker expects OOM; this writer has no other failure source.
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    defer alloc.free(body);
}

test "grouped tool result serialization releases failed allocations" {
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, check_grouped_request_allocations, .{});
}

test "gateway request validation accepts paired assistant tool calls and results" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "read it" },
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "call_1", .tool_name = "read_file" },
        .{ .role = .assistant, .content = "done" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"call_1\"") != null);
}

test "gateway request validation rejects unpaired tool result" {
    const alloc = std.testing.allocator;
    const messages = [_]ChatMessage{
        .{ .role = .user, .content = "hello" },
        .{ .role = .tool, .content = "orphan", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "gateway request validation rejects malformed tool call arguments" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{not json",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "gateway request validation rejects duplicate-key tool call arguments" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"depth\":1,\"depth\":2}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "gateway request validation preserves argument parser allocation failure" {
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "call_1", .tool_name = "read_file" },
    };
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 0 });

    try std.testing.expectError(error.OutOfMemory, validateToolMessageHistory(failing.allocator(), &messages));
}

test "gateway request validation rejects assistant tool call without result" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .assistant, .content = "next" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "gateway request validation accepts out-of-order tool results by id" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{
        .{
            .id = "call_1",
            .name = "read_file",
            .arguments_json = "{\"path\":\"a.txt\"}",
        },
        .{
            .id = "call_2",
            .name = "glob_files",
            .arguments_json = "{\"pattern\":\"*\"}",
        },
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "second", .tool_call_id = "call_2", .tool_name = "glob_files" },
        .{ .role = .tool, .content = "first", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"call_2\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "\"toolCallId\":\"call_1\"") != null);
}

test "gateway request validation rejects duplicate tool result ids" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{
        .{
            .id = "call_1",
            .name = "read_file",
            .arguments_json = "{\"path\":\"a.txt\"}",
        },
        .{
            .id = "call_2",
            .name = "glob_files",
            .arguments_json = "{\"pattern\":\"*\"}",
        },
    };
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "first", .tool_call_id = "call_1", .tool_name = "read_file" },
        .{ .role = .tool, .content = "duplicate", .tool_call_id = "call_1", .tool_name = "read_file" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "gateway request validation rejects mismatched tool result names" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "contents", .tool_call_id = "call_1", .tool_name = "write_file" },
    };

    try std.testing.expectError(error.InvalidGatewayHistory, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));
}

test "eb03: ChatMessage.input_id leaves Vercel Gateway request body byte-identical" {
    const alloc = std.testing.allocator;
    const tool_call = ToolCall{ .id = "call_1", .name = "read_file", .arguments_json = "{}" };
    const without_id = [_]ChatMessage{
        .{ .role = .system, .content = "Be concise.", .cache_breakpoint = true },
        .{ .role = .user, .content = "initial prompt" },
        .{ .role = .assistant, .tool_calls = &.{tool_call} },
        .{ .role = .tool, .tool_call_id = "call_1", .tool_name = "read_file", .content = "ok", .tool_result_status = .success },
        .{ .role = .user, .content = "follow up steer", .restored_steering = true },
    };
    var with_id = without_id;
    with_id[1].input_id = 42;
    with_id[4].input_id = 43;

    const body_without = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &without_id, .{ .prompt_caching = true }, .auto, null);
    defer alloc.free(body_without);
    const body_with = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &with_id, .{ .prompt_caching = true }, .auto, null);
    defer alloc.free(body_with);

    try std.testing.expectEqualStrings(body_without, body_with);
}

test "gateway replay send filters openai text metadata, gateway wrappers, empty custom parts, and tool history" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const Routing = model_capabilities.GatewayRouting;
    const text_parts = "[{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"gateway\":{\"generationId\":\"g\"},\"openai\":{\"itemId\":\"t1\",\"phase\":\"final_answer\"}}}]";
    const send = struct {
        fn run(a: std.mem.Allocator, model: []const u8, parts: []const u8, content: []const u8, opts: model_capabilities.ResolvedProviderOptions) ![]u8 {
            const msgs = [_]ChatMessage{.{ .role = .assistant, .content = content, .provider_replay = .{ .source = .{ .provider = .gateway, .model = model }, .parts_json = parts } }};
            return buildGatewayRequestBodyWithOptionsAndOutputLimit(a, "[]", &msgs, opts, .auto, null);
        }
    }.run;

    for ([_][]const u8{ "zai/glm-5.3", "openai/gpt-oss-120b", "azure/gpt-6.1-sol", "openrouter/openai/gpt-6-luna", "vercel/auto", "vmc/team", "router/coding", "test" }) |model| {
        const body = try send(alloc, model, text_parts, "hi", .{});
        try std.testing.expect(std.mem.find(u8, body, "providerOptions") == null);
    }
    const kept = try send(alloc, "openai/gpt-5.5", text_parts, "hi", .{});
    try std.testing.expect(std.mem.find(u8, kept, "\"final_answer\"") != null and std.mem.find(u8, kept, "\"gateway\"") == null);
    for ([_][]const []const u8{ &.{"azure"}, &.{ "openai", "bedrock" }, &.{ "openai", "openai" } }) |order| {
        const body = try send(alloc, "openai/gpt-5.5", text_parts, "hi", Routing.on(.gateway, order, true).apply(.{}, .agent));
        try std.testing.expect(std.mem.find(u8, body, "\"final_answer\"") == null);
    }
    const alias_strict = try send(alloc, "router/coding", text_parts, "hi", Routing.on(.gateway, &.{"openai"}, true).apply(.{}, .agent));
    try std.testing.expect(std.mem.find(u8, alias_strict, "\"final_answer\"") != null);
    const alias_order = try send(alloc, "router/coding", text_parts, "hi", Routing.on(.gateway, &.{"openai"}, false).apply(.{}, .agent));
    try std.testing.expect(std.mem.find(u8, alias_order, "\"final_answer\"") == null);
    const alias_fast = try send(alloc, "router/coding", text_parts, "hi", .{ .ultrafast = true });
    try std.testing.expect(std.mem.find(u8, alias_fast, "\"final_answer\"") != null);
    const oss_fast = try send(alloc, "openai/gpt-oss-120b", text_parts, "hi", .{ .ultrafast = true });
    try std.testing.expect(std.mem.find(u8, oss_fast, "\"final_answer\"") == null);

    const sibling = try send(alloc, "zai/glm-5.3", "[{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"openai\":{\"itemId\":\"t1\",\"extra\":1},\"anthropic\":{\"signature\":\"s\"}}}]", "hi", .{});
    try std.testing.expect(std.mem.find(u8, sibling, "\"itemId\"") == null and std.mem.find(u8, sibling, "\"extra\":1") != null and std.mem.find(u8, sibling, "\"signature\":\"s\"") != null);

    const non_text = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"gateway\":{\"id\":\"g\"},\"openai\":{\"itemId\":\"r1\"}}},{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"gateway\":{\"id\":\"g\"},\"openai\":{\"itemId\":\"c1\",\"encryptedContent\":\"e\"}}},{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{}}]";
    const kept_non_text = try send(alloc, "zai/glm-5.3", non_text, "hi", .{});
    try std.testing.expect(std.mem.find(u8, kept_non_text, "\"gateway\"") == null and std.mem.find(u8, kept_non_text, "\"providerOptions\":{}") == null);
    try std.testing.expect(std.mem.find(u8, kept_non_text, "\"r1\"") != null and std.mem.find(u8, kept_non_text, "\"c1\"") != null);

    try std.testing.expectError(error.InvalidProviderState, send(alloc, "openai/gpt-5.5", "[{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"gateway\":\"x\"}}]", "hi", .{}));
    try std.testing.expectError(error.InvalidProviderState, send(alloc, "openai/gpt-5.5", "[{\"type\":\"custom\",\"kind\":\"openai.compaction\"}]", "", .{}));

    const empty_custom = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"gateway\":{\"id\":\"g\"}}}]" };
    try std.testing.expect(try selectReplayParts(alloc, empty_custom, &.{}, true, false) == null);

    const effort = types.ReasoningEffort.literal;
    const listed = [_]types.ReasoningEffort{effort("low")};
    var effort_opts: model_capabilities.ResolvedProviderOptions = .{ .effort_updates = .{ .listed = .fromSlice(&listed) } };
    effort_opts.reasoning = effort("high");
    const dropped_msgs = [_]ChatMessage{
        .{ .role = .assistant, .content = "", .provider_replay = empty_custom, .effort_update = effort("low") },
        .{ .role = .assistant, .content = "", .provider_replay = empty_custom, .replay_fallback = "fallback summary" },
        .{ .role = .user, .content = "next" },
    };
    const dropped_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &dropped_msgs, effort_opts, .auto, null);
    const prompt = (try std.json.parseFromSliceLeaky(std.json.Value, alloc, dropped_body, .{})).object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), prompt.len);
    try std.testing.expectEqualStrings("system", prompt[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("user", prompt[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("fallback summary", prompt[1].object.get("content").?.array.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("next", prompt[2].object.get("content").?.array.items[0].object.get("text").?.string);
    const trailing_empty = [_]ChatMessage{
        .{ .role = .assistant, .content = "", .provider_replay = empty_custom, .effort_update = effort("low") },
        .{ .role = .assistant, .content = "", .provider_replay = try selectReplayParts(alloc, empty_custom, &.{}, false, true) },
        .{ .role = .assistant, .content = "", .provider_replay = null, .replay_fallback = "projected fallback" },
    };
    const trailing_body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &trailing_empty, effort_opts, .auto, null);
    const trailing_prompt = (try std.json.parseFromSliceLeaky(std.json.Value, alloc, trailing_body, .{})).object.get("prompt").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), trailing_prompt.len);
    try std.testing.expectEqualStrings("projected fallback", trailing_prompt[1].object.get("content").?.array.items[0].object.get("text").?.string);

    const calls = [_]ToolCall{.{ .id = "c1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }};
    const tool_msgs = [_]ChatMessage{
        .{ .role = .assistant, .content = "", .provider_replay = .{ .source = .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp\",\"encryptedContent\":\"x\"}}}]" } },
        .{ .role = .assistant, .content = "Check.", .tool_calls = &calls, .provider_replay = .{ .source = .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"text\",\"offset\":0,\"length\":6},{\"type\":\"tool-call\",\"toolCallId\":\"c1\"}]" } },
        .{ .role = .tool, .tool_call_id = "c1", .tool_name = "read_file", .content = "ok" },
    };
    const flat = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &tool_msgs, .{ .tool_history_as_text = true }, .none, null);
    try std.testing.expect(std.mem.find(u8, flat, "\"tool-call\"") == null and std.mem.find(u8, flat, "\"role\":\"tool\"") == null);
    try std.testing.expect(std.mem.find(u8, flat, "openai.compaction") != null and std.mem.find(u8, flat, "[called read_file") != null);
}

const gateway_replay_metadata_buffer_bytes = 2048;

test "gateway replay metadata filters or refuses fuzzed JSON" {
    try std.testing.fuzz({}, fuzzGatewayReplayMetadata, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{}",
            "{\"gateway\":{\"generationId\":\"g\"}}",
            "{\"gateway\":\"x\"}",
            "{\"openai\":{\"itemId\":\"a\",\"phase\":\"final_answer\",\"extra\":1}}",
            "{\"openai\":{\"itemId\":\"a\"},\"anthropic\":{\"signature\":\"s\"}}",
            "{\"openai\":{}}",
            "\xff{",
        }) ++ @import("fuzz_corpus").gateway_replay_metadata.*),
    });
}

test "every saved input of the gateway_replay_metadata fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").gateway_replay_metadata, gateway_replay_metadata_buffer_bytes);
}

fn fuzzGatewayReplayMetadata(_: void, smith: *std.testing.Smith) anyerror!void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [gateway_replay_metadata_buffer_bytes]u8 = undefined;
    const raw_bytes = buffer[0..@intCast(smith.slice(&buffer))];
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, raw_bytes, .{}) catch return;
    for (std.meta.tags(ReplayPartKind)) |kind| {
        for (std.meta.tags(vercel_model_policy.OpenAITextMetadata)) |policy| {
            const has = hasReplayMetadata(parsed, kind, policy);
            var out: std.Io.Writer.Allocating = .init(arena);
            const wrote = writeReplayMetadataValue(&out.writer, parsed, kind, policy);
            if (has) |expected| {
                try std.testing.expectEqual(expected, try wrote);
                if (!expected) {
                    try std.testing.expectEqual(@as(usize, 0), out.written().len);
                    continue;
                }
                const reparsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{});
                try std.testing.expect(reparsed == .object and reparsed.object.count() > 0);
                try std.testing.expect(reparsed.object.get("gateway") == null);
                for (reparsed.object.values()) |ns| try std.testing.expect(ns == .object and ns.object.count() > 0);
                if (kind == .text and policy == .strip) if (reparsed.object.get("openai")) |openai| {
                    try std.testing.expect(openai.object.get("itemId") == null and openai.object.get("phase") == null);
                };
            } else |err| try std.testing.expectError(err, wrote);
        }
    }
}

test "writeReplayMetadataValue preserves pre-saved duplicate googleVertex and vertex thoughtSignature" {
    const alloc = std.testing.allocator;
    const raw_json = "{\"googleVertex\":{\"thoughtSignature\":\"SIG_SAVED_DUP\"},\"vertex\":{\"thoughtSignature\":\"SIG_SAVED_DUP\"}}";
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw_json, .{});
    defer parsed.deinit();

    for (std.meta.tags(ReplayPartKind)) |kind| {
        for (std.meta.tags(vercel_model_policy.OpenAITextMetadata)) |policy| {
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try std.testing.expect(try writeReplayMetadataValue(&out.writer, parsed.value, kind, policy));
            try std.testing.expectEqualStrings(raw_json, out.written());
        }
    }

    const calls = [_]ToolCall{.{ .id = "call-dup", .name = "read_file", .arguments_json = "{\"path\":\"note.txt\"}" }};
    const parts_json =
        "[{\"type\":\"reasoning\",\"text\":\"plan\",\"providerOptions\":" ++ raw_json ++ "}," ++
        "{\"type\":\"tool-call\",\"toolCallId\":\"call-dup\",\"providerOptions\":" ++ raw_json ++ "}," ++
        "{\"type\":\"text\",\"offset\":0,\"length\":4,\"providerOptions\":" ++ raw_json ++ "}]";
    const messages = [_]ChatMessage{
        .{
            .role = .assistant,
            .content = "done",
            .tool_calls = &calls,
            .provider_replay = .{
                .source = .{ .provider = .gateway, .model = "google/gemini-2.5-flash" },
                .parts_json = parts_json,
            },
        },
        .{ .role = .tool, .tool_call_id = "call-dup", .tool_name = "read_file", .content = "ok" },
    };
    const body = try buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
    defer alloc.free(body);
    const body_parsed = try std.json.parseFromSlice(std.json.Value, alloc, body, .{});
    defer body_parsed.deinit();
    const content = body_parsed.value.object.get("prompt").?.array.items[0].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), content.len);
    for (content) |part| {
        const opts = part.object.get("providerOptions").?.object;
        try std.testing.expectEqualStrings("SIG_SAVED_DUP", opts.get("googleVertex").?.object.get("thoughtSignature").?.string);
        try std.testing.expectEqualStrings("SIG_SAVED_DUP", opts.get("vertex").?.object.get("thoughtSignature").?.string);
    }
}

test "gateway provider replay nesting depth rejects deeply nested parts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const source = types.ProviderReplay{
        .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" },
        .parts_json = "",
    };
    const nested = text_utils.repeat("[", 300) ++ text_utils.repeat("]", 300);

    var write_replay = source;
    write_replay.parts_json = "[{\"type\":\"reasoning\",\"text\":\"plan\",\"providerOptions\":{\"openai\":{\"nested\":" ++ nested ++ "}}}]";
    const messages = [_]ChatMessage{.{ .role = .assistant, .provider_replay = write_replay }};
    try std.testing.expectError(error.InvalidProviderState, buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null));

    var select_replay = source;
    select_replay.parts_json = "[{\"type\":\"reasoning\",\"text\":\"plan\",\"providerOptions\":{\"openai\":{\"nested\":" ++ nested ++ "}}},{\"type\":\"text\",\"offset\":0,\"length\":2}]";
    try std.testing.expectError(error.InvalidProviderState, selectReplayParts(alloc, select_replay, &.{}, false, true));

    var split_replay = source;
    split_replay.parts_json = "[{\"type\":\"tool-call\",\"toolCallId\":\"c1\"},{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"openai\":{\"nested\":" ++ nested ++ "}}}]";
    try std.testing.expectError(error.InvalidProviderState, splitTerminalReplay(alloc, split_replay, "ok"));

    const anthropic_compaction = "[{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\",\"nested\":" ++ nested ++ "}}}]";
    try std.testing.expect(!holdsCompactionBlock(alloc, .anthropic, anthropic_compaction, "ok"));
    const openai_compaction = "[{\"type\":\"custom\",\"kind\":\"openai.compaction\",\"providerOptions\":{\"openai\":{\"itemId\":\"cmp_1\",\"encryptedContent\":\"sealed\",\"nested\":" ++ nested ++ "}}}]";
    try std.testing.expect(!holdsCompactionBlock(alloc, .openai, openai_compaction, ""));

    const summary = try formatGatewayRequestShapeSummary(alloc, "{\"prompt\":" ++ nested ++ "}");
    try std.testing.expect(std.mem.find(u8, summary, "parse_error=JsonTooDeep") != null);
}

test "gateway provider replay nesting depth allows the limit and brackets in strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const at_part_limit = text_utils.repeat("[", max_replay_depth - 4) ++ text_utils.repeat("]", max_replay_depth - 4);
    const over_part_limit = text_utils.repeat("[", max_replay_depth - 3) ++ text_utils.repeat("]", max_replay_depth - 3);
    const quoted = "\"" ++ text_utils.repeat("[{", 200) ++ "\\\"\"";
    const base_source: @TypeOf(@as(types.ProviderReplay, undefined).source) = .{ .provider = .gateway, .model = "openai/gpt-5.5" };

    inline for (.{
        .{ .val = at_part_limit, .ok = true },
        .{ .val = quoted, .ok = true },
        .{ .val = over_part_limit, .ok = false },
    }) |case| {
        const write_replay = types.ProviderReplay{
            .source = base_source,
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"plan\",\"providerOptions\":{\"openai\":{\"v\":" ++ case.val ++ "}}}]",
        };
        const messages = [_]ChatMessage{.{ .role = .assistant, .provider_replay = write_replay }};
        const body = buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);

        const select_replay = types.ProviderReplay{
            .source = base_source,
            .parts_json = "[{\"type\":\"reasoning\",\"text\":\"plan\",\"providerOptions\":{\"openai\":{\"v\":" ++ case.val ++ "}}},{\"type\":\"text\",\"offset\":0,\"length\":2}]",
        };
        const selected = selectReplayParts(alloc, select_replay, &.{}, false, true);

        const split_replay = types.ProviderReplay{
            .source = base_source,
            .parts_json = "[{\"type\":\"tool-call\",\"toolCallId\":\"c1\"},{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"openai\":{\"v\":" ++ case.val ++ "}}}]",
        };
        const split = splitTerminalReplay(alloc, split_replay, "ok");

        const compaction = "[{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"anthropic\":{\"type\":\"compaction\",\"signature\":\"sig\",\"v\":" ++ case.val ++ "}}}]";
        try std.testing.expectEqual(case.ok, holdsCompactionBlock(alloc, .anthropic, compaction, "ok"));

        if (case.ok) {
            const built_body = try body;
            try std.testing.expect(std.mem.find(u8, built_body, "\"reasoning\"") != null);
            const built_summary = try formatGatewayRequestShapeSummary(alloc, built_body);
            try std.testing.expect(std.mem.find(u8, built_summary, "prompt_count=1") != null);
            try std.testing.expect((try selected) != null);
            try std.testing.expect((try split) != null);
        } else {
            try std.testing.expectError(error.InvalidProviderState, body);
            try std.testing.expectError(error.InvalidProviderState, selected);
            try std.testing.expectError(error.InvalidProviderState, split);
        }
    }

    const summary_max_depth = max_replay_depth + 3;
    const summary_ok = try formatGatewayRequestShapeSummary(alloc, "{\"prompt\":" ++ text_utils.repeat("[", summary_max_depth - 1) ++ text_utils.repeat("]", summary_max_depth - 1) ++ "}");
    try std.testing.expect(std.mem.find(u8, summary_ok, "prompt_count=1") != null);
    const summary_quoted = try formatGatewayRequestShapeSummary(alloc, "{\"prompt\":[{\"role\":\"assistant\",\"content\":" ++ quoted ++ "}]}");
    try std.testing.expect(std.mem.find(u8, summary_quoted, "prompt_count=1") != null);
    const summary_over = try formatGatewayRequestShapeSummary(alloc, "{\"prompt\":" ++ text_utils.repeat("[", summary_max_depth) ++ text_utils.repeat("]", summary_max_depth) ++ "}");
    try std.testing.expect(std.mem.find(u8, summary_over, "parse_error=JsonTooDeep") != null);
}

test "gateway provider replay nesting depth handles fuzzed nested replay JSON" {
    const Helper = struct {
        fn appendNested(writer: *std.Io.Writer, random: std.Random, depth: usize) !void {
            var kinds: [400]u8 = undefined;
            const count = @min(depth, kinds.len);
            for (0..count) |i| {
                if (random.boolean()) {
                    kinds[i] = ']';
                    try writer.writeByte('[');
                } else {
                    kinds[i] = '}';
                    try writer.writeAll("{\"a\":");
                }
            }
            try writer.writeAll(if (random.boolean()) "0" else "\"[{[[\\\"\"");
            var i = count;
            while (i > 0) {
                i -= 1;
                try writer.writeByte(kinds[i]);
            }
        }
    };
    var prng = std.Random.DefaultPrng.init(0x5e1ec701);
    const random = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    for (0..400) |_| {
        _ = arena_state.reset(.retain_capacity);
        const alloc = arena_state.allocator();
        const depth = random.intRangeAtMost(usize, 1, 400);
        const shape = random.uintLessThan(u8, 3);
        var buf: std.Io.Writer.Allocating = .init(alloc);
        switch (shape) {
            0 => {
                try buf.writer.writeAll("[{\"type\":\"reasoning\",\"text\":\"r\",\"providerOptions\":{\"openai\":{\"v\":");
                try Helper.appendNested(&buf.writer, random, depth);
                try buf.writer.writeAll("}}},{\"type\":\"text\",\"offset\":0,\"length\":2}]");
            },
            1 => {
                try buf.writer.writeAll("[{\"type\":\"tool-call\",\"toolCallId\":\"c1\"},{\"type\":\"text\",\"offset\":0,\"length\":2,\"providerOptions\":{\"openai\":{\"v\":");
                try Helper.appendNested(&buf.writer, random, depth);
                try buf.writer.writeAll("}}}]");
            },
            else => try Helper.appendNested(&buf.writer, random, depth),
        }
        const parts_json = buf.written();
        const replay = types.ProviderReplay{
            .source = .{ .provider = .gateway, .model = "openai/gpt-5.5" },
            .parts_json = parts_json,
        };
        const messages = [_]ChatMessage{.{ .role = .assistant, .content = "ok", .provider_replay = replay }};
        const too_deep = json_depth.exceedsDepth(parts_json, max_replay_depth);
        const body = buildGatewayRequestBodyWithOptionsAndOutputLimit(alloc, "[]", &messages, .{}, .auto, null);
        const selected = selectReplayParts(alloc, replay, &.{}, false, true);
        const split = splitTerminalReplay(alloc, replay, "ok");
        const compact = holdsCompactionBlock(alloc, .anthropic, parts_json, "ok");
        const summary = try formatGatewayRequestShapeSummary(alloc, parts_json);
        try std.testing.expectEqual(json_depth.exceedsDepth(parts_json, max_replay_depth + 3), std.mem.find(u8, summary, "parse_error=JsonTooDeep") != null);
        if (too_deep) {
            try std.testing.expectError(error.InvalidProviderState, body);
            try std.testing.expectError(error.InvalidProviderState, selected);
            try std.testing.expectError(error.InvalidProviderState, split);
            try std.testing.expect(!compact);
        } else {
            if (shape == 0) {
                _ = try body;
                _ = try selected;
                if (split) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
            } else if (shape == 1) {
                if (body) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
                if (selected) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
                _ = try split;
            } else {
                if (body) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
                if (selected) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
                if (split) |_| {} else |err| try std.testing.expect(err != error.OutOfMemory);
            }
        }
    }
}
